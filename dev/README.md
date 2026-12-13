# Local k3s VM

A Debian 13 VM running k3s, with every component of this repository deployed
onto it. One command creates it; the same command on an existing VM only redoes
what's missing.

| Host    | Hypervisor        | Script       |
| ------- | ----------------- | ------------ |
| Windows | Hyper-V           | `dev/vm.ps1` |
| Linux   | KVM/QEMU, libvirt | `dev/vm.sh`  |

Both scripts use the same [cloud-init template](cloud-init/user-data.yaml).
They copy tracked deployment files from the Git checkout, including local edits,
and run [`bootstrap.sh`](bootstrap.sh) inside the VM. Files under
`overlays/internal/` stay on the host. You need Git on the host. The scripts use
the guest's `kubectl` and Helm.

## Create

**Windows** needs Hyper-V. From an elevated PowerShell in the repository root:

```powershell
.\dev\vm.ps1 create
$env:KUBECONFIG = "$HOME\.kube\msa-k3s"
```

**Linux** needs libvirt (`virsh`, `virt-install`), UEFI firmware for QEMU
(`edk2-ovmf` on Arch and Fedora, `ovmf` on Debian and Ubuntu), one of `xorriso`,
`genisoimage` or `cloud-localds`, and membership of the `libvirt` group. Setting
up DNS asks for `sudo`.

```sh
dev/vm.sh create
export KUBECONFIG=~/.kube/msa-k3s
```

`create`:

1. Creates a NAT network with the host at `192.168.250.1`: a Hyper-V internal
   switch and NAT, or a libvirt network with bridge `virbr-msa-k3s`.
2. Downloads the Debian 13 cloud image, checks its SHA512 and caches it
   (`%LOCALAPPDATA%\msa-k3s` or `~/.cache/msa-k3s`).
3. Creates the VM `msa-k3s` at `192.168.250.10` (4 CPU, 8 GB, 60 GB disk). On
   first boot cloud-init installs k3s (Traefik disabled), helm and dnsmasq.
4. Writes the kubeconfig `~/.kube/msa-k3s` (context `msa-k3s`) and the SSH key
   `~/.ssh/msa-k3s`.
5. Sets up DNS (see below).
6. Runs `bootstrap`, which also writes the CA certificate
   `~/.kube/msa-k3s-ca.crt` (see [HTTPS](#https)).

VM size, addresses and the domain are constants at the top of both scripts.
Change them in both, then `remove` and `create`.

## Commands

| Command     | Does                                                                                                        | Windows  |
| ----------- | ----------------------------------------------------------------------------------------------------------- | -------- |
| `create`    | network, VM, DNS, then `bootstrap`                                                                          | elevated |
| `remove`    | deletes the VM and its disks, the DNS setting, kubeconfig and CA certificate; keeps network, SSH key, cache | elevated |
| `reset`     | `remove`, plus network, SSH key and cached image (Linux: also the storage pool)                             | elevated |
| `start`     | starts the VM (Linux: also its network, and reapplies DNS)                                                  |          |
| `stop`      | shuts the VM down                                                                                           |          |
| `ssh`       | shell on the VM as `dev`                                                                                    |          |
| `dns`       | (re)applies the DNS setting                                                                                 | elevated |
| `bootstrap` | copies the deployment files to the VM and applies them                                                      |          |

`start` and `stop` on Windows need membership of _Hyper-V Administrators_.

## Updating

| What                                          | How                                                                                         |
| --------------------------------------------- | ------------------------------------------------------------------------------------------- |
| Repository components and k3s minor versions  | pull the repository, then run `bootstrap`                                                   |
| k3s patch releases                            | automatic within the channel in [`plan.yaml`](../k3s/overlays/local/plan.yaml)              |
| Debian, helm, dnsmasq and cloud-init settings | `remove`, then `create`, which also fetches the latest Debian image                         |

When an update drops or renames a resource, delete the old resource manually or
recreate the VM.

Recreating the VM deletes everything stored on it, including RabbitMQ data,
images pushed to the registry and application databases. It also creates a new CA
to trust, see [HTTPS](#https).

### Gateway API

Bootstrap configures older VMs to disable k3s's bundled `gateway-api-crd` chart
before applying the upgrade plan. If the chart is already installed, bootstrap
stops before applying manifests. Back up your Gateway API resources and check
the chart's CRD retention before disabling it. On a k3s server you manage
directly, add `gateway-api-crd` to the server's `disable` list and restart k3s
before deploying. See [K3s networking services](https://docs.k3s.io/networking/networking-services).

## DNS

dnsmasq on the VM answers every name in `*.kube.internal` with the VM's
address, where the Istio gateway routes by host name, e.g.
`https://rabbitmq.kube.internal`. The host sends only that zone to the VM, so all
other lookups keep using the normal (corporate/VPN) DNS. Pods resolve the same
names through a CoreDNS forward.

- **Windows:** an NRPT rule. Check with `Resolve-DnsName msa-k3s.kube.internal`.
- **Linux:** a per-link setting in systemd-resolved on `virbr-msa-k3s`. It lasts
  until the bridge goes away (host reboot, network stopped); `start` and `dns`
  reapply it. Check with `resolvectl query msa-k3s.kube.internal`. Without
  systemd-resolved, add the names to `/etc/hosts`.

## HTTPS

The gateway serves `*.kube.internal` on port 443 and redirects HTTP to it.
The local overlays issue its certificate from `local-ca`, a self-signed CA
that cert-manager creates on the VM (see
[Accessing services](../README.md#accessing-services)). `bootstrap` copies the
CA certificate to `~/.kube/msa-k3s-ca.crt`; it stays the same until the VM is
recreated.

Browsers and tools warn about the certificate until the host trusts that CA:

- **Windows:** `Import-Certificate -FilePath $HOME\.kube\msa-k3s-ca.crt -CertStoreLocation Cert:\CurrentUser\Root`
- **Linux:** `sudo trust anchor --store ~/.kube/msa-k3s-ca.crt` (Arch, Fedora),
  or copy it to `/usr/local/share/ca-certificates/` and run
  `sudo update-ca-certificates` (Debian, Ubuntu). Firefox keeps its own store
  unless `security.enterprise_roots.enabled` is set.
- **One-off:** `curl --cacert ~/.kube/msa-k3s-ca.crt https://rabbitmq.kube.internal`

After `remove` and `create`, the new VM has a new CA: remove the old one from
the trust store and trust the new file.

## Registry

Deployments reference images as `registry:5000/<name>:latest`. k3s mirrors that
name to the registry's NodePort `32000` over plain HTTP; the NodePort exists only
for this mirror. `krun` build pods push to the same name through a `registry`
Service in the `default` namespace.

## Troubleshooting

- **No SSH after 5 minutes:** look at the console: Hyper-V Manager, or
  `virsh -c qemu:///system console msa-k3s`.
- **Stuck on "Waiting for cloud-init" (Linux):** check the host's firewall for
  drops from `192.168.250.10` on `virbr-msa-k3s`. If UFW blocks DNS, allow the
  VM to query the bridge address:

  ```sh
  sudo ufw allow in on virbr-msa-k3s proto udp from 192.168.250.10 to 192.168.250.1 port 53
  sudo ufw allow in on virbr-msa-k3s proto tcp from 192.168.250.10 to 192.168.250.1 port 53
  ```

  If downloads are blocked too, use your firewall's routed rules to allow TCP
  ports 80 and 443 from the VM via its internet uplink to permitted destinations.
  Keep existing LAN and VPN deny rules ahead of the allow rule.

- **cloud-init problems:** `ssh` into the VM, then `cloud-init status --long`
  and `sudo cat /var/log/cloud-init-output.log`.
- **DNS on the VM:** `systemctl status local-dns`, then
  `dig @192.168.250.10 anything.kube.internal`.
- **Network address in use (Linux):** another network already has
  `192.168.250.0/24`; change the addresses in both scripts.
- **Bootstrap step fails:** fix the cause, then run `bootstrap` again; it's safe
  to re-run.
