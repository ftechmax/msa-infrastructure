#!/usr/bin/env bash
# Creates and manages the local k3s VM on KVM/QEMU (libvirt, Debian 13) and deploys
# this repository onto it. See dev/README.md. The Windows/Hyper-V twin is vm.ps1.
set -euo pipefail

usage() {
  cat <<'EOF'
Usage: dev/vm.sh <command>

  create     network, VM, k3s and dnsmasq, then dns and bootstrap
  remove     deletes the VM, its disks, the DNS setting, kubeconfig, CA certificate
  reset      remove, plus the network, storage pool, SSH key and cached image
  start      starts the VM (and its network), then reapplies dns
  stop       shuts the VM down
  ssh        shell on the VM
  dns        sends *.kube.internal lookups to the VM (systemd-resolved, sudo)
  bootstrap  copies this repository to the VM and deploys it; safe to re-run
EOF
}

# --- Settings -----------------------------------------------------------------------------
# VM settings apply when the VM is created: change them here, then remove + create.
# Keep them in sync with vm.ps1.

VM_NAME=msa-k3s
CPU_COUNT=4
MEMORY_GB=8
DISK_GB=60
HOST_IP=192.168.250.1 # host side of the network, the VM's gateway (NAT) and DNS
PREFIX_LENGTH=24
VM_IP=192.168.250.10
VM_USER=dev
DOMAIN=kube.internal # dnsmasq on the VM answers every name in it with $VM_IP

DEBIAN_IMAGE_BASE=https://cloud.debian.org/images/cloud/trixie/latest
DEBIAN_IMAGE_FILE=debian-13-generic-amd64.qcow2

# --- Paths --------------------------------------------------------------------------------

DEV_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
REPO_ROOT=$(dirname "$DEV_DIR")
LIBVIRT_URI=qemu:///system
NETWORK=$VM_NAME
BRIDGE=virbr-$VM_NAME # at most 15 characters
POOL=$VM_NAME         # libvirt dir pool under /var/lib/libvirt/images, readable by qemu
DISK_VOL=$VM_NAME.qcow2
SEED_VOL=$VM_NAME-seed.iso
CACHE_DIR=${XDG_CACHE_HOME:-$HOME/.cache}/$VM_NAME
SSH_KEY=$HOME/.ssh/$VM_NAME
KNOWN_HOSTS=$HOME/.ssh/${VM_NAME}_known_hosts
KUBECONFIG_FILE=$HOME/.kube/$VM_NAME
CA_FILE=$HOME/.kube/$VM_NAME-ca.crt # issues the gateway's *.$DOMAIN certificate
REMOTE_REPO=msa-infrastructure # in the VM user's home

# --- Helpers ------------------------------------------------------------------------------

step() { printf '\033[36m==> %s\033[0m\n' "$*"; }
warn() { printf '\033[33mWARNING: %s\033[0m\n' "$*" >&2; }
die() {
  printf '\033[31m%s\033[0m\n' "$*" >&2
  exit 1
}

require() {
  local tool
  for tool in "$@"; do
    command -v "$tool" >/dev/null || die "$tool is not installed or not on PATH."
  done
}

virsh() { command virsh --quiet --connect "$LIBVIRT_URI" "$@"; }

ssh_args=(
  -i "$SSH_KEY"
  -o IdentitiesOnly=yes
  -o "UserKnownHostsFile=$KNOWN_HOSTS"
  -o StrictHostKeyChecking=accept-new
  -o ConnectTimeout=5
)

vm_ssh() { ssh "${ssh_args[@]}" -o BatchMode=yes "$VM_USER@$VM_IP" "$@"; }

# Fills {{KEY}} placeholders in a template; fails on any placeholder left over.
render() {
  local template=$1 text pair key placeholder_re='\{\{([A-Z_]+)\}\}'
  shift
  text=$(<"$template")
  for pair in "$@"; do
    key=${pair%%=*}
    text=${text//"{{$key}}"/"${pair#*=}"}
  done
  if [[ $text =~ $placeholder_re ]]; then
    die "Template $template has no value for {{${BASH_REMATCH[1]}}}."
  fi
  printf '%s\n' "$text"
}

vm_exists() { virsh dominfo "$VM_NAME" >/dev/null 2>&1; }
vm_running() { [[ $(virsh domstate "$VM_NAME" 2>/dev/null) == running ]]; }
network_exists() { virsh net-info "$NETWORK" >/dev/null 2>&1; }
pool_exists() { virsh pool-info "$POOL" >/dev/null 2>&1; }
vol_exists() { virsh vol-info --pool "$POOL" "$1" >/dev/null 2>&1; }

# libvirt's prefix 52:54:00, then the last three octets of the IP, so the network
# config can match the NIC by MAC.
vm_mac() {
  local IFS=.
  # shellcheck disable=SC2086
  set -- $VM_IP
  printf '52:54:00:%02x:%02x:%02x' "$2" "$3" "$4"
}

assert_vm_exists() {
  vm_exists || die "VM $VM_NAME doesn't exist; create it with dev/vm.sh create."
}

# --- create: host -------------------------------------------------------------------------

check_host() {
  require virsh virt-install curl sha512sum ssh ssh-keygen tar
  [[ -e /dev/kvm ]] || warn "/dev/kvm is missing: no hardware virtualization, the VM will be very slow."
  virsh uri >/dev/null 2>&1 ||
    die "Can't connect to $LIBVIRT_URI. Start libvirtd (or virtqemud) and add yourself to the libvirt group."
}

ensure_network() {
  if ! network_exists; then
    step "Creating libvirt network $NETWORK ($HOST_IP/$PREFIX_LENGTH, NAT)"
    # No DHCP: the VM gets a static address from cloud-init.
    local xml
    xml=$(mktemp)
    cat >"$xml" <<EOF
<network>
  <name>$NETWORK</name>
  <forward mode='nat'/>
  <bridge name='$BRIDGE' stp='on' delay='0'/>
  <ip address='$HOST_IP' prefix='$PREFIX_LENGTH'/>
</network>
EOF
    virsh net-define "$xml" >/dev/null
    rm -f "$xml"
  fi
  if [[ $(virsh net-info "$NETWORK" | awk '/^Active:/ { print $2 }') != yes ]]; then
    step "Starting network $NETWORK"
    virsh net-start "$NETWORK" >/dev/null
  fi
}

# The VM's disks live in a pool libvirt manages, so qemu can read them however the
# home directory is protected. Files go in through vol-upload, so no sudo.
ensure_pool() {
  if ! pool_exists; then
    step "Creating storage pool $POOL"
    virsh pool-define-as "$POOL" dir --target "/var/lib/libvirt/images/$VM_NAME" >/dev/null
    virsh pool-build "$POOL" >/dev/null
  fi
  if [[ $(virsh pool-info "$POOL" | awk '/^State:/ { print $2 }') != running ]]; then
    virsh pool-start "$POOL" >/dev/null
  fi
}

ensure_ssh_key() {
  if [[ ! -f $SSH_KEY ]]; then
    step "Creating SSH key $SSH_KEY"
    mkdir -p "$(dirname "$SSH_KEY")"
    ssh-keygen -q -t ed25519 -N '' -C "$VM_NAME" -f "$SSH_KEY"
  fi
}

# --- create: VM ---------------------------------------------------------------------------

# Prints the path of the cached, checksum-verified Debian cloud image.
download_image() {
  local image_dir=$CACHE_DIR/images sums sha512 image
  mkdir -p "$image_dir"
  step 'Checking the Debian 13 cloud image' >&2
  sums=$(curl -fsSL "$DEBIAN_IMAGE_BASE/SHA512SUMS")
  sha512=$(awk -v f="$DEBIAN_IMAGE_FILE" '$2 == f { print $1 }' <<<"$sums")
  [[ $sha512 =~ ^[0-9a-f]{128}$ ]] || die "No checksum for $DEBIAN_IMAGE_FILE in $DEBIAN_IMAGE_BASE/SHA512SUMS."

  # Keyed by checksum: a new "latest" image is a new file.
  image=$image_dir/${sha512:0:12}-$DEBIAN_IMAGE_FILE
  if [[ ! -f $image ]]; then
    step "Downloading $DEBIAN_IMAGE_FILE" >&2
    curl -fL --retry 3 -# -o "$image.part" "$DEBIAN_IMAGE_BASE/$DEBIAN_IMAGE_FILE"
    if ! sha512sum --quiet -c - <<<"$sha512  $image.part" >&2; then
      rm -f "$image.part"
      die "SHA512 of $DEBIAN_IMAGE_FILE doesn't match the published checksum; deleted it, run again."
    fi
    mv "$image.part" "$image"
  fi
  printf '%s\n' "$image"
}

# Writes the cloud-init NoCloud seed (an ISO labelled cidata) to $1.
#   https://docs.cloud-init.io/en/latest/reference/datasources/nocloud.html
make_seed_iso() {
  local iso=$1 seed=$CACHE_DIR/seed
  rm -rf "$seed"
  mkdir -p "$seed"
  render "$DEV_DIR/cloud-init/user-data.yaml" \
    HOSTNAME="$VM_NAME" DOMAIN="$DOMAIN" USER="$VM_USER" VM_IP="$VM_IP" \
    SSH_PUBLIC_KEY="$(<"$SSH_KEY.pub")" GUEST_AGENT=qemu-guest-agent >"$seed/user-data"
  cat >"$seed/network-config" <<EOF
version: 2
ethernets:
  eth0:
    match:
      macaddress: '$(vm_mac)'
    set-name: eth0
    dhcp4: false
    addresses:
      - '$VM_IP/$PREFIX_LENGTH'
    routes:
      - to: default
        via: '$HOST_IP'
    nameservers:
      addresses: ['$HOST_IP']
EOF
  printf 'instance-id: %s-%s\nlocal-hostname: %s\n' "$VM_NAME" "$(date +%Y%m%d%H%M%S)" "$VM_NAME" >"$seed/meta-data"

  local files=("$seed/user-data" "$seed/meta-data" "$seed/network-config")
  if command -v xorriso >/dev/null; then
    xorriso -as mkisofs -quiet -o "$iso" -V cidata -J -R "${files[@]}"
  elif command -v genisoimage >/dev/null; then
    genisoimage -quiet -o "$iso" -V cidata -J -R "${files[@]}"
  elif command -v mkisofs >/dev/null; then
    mkisofs -quiet -o "$iso" -V cidata -J -R "${files[@]}"
  elif command -v cloud-localds >/dev/null; then
    cloud-localds -N "$seed/network-config" "$iso" "$seed/user-data" "$seed/meta-data"
  else
    die 'Making the cloud-init seed needs xorriso, genisoimage, mkisofs or cloud-localds.'
  fi
  rm -rf "$seed"
}

upload_volume() {
  local name=$1 file=$2 format=$3
  if vol_exists "$name"; then virsh vol-delete --pool "$POOL" "$name" >/dev/null; fi
  virsh vol-create-as "$POOL" "$name" "$(stat -c %s "$file")" --format "$format" >/dev/null
  virsh vol-upload --pool "$POOL" "$name" "$file"
}

osinfo() {
  local known_os
  known_os=$(command virt-install --osinfo list 2>/dev/null || true)
  if grep -qw debian13 <<<"$known_os"; then
    echo debian13
  elif grep -qw linux2022 <<<"$known_os"; then
    echo linux2022
  else
    echo detect=on,require=off
  fi
}

new_vm() {
  local image iso=$CACHE_DIR/seed.iso
  image=$(download_image)

  step "Uploading the disk to pool $POOL ($DISK_GB GB)"
  upload_volume "$DISK_VOL" "$image" qcow2
  # Picks up the uploaded image's own size before growing it.
  virsh pool-refresh "$POOL" >/dev/null
  virsh vol-resize --pool "$POOL" "$DISK_VOL" "${DISK_GB}G" >/dev/null

  step 'Writing the cloud-init seed'
  make_seed_iso "$iso"
  upload_volume "$SEED_VOL" "$iso" raw
  rm -f "$iso"

  step "Creating VM $VM_NAME ($CPU_COUNT CPU, $MEMORY_GB GB, $DISK_GB GB disk)"
  command virt-install --connect "$LIBVIRT_URI" --quiet \
    --name "$VM_NAME" \
    --osinfo "$(osinfo)" \
    --vcpus "$CPU_COUNT" \
    --cpu host-passthrough \
    --memory $((MEMORY_GB * 1024)) \
    --disk "vol=$POOL/$DISK_VOL,bus=virtio" \
    --disk "vol=$POOL/$SEED_VOL,device=cdrom" \
    --network "network=$NETWORK,model=virtio,mac=$(vm_mac)" \
    --graphics none \
    --console pty,target_type=serial \
    --import \
    --noautoconsole

  # A new VM has a new host key.
  rm -f "$KNOWN_HOSTS"
}

wait_ready() {
  step "Waiting for SSH on $VM_IP"
  local deadline=$((SECONDS + 300))
  until timeout 2 bash -c "</dev/tcp/$VM_IP/22" 2>/dev/null; do
    ((SECONDS < deadline)) || die "No SSH on $VM_IP after 5 minutes; check the console: virsh -c $LIBVIRT_URI console $VM_NAME"
    sleep 3
  done

  step 'Waiting for cloud-init'
  local status=0
  vm_ssh 'cloud-init status --wait' || status=$?
  case $status in
  0) ;;
  2) warn "cloud-init finished with warnings; details: dev/vm.sh ssh, then 'cloud-init status --long'." ;;
  *) die "cloud-init failed (exit code $status); details: dev/vm.sh ssh, then 'cloud-init status --long'." ;;
  esac

  step 'Waiting for the k3s node'
  vm_ssh 'sudo k3s kubectl wait --for=condition=Ready node --all --timeout=300s'
}

save_kubeconfig() {
  step "Writing $KUBECONFIG_FILE"
  mkdir -p "$(dirname "$KUBECONFIG_FILE")"
  vm_ssh 'cat /etc/rancher/k3s/k3s.yaml' |
    sed -E \
      -e "s#https://127\.0\.0\.1:6443#https://$VM_IP:6443#" \
      -e "s/^(\s*(- )?(name|cluster|user|current-context):\s*)default\s*$/\1$VM_NAME/" \
      >"$KUBECONFIG_FILE"
  chmod 600 "$KUBECONFIG_FILE"
}

cmd_create() {
  check_host
  ensure_network
  ensure_pool
  ensure_ssh_key
  vm_exists || new_vm
  if ! vm_running; then
    step "Starting $VM_NAME"
    virsh start "$VM_NAME" >/dev/null
  fi
  wait_ready
  save_kubeconfig
  cmd_dns
  cmd_bootstrap

  printf '\n\033[32m%s is ready at %s (*.%s).\033[0m\n' "$VM_NAME" "$VM_IP" "$DOMAIN"
  echo "kubectl: export KUBECONFIG=$KUBECONFIG_FILE"
  echo 'shell:   dev/vm.sh ssh'
}

# --- dns ----------------------------------------------------------------------------------

# Per-link settings in systemd-resolved: only *.$DOMAIN goes to the VM, everything
# else keeps using the host's normal DNS. They last until the bridge goes away
# (network stopped, host rebooted); start reapplies them.
cmd_dns() {
  if ! command -v resolvectl >/dev/null || ! systemctl is-active --quiet systemd-resolved; then
    warn "systemd-resolved isn't running; point *.$DOMAIN at $VM_IP yourself, e.g. in /etc/hosts:"
    echo "  $VM_IP rabbitmq.$DOMAIN" >&2
    return
  fi
  ip link show "$BRIDGE" >/dev/null 2>&1 || die "Bridge $BRIDGE doesn't exist; start the VM first (dev/vm.sh start)."

  step "Sending *.$DOMAIN to $VM_IP via $BRIDGE (sudo)"
  sudo resolvectl dns "$BRIDGE" "$VM_IP"
  sudo resolvectl domain "$BRIDGE" "~$DOMAIN"
  sudo resolvectl default-route "$BRIDGE" false

  local name
  for name in "$VM_NAME.$DOMAIN" "any.name.$DOMAIN"; do
    if ! resolvectl query --legend=no "$name" 2>/dev/null | grep -qF "$VM_IP"; then
      warn "$name doesn't resolve to $VM_IP yet. Is the VM running? Check: resolvectl status $BRIDGE"
    fi
  done
}

# --- bootstrap ----------------------------------------------------------------------------

cmd_bootstrap() {
  [[ -f $SSH_KEY ]] || die "No SSH key $SSH_KEY; create the VM first (dev/vm.sh create)."
  step "Copying $REPO_ROOT to the VM"
  tar -C "$REPO_ROOT" --exclude=.git -cf - . |
    vm_ssh "rm -rf ~/$REMOTE_REPO && mkdir ~/$REMOTE_REPO && tar -xf - -C ~/$REMOTE_REPO"
  vm_ssh "cd ~/$REMOTE_REPO && bash dev/bootstrap.sh"
  save_ca
}

save_ca() {
  step "Writing $CA_FILE"
  local pem
  pem=$(vm_ssh "sudo k3s kubectl -n cert-manager get secret local-ca -o jsonpath='{.data.ca\.crt}'" | base64 -d)
  [[ $pem == *'BEGIN CERTIFICATE'* ]] || die "No CA certificate in cert-manager/local-ca."
  mkdir -p "$(dirname "$CA_FILE")"
  printf '%s\n' "$pem" >"$CA_FILE"
  echo "Trust it to use https://*.$DOMAIN without warnings; see dev/README.md."
}

# --- remove, reset ------------------------------------------------------------------------

# remove and reset report only what they actually delete; this counts it.
removed=0
removing() {
  step "Removing $*"
  removed=$((removed + 1))
}

remove_path() {
  if [[ -e $1 ]]; then
    removing "$2"
    rm -rf "$1"
  fi
}

cmd_remove() {
  if vm_exists; then
    removing "VM $VM_NAME and its disks"
    vm_running && virsh destroy "$VM_NAME" >/dev/null
    # --nvram in case virt-install picked UEFI firmware.
    virsh undefine "$VM_NAME" --remove-all-storage --nvram >/dev/null
  fi
  if pool_exists; then
    local vol
    for vol in "$DISK_VOL" "$SEED_VOL"; do
      if vol_exists "$vol"; then
        removing "volume $vol"
        virsh vol-delete --pool "$POOL" "$vol" >/dev/null
      fi
    done
  fi
  if ip link show "$BRIDGE" >/dev/null 2>&1 && command -v resolvectl >/dev/null &&
    resolvectl dns "$BRIDGE" 2>/dev/null | grep -qF "$VM_IP"; then
    removing "DNS setting on $BRIDGE (sudo)"
    sudo resolvectl revert "$BRIDGE"
  fi
  remove_path "$KUBECONFIG_FILE" "kubeconfig $KUBECONFIG_FILE"
  remove_path "$CA_FILE" "CA certificate $CA_FILE"
  remove_path "$KNOWN_HOSTS" "SSH known host $KNOWN_HOSTS"
}

# Everything create made, including what remove keeps for a faster next create.
cmd_reset() {
  cmd_remove
  if pool_exists; then
    removing "storage pool $POOL"
    virsh pool-destroy "$POOL" >/dev/null 2>&1 || true
    virsh pool-delete "$POOL" >/dev/null
    virsh pool-undefine "$POOL" >/dev/null
  fi
  if network_exists; then
    removing "network $NETWORK"
    virsh net-destroy "$NETWORK" >/dev/null 2>&1 || true
    virsh net-undefine "$NETWORK" >/dev/null
  fi
  remove_path "$SSH_KEY" "SSH key $SSH_KEY"
  remove_path "$SSH_KEY.pub" "SSH key $SSH_KEY.pub"
  remove_path "$CACHE_DIR" "cache $CACHE_DIR"
}

remove_summary() {
  ((removed > 0)) || echo 'Nothing to remove.'
}

# --- main ---------------------------------------------------------------------------------

case ${1:-} in
create) cmd_create ;;
remove)
  require virsh
  cmd_remove
  remove_summary
  kept=()
  network_exists && kept+=("network $NETWORK")
  pool_exists && kept+=("storage pool $POOL")
  [[ -f $SSH_KEY ]] && kept+=("SSH key $SSH_KEY")
  [[ -d $CACHE_DIR ]] && kept+=("cache $CACHE_DIR")
  if ((${#kept[@]})); then
    printf -v joined '%s, ' "${kept[@]}"
    echo "Kept for the next create: ${joined%, }. 'dev/vm.sh reset' removes those too."
  fi
  ;;
reset)
  require virsh
  cmd_reset
  remove_summary
  ;;
start)
  require virsh
  assert_vm_exists
  ensure_network
  vm_running || virsh start "$VM_NAME" >/dev/null
  wait_ready
  cmd_dns
  ;;
stop)
  require virsh
  assert_vm_exists
  virsh shutdown "$VM_NAME" >/dev/null
  ;;
ssh)
  assert_vm_exists
  exec ssh "${ssh_args[@]}" "$VM_USER@$VM_IP"
  ;;
dns) cmd_dns ;;
bootstrap) cmd_bootstrap ;;
*)
  usage
  exit 1
  ;;
esac
