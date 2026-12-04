# ⛴️ Ferryman

> *Carries your VMs across the river from VMware and VirtualBox to Proxmox VE, and makes sure they wake up on the other side.*

**Ferryman** is a single Bash script that imports **OVA, OVF, VMX and VMDK** virtual machines into Proxmox VE. It creates the VM, imports every disk, picks hardware the guest can actually boot on and, in v2, **looks inside the guest disk** to fix the network problems that usually leave an imported VM with no IP.

It's built for the awkward cases: old VulnHub boxes, VirtualBox appliances, VMware exports with split disks, Windows guests without VirtIO drivers.

```
 ___                                 
| __|__ _ _ _ _ _  _ _ __  __ _ _ _  
| _/ -_) '_| '_| || | '  \/ _` | ' \ 
|_|\___|_| |_|  \_, |_|_|_\__,_|_||_|
                |__/                 
```

---

## ✨ What it does

**Imports almost anything VMware or VirtualBox produces**
- `.ova` archives: extracted, checked against their `.mf` manifest, parsed and imported
- `.ovf` descriptors with their disks alongside
- `.vmx` configs: every attached disk, in the right order, with memory, CPUs and firmware
- `.vmdk` files, one or several, including split (`-s001`) and flat (`-flat`) extents
- gzip-compressed disks inside OVFs

**Picks safe hardware automatically**
- Memory, cores, firmware (BIOS or UEFI) and OS type come from the source
- Raw disks on LVM/ZFS, qcow2 on file-based storage
- Windows gets SATA + e1000, because it has no VirtIO drivers yet

**Looks inside the guest before choosing hardware** *(v2)*
- Reads the guest kernel's driver list. If a kernel lacks virtio-scsi it gets SATA, and if it lacks SATA (AHCI) support it gets IDE
- Uses a virtio NIC only if the guest has the driver, otherwise e1000
- For FreeBSD, matches the NIC to whatever `rc.conf` expects (`em0` → e1000, `vtnet0` → virtio, `re0` → rtl8139, `vmx0` → vmxnet3)
- Warns when the initramfs is host-only and may only hold the old VM's disk driver

**Fixes the guest's network config** *(v2)*
- Renames VirtualBox/VMware interface names (`enp0s3`, `enp0s17`, `ens33`, `ens160`…) to `ens18`, the name the NIC gets on Proxmox
- Points udev `70-persistent-net.rules`, ifcfg `HWADDR`, netplan `macaddress` and systemd `.link` matches at the new MAC
- Covers ifupdown, netplan, systemd-networkd, RHEL/CentOS ifcfg and NetworkManager
- Only edits the **imported copy**. Your source files are never touched, and every changed file is backed up inside the guest

**Finds the IP for you** *(v2)*
- With `--start`, waits for DHCP and prints the VM's IP, found by its MAC
- `--find-ip` looks it up for any running VM
- `--repair` runs the checks and fixes on a VM you've already imported

**Safe to try**
- `--dry-run` shows the full plan, including what it found inside the guest, and changes nothing
- Asks before it creates anything (skip with `-y`)
- Removes a half-built VM automatically if anything fails

---

## Requirements

Run it **as root on a Proxmox VE node**. The core needs only what Proxmox already ships: `qm`, `pvesm`, `pvesh`, `qemu-img`, `python3`, `tar`.

For the v2 guest checks, fixes and IP lookup:

```bash
apt install python3-guestfs libguestfs-tools arp-scan
```

Without these, Ferryman still imports as normal and simply skips the guest checks (like v1). The first guest check takes about a minute while libguestfs builds its appliance; later runs are quicker.

---

## Quick start

```bash
wget https://raw.githubusercontent.com/Mr-Whiskerss/ferryman/main/ferryman.sh
chmod +x ferryman.sh

# See the plan first
./ferryman.sh --dry-run ~/vulnhub/mrRobot.ova

# Import it, boot it and print its IP
./ferryman.sh --start ~/vulnhub/mrRobot.ova
```

Example plan for a VirtualBox VulnHub box:

```
================ Import plan ================
  Source:      jangow-01.ova (appliance)
  Built in:    VirtualBox
  Inside:      Ubuntu 16.04.1 LTS (kernel 4.4.0-31-generic)
  Drivers:     virtio-scsi yes, virtio-net yes, AHCI yes, initramfs: most
  Guest net:   enp0s17 via ifupdown -> will be ens18
  Guest fix:   yes - configured for enp0s17, but on Proxmox it will be ens18
  VMID:        104
  Name:        jangow-01
  ...
  Network:     virtio,bridge=vmbr0
  Disk bus:    scsi
=============================================
```

…and at the end:

```
[+] VM 104 is up at 192.168.1.87  (MAC bc:24:11:b0:9b:62)
```

---

## Usage

```
ferryman.sh [options] <file.ova | file.ovf | file.vmx | disk.vmdk [disk2.vmdk ...]>
ferryman.sh --repair VMID [--start]
ferryman.sh --find-ip VMID
```

### Target

| Option | Description |
|---|---|
| `-i, --vmid ID` | VM ID to create (default: next free ID) |
| `-s, --storage NAME` | Storage for the disks (default: `local-lvm`) |
| `-n, --name NAME` | VM name (default: from the OVF/VMX or file name) |
| `-b, --bridge NAME` | Network bridge (default: `vmbr0`) |
| `--vlan TAG` | VLAN tag for the NIC |

### Hardware overrides

Everything here is detected automatically. Anything you set always wins over detection.

| Option | Description |
|---|---|
| `-m, --memory MB` | RAM in MB |
| `-c, --cores N` | vCPU cores |
| `--bus TYPE` | Disk bus: `scsi`, `sata`, `ide`, `virtio` |
| `--nic MODEL` | NIC: `virtio`, `e1000`, `e1000e`, `vmxnet3`, `rtl8139` |
| `--bios TYPE` | `seabios` (legacy BIOS) or `ovmf` (UEFI) |
| `--ostype TYPE` | `l26`, `win11`, `win10`, `win8`, `win7`, `other`… |
| `--cpu TYPE` | CPU type (default: `x86-64-v2-AES`; `host` for max speed) |
| `--format FMT` | `qcow2`, `raw` or `vmdk` (file-based storage only) |

### Guest checks and fixes

| Option | Description |
|---|---|
| `--no-inspect` | Don't look inside the guest disk (v1 behaviour) |
| `--no-fix` | Inspect and report, but never change the imported disk |
| `--repair VMID` | Check and fix a VM you've already imported (shut it down first) |

### After import

| Option | Description |
|---|---|
| `--start` | Start the VM, wait for DHCP and print its IP |
| `--ip-wait SECS` | How long to wait for an IP (default: 180) |
| `--no-wait` | With `--start`, don't wait for an IP |
| `--find-ip VMID` | Look up the IP of a running VM by its MAC |

### Behaviour

| Option | Description |
|---|---|
| `--vmx FILE` | Read VM settings from this `.vmx` (VMDK mode) |
| `--workdir DIR` | Where OVAs are extracted (default: `/var/tmp`) |
| `--no-verify` | Skip OVA manifest checksum verification |
| `--keep-on-fail` | Don't delete the half-built VM if something fails |
| `--dry-run` | Show what would happen, change nothing |
| `-y, --yes` | Don't ask for confirmation |
| `-V, --version` | Show the version |
| `-h, --help` | Show help |

---

## Examples

```bash
# Import onto ZFS, attach to an isolated bridge, boot and get the IP
./ferryman.sh -s local-zfs -b vmbr1 --start /mnt/nfs/appliance.ova

# A bare VMDK with your own sizing
./ferryman.sh -n web01 -m 4096 -c 2 /mnt/usb/web01/web01.vmdk

# A VMware VM, all disks and settings from its .vmx
./ferryman.sh /mnt/usb/dc01/dc01.vmx

# Fix a VulnHub box you imported earlier that never got an IP
qm shutdown 103
./ferryman.sh --repair 103 --start

# Just tell me the IP
./ferryman.sh --find-ip 103

# Report what's wrong inside a disk without changing it
./ferryman.sh --dry-run --no-fix ~/vulnhub/basic_pentesting_1.ova
```

---

## How the guest checks work

Ferryman uses **libguestfs** to open the disk in a small, isolated appliance. It never boots the guest itself.

1. **Before import** it opens the *source* disk read-only, so the plan and `--dry-run` can show what it found.
2. It reads the newest kernel's `modules.dep` / `modules.builtin` to see which disk and network drivers exist, and the initramfs config to see whether those drivers will be available at boot.
3. It reads the network config to find the interface name the guest expects and anything pinned to the old MAC.
4. **After import** it edits only the *imported* volume, with the VM still stopped:

| Problem found | Fix |
|---|---|
| Interface named for VirtualBox/VMware (`enp0s3`, `ens33`…) | Renamed to `ens18` in every config file that uses it |
| udev rule binds `eth0` to the old MAC | Rule re-pointed at the new MAC, so the name stays `eth0` |
| ifcfg `HWADDR=` is the old MAC | Replaced with the new MAC (and `ifcfg-<old>` renamed) |
| netplan `macaddress:` / `.link` `MACAddress=` | Replaced with the new MAC, if there's only one |
| Kernel lacks virtio-scsi / AHCI | Disk attached on SATA / IDE instead |
| Kernel lacks virtio-net | NIC set to e1000 |
| FreeBSD expects `em0`, `re0`, `vmx0`… | NIC model chosen to match |

Every file it changes is backed up **inside the guest** under `/var/backups/ferryman/`, a path that no network service reads.

### Why it matters for VulnHub

VulnHub boxes are built to be broken into, not logged into, so you can't simply fix the network from a shell. They're usually built in VirtualBox (`enp0s3`, `enp0s17`) or VMware (`ens33`, old MAC-pinned udev rules), and on Proxmox the NIC becomes `ens18` with a new MAC. The box boots, never asks for an IP, and you're left editing GRUB. Ferryman catches this before first boot.

> Changing a box's network config is setup, not a spoiler: Ferryman doesn't read or change anything else.

---

## Limits and gotchas

- **BSD disks are read-only to Ferryman.** Linux can't safely write UFS, so if a BSD guest expects a card Proxmox can't emulate (e.g. VirtualBox's `le0`), Ferryman tells you to boot single-user and add `ifconfig_em0="DHCP"` to `/etc/rc.conf`.
- **Windows guests aren't edited.** They get SATA + e1000; install the VirtIO drivers afterwards if you want faster hardware.
- **Host-only initramfs** (Debian `MODULES=dep`, RHEL/CentOS dracut). Ferryman prefers SATA and warns you. If boot drops to an initramfs/dracut shell, re-import with `--bus ide` or boot the rescue kernel.
- **IP lookup needs the host on the same network.** arp-scan runs on the VM's bridge. If the NIC has a VLAN tag the host isn't on, it can't see the VM.
- **Guest fixes need local storage.** LVM, LVM-thin, ZFS and directory storage work; Ceph RBD and iSCSI are skipped with a warning.
- **One VM per OVF.** Multi-VM OVFs import the first VM only.
- **Static IPs are kept.** Ferryman renames interfaces but doesn't change how they get their address.

---

## Isolate vulnerable machines

Deliberately vulnerable VMs shouldn't sit on your main LAN. Put them on their own bridge or VLAN and point Ferryman at it with `-b` / `--vlan`.

---

## Changelog

### 2.0.0
- Guest inspection with libguestfs: kernel drivers, initramfs type, network config, OS type
- Hardware chosen from what the guest supports (disk bus and NIC), including FreeBSD NIC matching
- Automatic network fixes on the imported copy: interface renames and MAC-pinned rules, with backups
- `--start` now waits for DHCP and prints the IP; new `--find-ip`, `--ip-wait`, `--no-wait`
- New `--repair VMID` for VMs already imported
- New `--no-inspect` and `--no-fix`
- Detects whether an OVA was built in VirtualBox or VMware
- `rtl8139` accepted by `--nic`; `--nic` values validated

### 1.0.0
- Initial release: OVA/OVF/VMX/VMDK import, manifest verification, automatic hardware defaults, dry-run, cleanup on failure

---

## Disclaimer

Ferryman creates VMs and edits the network config of the disks it imports. Read the script before running it as root, try `--dry-run` first, and keep backups of anything you care about. Use it at your own risk.

---

<div align="center">

*Part of a small fleet of nautical homelab and security tools by [Mr-Whiskerss](https://github.com/Mr-Whiskerss): Meridian, Careen, Sternwatch, Astrolabe, Azimuth and Sextant.*

</div>
