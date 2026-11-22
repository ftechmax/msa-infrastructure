<#
.SYNOPSIS
    Creates and manages the local k3s VM on Hyper-V (Debian 13) and deploys this repository onto it.

.DESCRIPTION
    See dev/README.md. The Linux/KVM twin is vm.sh.

      create     switch/NAT, VM, k3s and dnsmasq, then dns and bootstrap      (elevated)
      remove     deletes the VM, its disks, the DNS rule, kubeconfig, CA cert  (elevated)
      reset      remove, plus switch/NAT, SSH key and the cached image         (elevated)
      start      starts the VM
      stop       shuts the VM down
      ssh        shell on the VM
      dns        (re)applies the NRPT rule for *.kube.internal                 (elevated)
      bootstrap  copies this repository to the VM and deploys it; safe to re-run

.EXAMPLE
    .\dev\vm.ps1 create
#>
[CmdletBinding()]
param(
    [Parameter(Position = 0)]
    [ValidateSet('create', 'remove', 'reset', 'start', 'stop', 'ssh', 'dns', 'bootstrap')]
    [string] $Command
)

Set-StrictMode -Version 3.0
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

# No command: show the help above (one copy of it, read back with Get-Help).
if (-not $Command) {
    $help = Get-Help $PSCommandPath
    Write-Host "Usage: .\dev\vm.ps1 <command>`n"
    Write-Host $help.Synopsis
    Write-Host ''
    $help.Description | ForEach-Object { Write-Host $_.Text }
    exit 1
}

# --- Settings -----------------------------------------------------------------------------
# VM settings apply when the VM is created: change them here, then remove + create.
# Keep them in sync with vm.sh.

$VmName       = 'msa-k3s'
$CpuCount     = 4
$MemoryGB     = 8
$DiskGB       = 60
$SwitchName   = 'msa-k3s'
$Subnet       = '192.168.250.0/24'
$PrefixLength = 24
$HostIp       = '192.168.250.1'     # Windows side of the switch, the VM's gateway (NAT)
$VmIp         = '192.168.250.10'
$VmUser       = 'dev'
$Domain       = 'kube.internal'     # dnsmasq on the VM answers every name in it with $VmIp

$DebianImageBase = 'https://cloud.debian.org/images/cloud/trixie/latest'
$DebianImageFile = 'debian-13-generic-amd64.tar.xz'

# --- Paths --------------------------------------------------------------------------------

$RepoRoot      = Split-Path $PSScriptRoot
$CloudInitDir  = Join-Path $PSScriptRoot 'cloud-init'
$CacheDir      = Join-Path $env:LOCALAPPDATA $VmName
$SshKey        = Join-Path $HOME ".ssh\$VmName"
$KnownHosts    = Join-Path $HOME ".ssh\${VmName}_known_hosts"
$Kubeconfig    = Join-Path $HOME ".kube\$VmName"
$CaFile        = Join-Path $HOME ".kube\$VmName-ca.crt"  # issues the gateway's *.$Domain certificate
$DnsMarker     = $VmName                        # NRPT rule comment
$RemoteRepo    = 'msa-infrastructure'           # in the VM user's home
# Windows' own tar (bsdtar) reads .tar.xz; Git's GNU tar may come first on PATH.
$Tar           = Join-Path $env:SystemRoot 'System32\tar.exe'

# --- Helpers ------------------------------------------------------------------------------

function Write-Step([string] $Message) {
    Write-Host "==> $Message" -ForegroundColor Cyan
}

function Test-Elevated {
    $principal = New-Object Security.Principal.WindowsPrincipal ([Security.Principal.WindowsIdentity]::GetCurrent())
    $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Assert-Elevated {
    if (-not (Test-Elevated)) {
        throw "'vm.ps1 $Command' changes Windows network or DNS settings; run it from an elevated PowerShell."
    }
}

function Assert-Tool([string[]] $Names) {
    foreach ($name in $Names) {
        if (-not (Get-Command $name -CommandType Application -ErrorAction SilentlyContinue)) {
            throw "$name is not installed or not on PATH."
        }
    }
}

# Runs a native program and fails on a non-zero exit code. Returns its stdout.
function Invoke-Native([string] $Exe, [string[]] $Arguments) {
    & $Exe @Arguments
    if ($LASTEXITCODE -ne 0) {
        throw "$Exe $($Arguments -join ' ') failed (exit code $LASTEXITCODE)."
    }
}

function Get-SshArgs([switch] $Interactive) {
    $sshArgs = @(
        '-i', $SshKey,
        '-o', 'IdentitiesOnly=yes',
        '-o', "UserKnownHostsFile=$KnownHosts",
        '-o', 'StrictHostKeyChecking=accept-new',
        '-o', 'ConnectTimeout=5'
    )
    if (-not $Interactive) { $sshArgs += @('-o', 'BatchMode=yes') }
    $sshArgs
}

function Invoke-VmSsh([string] $RemoteCommand) {
    Invoke-Native 'ssh' ((Get-SshArgs) + @("$VmUser@$VmIp", $RemoteCommand))
}

function Write-Utf8File([string] $Path, [string] $Text) {
    # LF and no BOM: read by Linux (cloud-init) and Go (kubectl) tools.
    [IO.File]::WriteAllText($Path, $Text.Replace("`r`n", "`n"), (New-Object Text.UTF8Encoding $false))
}

# Fills {{KEY}} placeholders; fails on any placeholder left over.
function Expand-Template([string] $Path, [hashtable] $Values) {
    $text = [IO.File]::ReadAllText($Path).Replace("`r`n", "`n")
    foreach ($key in $Values.Keys) {
        $text = $text.Replace("{{$key}}", [string] $Values[$key])
    }
    if ($text -match '\{\{(\w+)\}\}') {
        throw "Template $Path has no value for {{$($Matches[1])}}."
    }
    $text
}

function Save-Download([string] $Url, [string] $Path) {
    Invoke-Native 'curl.exe' @('-fL', '--retry', '3', '-#', '-o', "$Path.part", $Url)
    Move-Item -Force "$Path.part" $Path
}

function Assert-FileHash([string] $Path, [string] $Algorithm, [string] $Expected) {
    $actual = (Get-FileHash -Path $Path -Algorithm $Algorithm).Hash
    if ($actual -ne $Expected) {
        Remove-Item -Force $Path
        throw "$Algorithm of $Path doesn't match the published checksum; deleted it, run again."
    }
}

function Get-VmDir {
    Join-Path (Get-VMHost).VirtualHardDiskPath $VmName
}

function Get-DevVm {
    Get-VM -Name $VmName -ErrorAction SilentlyContinue
}

function Get-VmMac {
    # Hyper-V prefix 00-15-5D, then the last three octets of the IP, so the network config can match it.
    $octets = $VmIp.Split('.') | ForEach-Object { '{0:X2}' -f [int] $_ }
    '00155D' + ($octets -join '').Substring(2)
}

function Assert-VmExists {
    if (-not (Get-DevVm)) { throw "VM $VmName doesn't exist; create it with .\dev\vm.ps1 create (elevated)." }
}

# --- create: network ----------------------------------------------------------------------

function Initialize-Network {
    if (-not (Get-VMSwitch -Name $SwitchName -ErrorAction SilentlyContinue)) {
        Write-Step "Creating internal switch $SwitchName"
        New-VMSwitch -Name $SwitchName -SwitchType Internal | Out-Null
    }
    $adapter = Get-NetAdapter | Where-Object { $_.Name -eq "vEthernet ($SwitchName)" }
    if (-not $adapter) { throw "Host adapter for switch $SwitchName not found." }
    if (-not (Get-NetIPAddress -InterfaceIndex $adapter.ifIndex -IPAddress $HostIp -ErrorAction SilentlyContinue)) {
        Write-Step "Giving the host $HostIp on $SwitchName"
        New-NetIPAddress -InterfaceIndex $adapter.ifIndex -IPAddress $HostIp -PrefixLength $PrefixLength | Out-Null
    }
    if (-not (Get-NetNat -ErrorAction SilentlyContinue | Where-Object { $_.InternalIPInterfaceAddressPrefix -eq $Subnet })) {
        Write-Step "Creating NAT for $Subnet"
        New-NetNat -Name $SwitchName -InternalIPInterfaceAddressPrefix $Subnet | Out-Null
    }
}

# The DNS servers Windows itself uses on its default route, so the VM resolves like the
# host (corporate DNS included). Public DNS last, for when those aren't reachable. The
# internal switch has no DNS forwarder of its own.
function Get-UpstreamDns {
    $ownPrefix = $VmIp -replace '\.\d+$', '.'
    $servers = @()
    $route = Get-NetRoute -DestinationPrefix '0.0.0.0/0' -ErrorAction SilentlyContinue |
        Sort-Object { $_.RouteMetric + (Get-NetIPInterface -InterfaceIndex $_.ifIndex -AddressFamily IPv4).InterfaceMetric } |
        Select-Object -First 1
    if ($route) {
        $servers = @((Get-DnsClientServerAddress -InterfaceIndex $route.ifIndex -AddressFamily IPv4).ServerAddresses |
            Where-Object { $_ -notlike '127.*' -and $_ -notlike '169.254.*' -and -not $_.StartsWith($ownPrefix) })
    }
    @($servers + '1.1.1.1') | Select-Object -Unique
}

# --- create: disk -------------------------------------------------------------------------

# Hyper-V boots only VHD/VHDX, and Debian publishes no VHD of its generic image (its azure
# image is built for Azure's metadata service). A fixed VHD is the raw disk data followed by
# a 512-byte footer, so appending that footer makes the raw image a VHD without extra tools;
# Convert-VHD then makes it a VHDX. Hyper-V's Get-VHD/Convert-VHD validate the result.
#   Microsoft, Virtual Hard Disk Image Format Specification 1.0 (fixed hard disk layout,
#   footer fields, checksum, CHS geometry algorithm in the appendix):
#     https://www.microsoft.com/en-us/download/details.aspx?id=23850
#     https://learn.microsoft.com/en-us/windows/win32/vstor/about-vhd
#   Field-by-field write-up of the same footer (libyal):
#     https://github.com/libyal/libvhdi/blob/main/documentation/Virtual%20Hard%20Disk%20(VHD)%20image%20format.asciidoc
function Add-VhdFooter([string] $RawPath) {
    $size = (Get-Item $RawPath).Length
    if ($size % 512 -ne 0) { throw "$RawPath isn't a whole number of sectors." }

    $footer = New-Object byte[] 512
    function Set-Bytes([int] $Offset, [byte[]] $Bytes) { [Array]::Copy($Bytes, 0, $footer, $Offset, $Bytes.Length) }
    function ConvertTo-BigEndian([byte[]] $Bytes) { [Array]::Reverse($Bytes); , $Bytes }

    # CHS geometry, algorithm from the VHD spec.
    $totalSectors = [long] [Math]::Min($size / 512, 65535L * 16 * 255)
    if ($totalSectors -ge 65535L * 16 * 63) {
        $sectorsPerTrack = 255; $heads = 16
        $cylinderTimesHeads = [long] [Math]::Floor($totalSectors / $sectorsPerTrack)
    }
    else {
        $sectorsPerTrack = 17
        $cylinderTimesHeads = [long] [Math]::Floor($totalSectors / $sectorsPerTrack)
        $heads = [long] [Math]::Floor(($cylinderTimesHeads + 1023) / 1024)
        if ($heads -lt 4) { $heads = 4 }
        if ($cylinderTimesHeads -ge $heads * 1024 -or $heads -gt 16) {
            $sectorsPerTrack = 31; $heads = 16
            $cylinderTimesHeads = [long] [Math]::Floor($totalSectors / $sectorsPerTrack)
        }
        if ($cylinderTimesHeads -ge $heads * 1024) {
            $sectorsPerTrack = 63; $heads = 16
            $cylinderTimesHeads = [long] [Math]::Floor($totalSectors / $sectorsPerTrack)
        }
    }
    $cylinders = [long] [Math]::Floor($cylinderTimesHeads / $heads)

    $timestamp = [uint32] ([DateTime]::UtcNow - [DateTime]::new(2000, 1, 1, 0, 0, 0, [DateTimeKind]::Utc)).TotalSeconds
    Set-Bytes 0  ([Text.Encoding]::ASCII.GetBytes('conectix'))
    Set-Bytes 8  (ConvertTo-BigEndian ([BitConverter]::GetBytes([uint32] 2)))           # features
    Set-Bytes 12 (ConvertTo-BigEndian ([BitConverter]::GetBytes([uint32] 0x00010000)))  # format version
    Set-Bytes 16 ([byte[]] (@(0xFF) * 8))                                               # data offset: none (fixed)
    Set-Bytes 24 (ConvertTo-BigEndian ([BitConverter]::GetBytes($timestamp)))
    Set-Bytes 28 ([Text.Encoding]::ASCII.GetBytes('msak'))                              # creator application
    Set-Bytes 32 (ConvertTo-BigEndian ([BitConverter]::GetBytes([uint32] 0x00010000)))  # creator version
    Set-Bytes 36 ([Text.Encoding]::ASCII.GetBytes('Wi2k'))                              # creator host OS
    Set-Bytes 40 (ConvertTo-BigEndian ([BitConverter]::GetBytes([uint64] $size)))       # original size
    Set-Bytes 48 (ConvertTo-BigEndian ([BitConverter]::GetBytes([uint64] $size)))       # current size
    Set-Bytes 56 (ConvertTo-BigEndian ([BitConverter]::GetBytes([uint16] $cylinders)))
    $footer[58] = [byte] $heads
    $footer[59] = [byte] $sectorsPerTrack
    Set-Bytes 60 (ConvertTo-BigEndian ([BitConverter]::GetBytes([uint32] 2)))           # disk type: fixed
    Set-Bytes 68 ([Guid]::NewGuid().ToByteArray())                                      # unique id

    $sum = [long] 0
    foreach ($byte in $footer) { $sum += $byte }
    $checksum = [uint32] ((-bnot $sum) -band [long] [uint32]::MaxValue)
    Set-Bytes 64 (ConvertTo-BigEndian ([BitConverter]::GetBytes($checksum)))

    $stream = [IO.File]::Open($RawPath, [IO.FileMode]::Append, [IO.FileAccess]::Write)
    try { $stream.Write($footer, 0, $footer.Length) } finally { $stream.Dispose() }
}

function New-VmDisk([string] $VhdxPath) {
    $imageDir = Join-Path $CacheDir 'images'
    New-Item -ItemType Directory -Force $imageDir | Out-Null

    Write-Step 'Checking the Debian 13 cloud image'
    $sums = Invoke-Native 'curl.exe' @('-fsSL', "$DebianImageBase/SHA512SUMS")
    $line = $sums | Where-Object { $_ -match "^[0-9a-f]{128}\s+$([regex]::Escape($DebianImageFile))$" } | Select-Object -First 1
    if (-not $line) { throw "No checksum for $DebianImageFile in $DebianImageBase/SHA512SUMS." }
    $sha512 = $line.Substring(0, 128)

    # Keyed by checksum: a new "latest" image is a new file; the old one can be deleted.
    $archive = Join-Path $imageDir "$($sha512.Substring(0, 12))-$DebianImageFile"
    if (-not (Test-Path $archive)) {
        Write-Step "Downloading $DebianImageFile"
        Save-Download "$DebianImageBase/$DebianImageFile" $archive
        Assert-FileHash $archive 'SHA512' $sha512
    }

    Write-Step 'Converting the image to a VHDX'
    $work = Join-Path $imageDir 'work'
    Remove-Item -Recurse -Force $work -ErrorAction SilentlyContinue
    New-Item -ItemType Directory $work | Out-Null
    try {
        Invoke-Native $Tar @('-xf', $archive, '-C', $work)
        $raw = Join-Path $work 'disk.raw'
        # The archive stores the mostly empty disk as a sparse entry, so tar writes an NTFS
        # sparse file; Hyper-V rejects those ("must not be sparse", 0xC03A001A). Clearing the
        # flag writes the empty ranges out as zeros.
        Invoke-Native 'fsutil' @('sparse', 'setflag', $raw, '0') | Out-Null
        Add-VhdFooter $raw
        $vhd = Join-Path $work 'disk.vhd'
        Rename-Item $raw $vhd
        Convert-VHD -Path $vhd -DestinationPath $VhdxPath -VHDType Dynamic
    }
    finally {
        Remove-Item -Recurse -Force $work -ErrorAction SilentlyContinue
    }
    Resize-VHD -Path $VhdxPath -SizeBytes ($DiskGB * 1GB)
}

# --- create: cloud-init seed --------------------------------------------------------------

# cloud-init NoCloud seed: a small vfat disk labelled CIDATA holding user-data, meta-data
# and network-config. NoCloud reads that label from vfat or iso9660; vfat can be made with
# Windows' own disk cmdlets.
#   https://docs.cloud-init.io/en/latest/reference/datasources/nocloud.html
function New-SeedDisk([string] $VhdxPath) {
    $mac = ((Get-VmMac) -replace '(..)(?!$)', '$1:').ToLowerInvariant()
    $dnsServers = (Get-UpstreamDns | ForEach-Object { "'$_'" }) -join ', '

    $seed = Join-Path $CacheDir 'seed'
    Remove-Item -Recurse -Force $seed -ErrorAction SilentlyContinue
    New-Item -ItemType Directory $seed | Out-Null
    Write-Utf8File (Join-Path $seed 'user-data') (Expand-Template (Join-Path $CloudInitDir 'user-data.yaml') @{
        HOSTNAME = $VmName; DOMAIN = $Domain; USER = $VmUser; VM_IP = $VmIp
        SSH_PUBLIC_KEY = (Get-Content "$SshKey.pub" -Raw).Trim(); GUEST_AGENT = 'hyperv-daemons'
    })
    Write-Utf8File (Join-Path $seed 'network-config') @"
version: 2
ethernets:
  eth0:
    match:
      macaddress: '$mac'
    set-name: eth0
    dhcp4: false
    addresses:
      - '$VmIp/$PrefixLength'
    routes:
      - to: default
        via: '$HostIp'
    nameservers:
      addresses: [$dnsServers]
"@
    Write-Utf8File (Join-Path $seed 'meta-data') "instance-id: $VmName-$(Get-Date -Format yyyyMMddHHmmss)`nlocal-hostname: $VmName`n"

    New-VHD -Path $VhdxPath -SizeBytes 64MB -Dynamic | Out-Null
    $disk = Mount-VHD -Path $VhdxPath -Passthru | Get-Disk
    try {
        Initialize-Disk -Number $disk.Number -PartitionStyle MBR
        # Formatted before it gets a drive letter, so Explorer doesn't offer to format it.
        $partition = New-Partition -DiskNumber $disk.Number -UseMaximumSize
        Format-Volume -Partition $partition -FileSystem FAT32 -NewFileSystemLabel CIDATA -Confirm:$false | Out-Null
        $partition | Add-PartitionAccessPath -AssignDriveLetter
        $letter = (Get-Partition -DiskNumber $disk.Number -PartitionNumber $partition.PartitionNumber).DriveLetter
        Copy-Item -Path (Join-Path $seed '*') -Destination "${letter}:\"
    }
    finally {
        Dismount-VHD -Path $VhdxPath
    }
    Remove-Item -Recurse -Force $seed
}

# --- create: VM ---------------------------------------------------------------------------

function New-DevVm {
    $vmDir = Get-VmDir
    $vhdx = Join-Path $vmDir "$VmName.vhdx"
    $seedDisk = Join-Path $vmDir "$VmName-seed.vhdx"
    # Leftovers of an earlier, unfinished create.
    Remove-Item -Recurse -Force $vmDir -ErrorAction SilentlyContinue
    New-Item -ItemType Directory $vmDir | Out-Null

    New-VmDisk $vhdx
    Write-Step 'Writing the cloud-init seed disk'
    New-SeedDisk $seedDisk

    Write-Step "Creating VM $VmName ($CpuCount CPU, $MemoryGB GB, $DiskGB GB disk)"
    New-VM -Name $VmName -Generation 2 -MemoryStartupBytes ($MemoryGB * 1GB) -VHDPath $vhdx -SwitchName $SwitchName | Out-Null
    Set-VMMemory -VMName $VmName -DynamicMemoryEnabled $false
    Set-VMProcessor -VMName $VmName -Count $CpuCount
    Set-VM -Name $VmName -AutomaticCheckpointsEnabled $false -AutomaticStartAction Nothing -AutomaticStopAction ShutDown
    Set-VMNetworkAdapter -VMName $VmName -StaticMacAddress (Get-VmMac)
    Add-VMHardDiskDrive -VMName $VmName -Path $seedDisk
    Set-VMFirmware -VMName $VmName -EnableSecureBoot On -SecureBootTemplate MicrosoftUEFICertificateAuthority `
        -FirstBootDevice (Get-VMHardDiskDrive -VMName $VmName | Where-Object { $_.Path -eq $vhdx })

    # A new VM has a new host key.
    Remove-Item -Force $KnownHosts -ErrorAction SilentlyContinue
}

function Wait-VmReady {
    Write-Step "Waiting for SSH on $VmIp"
    $deadline = (Get-Date).AddMinutes(5)
    while ($true) {
        $client = New-Object Net.Sockets.TcpClient
        try {
            if ($client.ConnectAsync($VmIp, 22).Wait(2000) -and $client.Connected) { break }
        }
        catch {
            # Not listening yet.
        }
        finally {
            $client.Dispose()
        }
        if ((Get-Date) -gt $deadline) { throw "No SSH on $VmIp after 5 minutes; check the VM console in Hyper-V Manager." }
        Start-Sleep -Seconds 3
    }

    Write-Step 'Waiting for cloud-init'
    & ssh @(Get-SshArgs) "$VmUser@$VmIp" 'cloud-init status --wait' | Out-Host
    switch ($LASTEXITCODE) {
        0 { }
        2 { Write-Warning "cloud-init finished with warnings; details: .\dev\vm.ps1 ssh, then 'cloud-init status --long'." }
        default { throw "cloud-init failed (exit code $LASTEXITCODE); details: .\dev\vm.ps1 ssh, then 'cloud-init status --long'." }
    }

    Write-Step 'Waiting for the k3s node'
    Invoke-VmSsh 'sudo k3s kubectl wait --for=condition=Ready node --all --timeout=300s' | Out-Host
}

function Save-Kubeconfig {
    Write-Step "Writing $Kubeconfig"
    $text = (Invoke-VmSsh 'cat /etc/rancher/k3s/k3s.yaml') -join "`n"
    $text = $text.Replace('https://127.0.0.1:6443', "https://${VmIp}:6443")
    $text = $text -replace '(?m)^(\s*(?:-\s+)?(?:name|cluster|user|current-context):\s*)default\s*$', "`${1}$VmName"
    New-Item -ItemType Directory -Force (Split-Path $Kubeconfig) | Out-Null
    Write-Utf8File $Kubeconfig "$text`n"
}

function Invoke-Create {
    Assert-Elevated
    if (-not (Get-Module -ListAvailable Hyper-V)) {
        throw "Hyper-V isn't enabled. Enable it (then reboot) with: Enable-WindowsOptionalFeature -Online -FeatureName Microsoft-Hyper-V -All"
    }
    Assert-Tool @('ssh', 'scp', 'ssh-keygen', 'curl.exe')

    Initialize-Network

    if (-not (Test-Path $SshKey)) {
        Write-Step "Creating SSH key $SshKey"
        New-Item -ItemType Directory -Force (Split-Path $SshKey) | Out-Null
        # '""' passes an empty passphrase; Windows PowerShell drops a plain '' argument.
        Invoke-Native 'ssh-keygen' @('-q', '-t', 'ed25519', '-N', '""', '-C', $VmName, '-f', $SshKey)
    }

    if (-not (Get-DevVm)) { New-DevVm }
    if ((Get-DevVm).State -ne 'Running') {
        Write-Step "Starting $VmName"
        Start-VM -Name $VmName
    }
    Wait-VmReady
    Save-Kubeconfig
    Invoke-Dns
    Invoke-Bootstrap

    Write-Host ''
    Write-Host "$VmName is ready at $VmIp (*.$Domain)." -ForegroundColor Green
    Write-Host "kubectl: `$env:KUBECONFIG = '$Kubeconfig'"
    Write-Host 'shell:   .\dev\vm.ps1 ssh'
}

# --- dns ----------------------------------------------------------------------------------

# Windows sends only *.$Domain to the VM (NRPT rule); every other lookup keeps using the
# normal (corporate/VPN) DNS.
function Remove-NrptRule {
    $rules = @(Get-DnsClientNrptRule | Where-Object { $_.Comment -eq $DnsMarker })
    foreach ($rule in $rules) {
        Write-Removing "DNS rule for $($rule.Namespace -join ', ')"
        Remove-DnsClientNrptRule -Name $rule.Name -Force
    }
    if ($rules.Count -gt 0) { Clear-DnsClientCache }
}

function Set-NrptRule {
    $namespace = ".$Domain"
    $rules = @(Get-DnsClientNrptRule | Where-Object { $_.Namespace -contains $namespace })
    if ($rules.Count -eq 0) {
        Add-DnsClientNrptRule -Namespace $namespace -NameServers $VmIp -Comment $DnsMarker
        return
    }
    foreach ($rule in $rules) {
        if ($rule.Comment -ne $DnsMarker) {
            Write-Warning "Taking over the existing NRPT rule for $namespace ($($rule.Comment))."
        }
        if ((@($rule.NameServers) -join ',') -ne $VmIp -or $rule.Comment -ne $DnsMarker) {
            Set-DnsClientNrptRule -Name $rule.Name -NameServers $VmIp -Comment $DnsMarker
        }
    }
}

function Test-Name([string] $Name) {
    try { [Net.Dns]::GetHostAddresses($Name).IPAddressToString -contains $VmIp }
    catch { $false }
}

function Invoke-Dns {
    Assert-Elevated
    Write-Step "NRPT rule for *.$Domain to $VmIp"
    Set-NrptRule
    Clear-DnsClientCache

    $failed = @("$VmName.$Domain", "any.name.$Domain" | Where-Object { -not (Test-Name $_) })
    if ($failed.Count -gt 0) {
        Write-Warning "$($failed -join ', ') doesn't resolve to $VmIp. Is the VM running? Effective NRPT policy:"
        Get-DnsClientNrptPolicy | Format-Table Namespace, NameServers -AutoSize | Out-Host
    }
}

# --- bootstrap ----------------------------------------------------------------------------

# Copies the working tree (uncommitted changes included) into the VM and runs
# dev/bootstrap.sh there, so the host needs neither kubectl nor helm.
function Invoke-Bootstrap {
    if (-not (Test-Path $SshKey)) { throw "No SSH key $SshKey; create the VM first (.\dev\vm.ps1 create)." }
    Assert-Tool @('ssh', 'scp')

    Write-Step "Copying $RepoRoot to the VM"
    New-Item -ItemType Directory -Force $CacheDir | Out-Null
    $archive = Join-Path $CacheDir 'repo.tar'
    try {
        Invoke-Native $Tar @('-cf', $archive, '--exclude', '.git', '-C', $RepoRoot, '.')
        Invoke-Native 'scp' ((Get-SshArgs) + @('-q', $archive, "${VmUser}@${VmIp}:/tmp/$RemoteRepo.tar"))
    }
    finally {
        Remove-Item -Force $archive -ErrorAction SilentlyContinue
    }
    Invoke-VmSsh "rm -rf ~/$RemoteRepo && mkdir ~/$RemoteRepo && tar -xf /tmp/$RemoteRepo.tar -C ~/$RemoteRepo && rm /tmp/$RemoteRepo.tar"
    Invoke-VmSsh "cd ~/$RemoteRepo && bash dev/bootstrap.sh" | Out-Host
    Save-Ca
}

function Save-Ca {
    Write-Step "Writing $CaFile"
    $base64 = (Invoke-VmSsh "sudo k3s kubectl -n cert-manager get secret local-ca -o jsonpath='{.data.ca\.crt}'") -join ''
    $pem = [Text.Encoding]::ASCII.GetString([Convert]::FromBase64String($base64.Trim()))
    if ($pem -notmatch 'BEGIN CERTIFICATE') { throw "No CA certificate in cert-manager/local-ca." }
    New-Item -ItemType Directory -Force (Split-Path $CaFile) | Out-Null
    Write-Utf8File $CaFile $pem
    Write-Host "Trust it to use https://*.$Domain without warnings; see dev/README.md."
}

# --- remove, reset ------------------------------------------------------------------------

# remove and reset report only what they actually delete; this counts it.
$script:RemovedCount = 0

function Write-Removing([string] $What) {
    Write-Step "Removing $What"
    $script:RemovedCount++
}

function Remove-PathIfPresent([string] $Path, [string] $What) {
    if (Test-Path $Path) {
        Write-Removing $What
        Remove-Item -Recurse -Force $Path
    }
}

function Invoke-Remove {
    Assert-Elevated
    $vm = Get-DevVm
    if ($vm) {
        Write-Removing "VM $VmName"
        if ($vm.State -ne 'Off') { Stop-VM -Name $VmName -TurnOff -Force }
        Remove-VM -Name $VmName -Force
    }
    Remove-PathIfPresent (Get-VmDir) "VM disks $(Get-VmDir)"
    Remove-NrptRule
    Remove-PathIfPresent $Kubeconfig "kubeconfig $Kubeconfig"
    Remove-PathIfPresent $CaFile "CA certificate $CaFile"
    Remove-PathIfPresent $KnownHosts "SSH known host $KnownHosts"
}

# Everything create made, including what remove keeps for a faster next create.
function Invoke-Reset {
    Invoke-Remove
    $nat = Get-NetNat -ErrorAction SilentlyContinue | Where-Object { $_.Name -eq $SwitchName }
    if ($nat) {
        Write-Removing "NAT $SwitchName"
        $nat | Remove-NetNat -Confirm:$false
    }
    if (Get-VMSwitch -Name $SwitchName -ErrorAction SilentlyContinue) {
        Write-Removing "switch $SwitchName (and the host's $HostIp)"
        Remove-VMSwitch -Name $SwitchName -Force
    }
    Remove-PathIfPresent $SshKey "SSH key $SshKey"
    Remove-PathIfPresent "$SshKey.pub" "SSH key $SshKey.pub"
    Remove-PathIfPresent $CacheDir "cache $CacheDir"
}

function Write-RemoveSummary {
    if ($script:RemovedCount -eq 0) { Write-Host 'Nothing to remove.' }
}

# --- main ---------------------------------------------------------------------------------

switch ($Command) {
    'create'    { Invoke-Create }
    'remove'    {
        Invoke-Remove
        Write-RemoveSummary
        $kept = @()
        if (Get-VMSwitch -Name $SwitchName -ErrorAction SilentlyContinue) { $kept += "switch and NAT $SwitchName" }
        if (Test-Path $SshKey) { $kept += "SSH key $SshKey" }
        if (Test-Path $CacheDir) { $kept += "cache $CacheDir" }
        if ($kept) { Write-Host "Kept for the next create: $($kept -join ', '). '.\dev\vm.ps1 reset' removes those too." }
    }
    'reset'     { Invoke-Reset; Write-RemoveSummary }
    'dns'       { Invoke-Dns }
    'bootstrap' { Invoke-Bootstrap }
    'start'     { Assert-VmExists; Start-VM -Name $VmName }
    'stop'      { Assert-VmExists; Stop-VM -Name $VmName }
    'ssh'       { Assert-VmExists; & ssh @(Get-SshArgs -Interactive) "$VmUser@$VmIp" }
}
