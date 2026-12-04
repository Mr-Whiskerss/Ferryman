#!/usr/bin/env bash
# =============================================================================
#  ferryman  -  Ferry VMware/VirtualBox disks & appliances across to Proxmox VE
#  https://github.com/Mr-Whiskerss/ferryman
#
#  Point it at any of:
#    appliance.ova            OVA archive (extracted, verified, parsed, imported)
#    appliance.ovf            Already-extracted OVF (disk files next to it)
#    machine.vmx              VMware VM config (all its disks + settings)
#    disk.vmdk [disk2.vmdk]   One or more VMDKs (attached in the order given;
#                             settings read from a .vmx in the same folder if
#                             there is one, otherwise sensible defaults)
#
#  It creates a VM, converts/imports every disk onto your chosen storage,
#  attaches them, sets the boot order and picks safe hardware defaults.
#
#  v2: looks INSIDE the guest disk first (needs python3-guestfs) and
#    * picks a disk bus + NIC the guest kernel actually has drivers for
#      (old kernels lack virtio-scsi; some lack AHCI; BSD needs a NIC that
#      matches its rc.conf)
#    * fixes the imported copy's network config so it comes up on Proxmox:
#      VirtualBox/VMware NIC names (enp0s3, ens33...) -> ens18, and udev /
#      ifcfg rules pinned to the old MAC re-pointed at the new one
#    * with --start, waits for DHCP and prints the VM's IP address
#    * --repair VMID runs the same checks/fixes on a VM you already imported
#  The source files are never modified - only the imported copy.
#
#  Run as root on a Proxmox VE node. Use --dry-run first to see the plan.
# =============================================================================
set -Eeuo pipefail
shopt -s nocasematch

VERSION="2.0.0"

# ----------------------------- defaults --------------------------------------
VMID=""
STORAGE="local-lvm"
NAME=""
MEMORY=""
CORES=""
BRIDGE="vmbr0"
VLAN=""
BUS=""            # scsi|sata|ide|virtio   (auto from guest/OS if empty)
NIC_MODEL=""      # virtio|e1000|e1000e|vmxnet3|rtl8139 (auto if empty)
BIOS=""           # seabios|ovmf           (auto from source firmware)
OSTYPE=""         # l26|win11|win10|win8|win7|other... (auto)
CPU_TYPE="x86-64-v2-AES"
FORMAT=""         # qcow2|raw|vmdk         (auto from storage type)
VMX_FILE=""
WORKDIR="/var/tmp"
START=0
VERIFY=1
DRY_RUN=0
KEEP_ON_FAIL=0
ASSUME_YES=0
INSPECT=1         # look inside the guest disk (python3-guestfs)
FIX=1             # fix the imported copy's network config when needed
WAIT_IP=1         # with --start, wait for and print the IP
IP_WAIT=180       # seconds
REPAIR_ID=""      # --repair VMID
FINDIP_ID=""      # --find-ip VMID

# ----------------------------- state -----------------------------------------
INPUTS=()
DISKS=()
DISK_COMP=()
DISK_SIZE=()
M_NAME="" M_MEMORY="" M_CPUS="" M_FIRMWARE="" M_OSHINT="" M_OSTYPE="" M_SOURCE=""
WORK_TMP=""
VM_CREATED=0
SUCCESS=0
FILEBASED=0
GUESTFS_OK=0
BOOT_VOL=""
FOUND_IP=""
VP="" VF=""
# guest inspection results
G_INSPECTED=0 G_TYPE="" G_PRODUCT="" G_KERNEL="" G_VSCSI=0 G_VNET=0 G_AHCI=1
G_INITRD="" G_NICS="" G_NETCFG="" G_TARGET="" G_NEEDFIX=0 G_REASON=""
G_WARNS=()

# ----------------------------- output helpers --------------------------------
if [[ -t 1 ]]; then
  C_R=$'\e[31m' C_G=$'\e[32m' C_Y=$'\e[33m' C_B=$'\e[36m' C_W=$'\e[1m' C_0=$'\e[0m'
else
  C_R="" C_G="" C_Y="" C_B="" C_W="" C_0=""
fi
info() { echo "${C_B}[*]${C_0} $*"; }
ok()   { echo "${C_G}[+]${C_0} $*"; }
warn() { echo "${C_Y}[!]${C_0} $*" >&2; }
die()  { echo "${C_R}[x]${C_0} $*" >&2; exit 1; }
hr()   { numfmt --to=iec --suffix=B "$1" 2>/dev/null || echo "$1 bytes"; }

run() {
  if (( DRY_RUN )); then
    printf '    %s(dry-run)%s' "$C_Y" "$C_0"; printf ' %q' "$@"; echo
  else
    printf '    %s>%s' "$C_B" "$C_0"; printf ' %q' "$@"; echo
    "$@"
  fi
}

usage() {
  cat <<EOF
${C_W}ferryman ${VERSION}${C_0}
${C_W}Usage:${C_0} $(basename "$0") [options] <file.ova | file.ovf | file.vmx | disk.vmdk [disk2.vmdk ...]>
       $(basename "$0") --repair VMID [--start]
       $(basename "$0") --find-ip VMID

${C_W}Target options:${C_0}
  -i, --vmid ID         VM ID to create (default: next free ID)
  -s, --storage NAME    Storage for the disks (default: $STORAGE)
  -n, --name NAME       VM name (default: taken from OVF/VMX or file name)
  -b, --bridge NAME     Network bridge (default: $BRIDGE)
      --vlan TAG        VLAN tag for the NIC

${C_W}Hardware overrides (auto-detected if omitted):${C_0}
  -m, --memory MB       RAM in MB
  -c, --cores N         vCPU cores
      --bus TYPE        Disk bus: scsi | sata | ide | virtio
      --nic MODEL       NIC model: virtio | e1000 | e1000e | vmxnet3 | rtl8139
      --bios TYPE       seabios (legacy BIOS) | ovmf (UEFI)
      --ostype TYPE     l26 | win11 | win10 | win8 | win7 | other ...
      --cpu TYPE        CPU type (default: $CPU_TYPE; 'host' for max speed)
      --format FMT      qcow2 | raw | vmdk (file-based storage only)

${C_W}Guest checks & fixes${C_0} (need: apt install python3-guestfs libguestfs-tools):
      --no-inspect      Don't look inside the guest disk (v1 behaviour)
      --no-fix          Inspect and report, but never change the imported disk
      --repair VMID     Check/fix a VM you've already imported (shut it down first)

${C_W}After import:${C_0}
      --start           Start the VM, wait for DHCP and print its IP
      --ip-wait SECS    How long to wait for an IP (default: $IP_WAIT)
      --no-wait         With --start: don't wait for an IP
      --find-ip VMID    Look up the IP of a running VM by its MAC (needs arp-scan)

${C_W}Behaviour:${C_0}
      --vmx FILE        Read VM settings from this .vmx (VMDK mode)
      --workdir DIR     Where OVAs are extracted (default: $WORKDIR)
      --no-verify       Skip OVA manifest (.mf) checksum verification
      --keep-on-fail    Don't delete the half-built VM if something fails
      --dry-run         Show what would happen, change nothing
  -y, --yes             Don't ask for confirmation
  -h, --help            This help

${C_W}Examples:${C_0}
  $(basename "$0") --dry-run /mnt/nfs/appliance.ova
  $(basename "$0") -s local-zfs -b vmbr1 --start /root/vulnhub/mrRobot.ova
  $(basename "$0") -n web01 -m 4096 -c 2 /mnt/usb/web01/web01.vmdk
  $(basename "$0") --repair 103 --start
  $(basename "$0") --find-ip 103
EOF
}

# ----------------------------- OVF / VMX parser (python3) --------------------
IFS= read -r -d '' PY_PARSER <<'PY' || true
import sys, re, os
import xml.etree.ElementTree as ET

mode, path = sys.argv[1], sys.argv[2]
out, disks = {}, []

def map_os(hint):
    h = (hint or "").lower()
    if re.search(r"(^|[^a-z])win", h):            # avoid matching 'darwin'
        if re.search(r"windows ?11|win11|2022|2025", h): return "win11"
        if re.search(r"windows ?9|windows ?10|win10|2016|2019", h): return "win10"
        if re.search(r"windows ?8|2012", h): return "win8"
        if re.search(r"windows ?7|2008", h): return "win7"
        return "win10"
    if "solaris" in h: return "solaris"
    if re.search(r"bsd", h): return "other"
    if re.search(r"linux|ubuntu|debian|rhel|red ?hat|centos|sles|suse|fedora|"
                 r"rocky|alma|oracle|photon|coreos|mint|arch|amazon", h):
        return "l26"
    return ""

def ln(tag): return tag.rsplit("}", 1)[-1]
def a(el, name):
    for k, v in el.attrib.items():
        if ln(k) == name: return v
    return None

if mode == "ovf":
    raw = open(path, errors="replace").read().lower()
    if "virtualbox" in raw or "vbox:" in raw: out["SOURCE"] = "VirtualBox"
    elif "vmware" in raw or "vmx-" in raw:    out["SOURCE"] = "VMware"
    root = ET.parse(path).getroot()
    files, disk_file = {}, {}
    for el in root.iter():
        t = ln(el.tag)
        if t == "File":
            files[a(el, "id")] = (a(el, "href"), a(el, "compression") or "")
        elif t == "Disk":
            disk_file[a(el, "diskId")] = a(el, "fileRef")
    systems = [e for e in root.iter() if ln(e.tag) == "VirtualSystem"]
    if len(systems) > 1:
        out["WARN"] = "OVF contains %d VMs; only the first is imported" % len(systems)
    vs = systems[0] if systems else root
    for c in vs:
        if ln(c.tag) == "Name" and c.text: out["NAME"] = c.text.strip()
    out.setdefault("NAME", a(vs, "id") or "")
    hints, order = [], []
    for el in vs.iter():
        t = ln(el.tag)
        if t == "OperatingSystemSection":
            hints.append(a(el, "osType") or "")
            for c in el:
                if ln(c.tag) == "Description" and c.text: hints.append(c.text)
        elif t in ("Item", "StorageItem"):
            f = {ln(c.tag): (c.text or "").strip() for c in el}
            rt = f.get("ResourceType")
            if rt == "4" and "MEMORY" not in out:
                q = float(f.get("VirtualQuantity") or 0)
                units = f.get("AllocationUnits", "").lower()
                m = re.search(r"2\s*\^\s*(\d+)", units)
                exp = int(m.group(1)) if m else (30 if "giga" in units else 20)
                out["MEMORY"] = str(int(q * 2**exp / 2**20))
            elif rt == "3" and "CPUS" not in out:
                out["CPUS"] = str(int(float(f.get("VirtualQuantity") or 1)))
            elif rt == "17":
                m = re.search(r"/(disk|file)/(.+)$", f.get("HostResource", ""))
                if m:
                    ref = disk_file.get(m.group(2)) if m.group(1) == "disk" else m.group(2)
                    if ref in files and ref not in order: order.append(ref)
        elif t == "Config" and a(el, "key") == "firmware":
            out["FIRMWARE"] = (a(el, "value") or "").lower()
    if not order:
        order = [r for r in disk_file.values() if r in files]
    base = os.path.dirname(os.path.abspath(path))
    for ref in order:
        href, comp = files[ref]
        disks.append((os.path.join(base, href), comp))
    out["OSHINT"] = " / ".join(h for h in hints if h)

elif mode == "vmx":
    kv = {}
    with open(path, errors="replace") as fh:
        for line in fh:
            m = re.match(r'\s*([^#=]+?)\s*=\s*"(.*)"\s*$', line)
            if m: kv[m.group(1).strip().lower()] = m.group(2)
    out["SOURCE"] = "VMware"
    out["NAME"] = kv.get("displayname", "")
    if kv.get("memsize"):  out["MEMORY"] = kv["memsize"]
    if kv.get("numvcpus"): out["CPUS"] = kv["numvcpus"]
    out["FIRMWARE"] = kv.get("firmware", "bios").lower()
    out["OSHINT"] = kv.get("guestos", "")
    base = os.path.dirname(os.path.abspath(path))
    buses = ("scsi", "sata", "nvme", "ide")
    found = []
    for k, v in kv.items():
        m = re.match(r"(scsi|sata|nvme|ide)(\d+):(\d+)\.filename$", k)
        if not m or not v.lower().endswith(".vmdk"): continue
        pre = "%s%s:%s" % m.groups()
        if kv.get(pre + ".present", "true").lower() == "false": continue
        if "cdrom" in kv.get(pre + ".devicetype", "").lower(): continue
        p = v if os.path.isabs(v) else os.path.join(base, v)
        if not os.path.exists(p):                 # e.g. /vmfs/volumes/... paths
            p = os.path.join(base, os.path.basename(v))
        found.append(((buses.index(m.group(1)), int(m.group(2)), int(m.group(3))), p))
    disks = [(p, "") for _, p in sorted(found)]

out["OSTYPE"] = map_os(out.get("OSHINT", ""))
for k, v in out.items():
    print("%s\t%s" % (k, " ".join(str(v).split())))
for p, c in disks:
    print("DISK\t%s\t%s" % (p, c))
PY

# ----------------------------- guest inspector / fixer (python3-guestfs) -----
#  inspect <disk> <format> [mac]    read-only; prints KEY<TAB>VALUE lines
#                                   (with mac: rules already on that MAC count as fixed)
#  fix     <disk> <format> <mac>    edits network config so the NIC comes up
IFS= read -r -d '' PY_GUEST <<'PY' || true
import sys, re, fnmatch, posixpath
import guestfs

mode, path, fmt = sys.argv[1], sys.argv[2], sys.argv[3]
mac = sys.argv[4].lower() if len(sys.argv) > 4 else ""
PROXMOX_PREDICTABLE = "ens18"          # net0 sits in PCI slot 0x12 on Proxmox
BACKUP_DIR = "/var/backups/ferryman"   # outside every directory that gets sourced

g = guestfs.GuestFS(python_return_dict=True)
opts = {"readonly": mode == "inspect"}
if fmt: opts["format"] = fmt
g.add_drive_opts(path, **opts)
g.launch()

def emit(k, v): print("%s\t%s" % (k, " ".join(str(v).split())), flush=True)

roots = g.inspect_os()
if not roots:
    emit("TYPE", "unknown"); sys.exit(0)
root = roots[0]
gtype = g.inspect_get_type(root)
mps = g.inspect_get_mountpoints(root)
for mp in sorted(mps, key=len):
    try:
        (g.mount_ro if mode == "inspect" else g.mount)(mps[mp], mp)
    except RuntimeError:
        pass

def isfile(p):
    try: return g.is_file(p, followsymlinks=True)
    except RuntimeError: return False
def rd(p):
    try: return g.read_file(p).decode("utf-8", "replace") if isfile(p) else ""
    except RuntimeError: return ""
def glob(p):
    try: return sorted(x for x in g.glob_expand(p) if isfile(x))
    except RuntimeError: return []
def exists(p):
    try: return g.exists(p)
    except RuntimeError: return False

predictable = lambda n: bool(re.match(r"(en|wl|ww)[a-z]", n))

def detect():
    d = dict(type=gtype, kernel="", vscsi=0, vnet=0, ahci=1, initrd="", nics=[], cfg=[],
             files=[], wild=[], nm=False, persist="", ifcfg_hw=[], macfiles=[], warns=[])
    try: d["product"] = g.inspect_get_product_name(root)
    except RuntimeError: d["product"] = gtype
    def add(n):
        n = n.strip("'\"")
        if not n or n in ("lo", "lo0"): return
        if any(c in n for c in "*?["): d["wild"].append(n)
        elif n not in d["nics"]: d["nics"].append(n)

    if gtype == "linux":
        ks = []
        try:
            if g.is_dir("/lib/modules", followsymlinks=True):
                ks = sorted(g.ls("/lib/modules"),
                            key=lambda k: [int(x) for x in re.findall(r"\d+", k)] or [0])
        except RuntimeError:
            pass
        if ks:
            k = d["kernel"] = ks[-1]
            mods = rd("/lib/modules/%s/modules.dep" % k) + "\n" + rd("/lib/modules/%s/modules.builtin" % k)
            has = lambda m: 1 if re.search(r"(^|/)%s\.k?o" % m, mods, re.M) else 0
            d["vscsi"], d["vnet"], d["ahci"] = has("virtio_scsi"), has("virtio_net"), has("ahci")
        m = re.search(r"^\s*MODULES\s*=\s*(\w+)", rd("/etc/initramfs-tools/initramfs.conf"), re.M)
        if m:
            d["initrd"] = m.group(1).lower()
        elif any(exists(p) for p in ("/usr/bin/dracut", "/sbin/dracut", "/usr/sbin/dracut")):
            conf = rd("/etc/dracut.conf") + "".join(rd(f) for f in glob("/etc/dracut.conf.d/*.conf"))
            d["initrd"] = "generic" if re.search(r'hostonly\s*=\s*"?no', conf) else "dracut"
        if d["initrd"] in ("dep", "dracut"):
            d["warns"].append("initramfs is host-only (%s) so it may only hold the source VM's disk "
                              "driver; if boot drops to an initramfs/dracut shell, re-run with "
                              "--bus ide or pick the rescue kernel in GRUB" % d["initrd"])

        for f in ["/etc/network/interfaces"] + glob("/etc/network/interfaces.d/*"):
            names = re.findall(r"^\s*iface\s+([^\s:]+)\s+inet6?\s", rd(f), re.M)
            if names:
                d["files"].append(f); d["cfg"].append("ifupdown"); [add(n) for n in names]
        for f in glob("/etc/netplan/*.yaml") + glob("/etc/netplan/*.yml"):
            lines, hit = rd(f).splitlines(), False
            for i, l in enumerate(lines):
                mm = re.match(r"^(\s*)ethernets\s*:", l)
                if not mm: continue
                base, child, entries = len(mm.group(1)), None, []
                for l2 in lines[i + 1:]:
                    if not l2.strip() or l2.lstrip().startswith("#"): continue
                    ind = len(l2) - len(l2.lstrip())
                    if ind <= base: break
                    child = ind if child is None else child
                    n = re.match(r"\s*['\"]?([^'\":\s]+)['\"]?\s*:", l2)
                    if ind == child and n: entries.append([n.group(1), []])
                    elif entries: entries[-1][1].append(l2)
                for key, body in entries:            # an entry with match: is an id, not a NIC name
                    names = [re.match(r"\s*name\s*:\s*(\S+)", b).group(1) for b in body
                             if re.match(r"\s*name\s*:", b)]
                    if any(re.match(r"\s*match\s*:", b) for b in body):
                        [add(n) for n in names]
                    else:
                        add(key)
                    hit = True
            if re.search(r"macaddress\s*:", rd(f)) and (not mac or mac not in rd(f).lower()):
                d["macfiles"].append(f)
            if hit: d["files"].append(f); d["cfg"].append("netplan")
        for f in glob("/etc/systemd/network/*.network"):
            for v in re.findall(r"^\s*Name\s*=\s*(.+)$", rd(f), re.M):
                [add(n) for n in v.split()]
            d["files"].append(f); d["cfg"].append("networkd")
        for f in glob("/etc/systemd/network/*.link"):
            if re.search(r"^\s*MACAddress\s*=", rd(f), re.M) and (not mac or mac not in rd(f).lower()):
                d["macfiles"].append(f)
        for f in glob("/etc/sysconfig/network-scripts/ifcfg-*"):
            t = rd(f)
            m = re.search(r"^\s*DEVICE\s*=\s*\"?([^\"\s]+)", t, re.M)
            n = m.group(1) if m else posixpath.basename(f)[6:]
            if n == "lo": continue
            add(n); d["files"].append(f); d["cfg"].append("ifcfg")
            hw = re.search(r"^\s*HWADDR\s*=\s*\"?([0-9A-Fa-f:]{17})", t, re.M)
            if hw and hw.group(1).lower() != mac: d["ifcfg_hw"].append(f)
        d["nm"] = exists("/usr/sbin/NetworkManager")
        p = "/etc/udev/rules.d/70-persistent-net.rules"
        rules = re.findall(r'^[^#\n]*SUBSYSTEM=="net".*ATTR\{address\}=="([^"]*)"', rd(p), re.M)
        if rules and not (mac and [r.lower() for r in rules] == [mac]):
            d["persist"] = p

    elif gtype in ("freebsd", "netbsd", "openbsd"):
        rc = rd("/etc/rc.conf") + rd("/etc/rc.conf.local")
        for n in re.findall(r"^\s*ifconfig_([a-z]+[0-9]+)(?:_[a-z0-9]+)?\s*=", rc, re.M):
            add(n)
        for f in glob("/etc/hostname.*"):               # OpenBSD
            add(posixpath.basename(f).split(".", 1)[1])
        d["cfg"].append("rc.conf")
        prim = d["nics"][0] if d["nics"] else ""
        if prim and not re.match(r"(em|vtnet|vio|re|vmx)[0-9]", prim):
            d["warns"].append("guest network is configured for %s, a card Proxmox can't emulate; it "
                              "will appear as em0 instead. BSD disks can't be edited from here: boot "
                              "single-user and add ifconfig_em0=\"DHCP\" to /etc/rc.conf" % prim)

    # what will the primary NIC be called on Proxmox, and does the config match?
    prim = d["nics"][0] if d["nics"] else ""
    d["primary"] = prim
    d["target"] = PROXMOX_PREDICTABLE if prim and predictable(prim) else (prim or "eth0")
    reasons = []
    if gtype == "linux":
        covered = any(fnmatch.fnmatch(PROXMOX_PREDICTABLE, w) for w in d["wild"])
        if prim and predictable(prim) and prim != PROXMOX_PREDICTABLE and \
           PROXMOX_PREDICTABLE not in d["nics"] and not covered:
            reasons.append("configured for %s, but on Proxmox it will be %s" % (prim, PROXMOX_PREDICTABLE))
        if d["persist"]:
            reasons.append("udev rules pin the interface name to the old MAC")
        if d["ifcfg_hw"]:
            reasons.append("ifcfg HWADDR is pinned to the old MAC")
        if d["macfiles"]:
            reasons.append("netplan/systemd config matches on the old MAC")
        if not d["nics"] and not d["wild"] and not d["nm"]:
            d["warns"].append("no network configuration found in the guest - it may never request an IP")
    d["needfix"], d["reason"] = (1 if reasons else 0), "; ".join(reasons)
    return d

d = detect()

if mode == "inspect":
    emit("TYPE", d["type"]); emit("PRODUCT", d["product"]); emit("KERNEL", d["kernel"])
    emit("VSCSI", d["vscsi"]); emit("VNET", d["vnet"]); emit("AHCI", d["ahci"])
    emit("INITRD", d["initrd"]); emit("NICS", ",".join(d["nics"] + d["wild"]))
    emit("NETCFG", ",".join(sorted(set(d["cfg"] + (["NetworkManager"] if d["nm"] else [])))))
    emit("PERSIST", 1 if d["persist"] else 0); emit("TARGET", d["target"])
    emit("NEEDFIX", d["needfix"]); emit("REASON", d["reason"])
    for w in d["warns"]: emit("WARN", w)
    g.close(); sys.exit(0)

# ------------------------------- fix mode -----------------------------------
if gtype != "linux":
    print("SKIP\tonly Linux guests can be edited", flush=True); g.close(); sys.exit(0)
if not re.match(r"^([0-9a-f]{2}:){5}[0-9a-f]{2}$", mac):
    sys.exit("fix mode needs the VM's MAC address")

def backup(p, old):
    b = BACKUP_DIR + p
    if exists(b): return
    g.mkdir_p(posixpath.dirname(b)); g.write(b, old.encode())
def change(p, new, msg):
    old = rd(p)
    if new == old: return
    backup(p, old); g.write(p, new.encode())
    print("CHANGE\t%s: %s" % (p, msg), flush=True)

prim, target = d["primary"], d["target"]
rename = bool(prim) and predictable(prim) and prim != target and target not in d["nics"] and \
         not any(fnmatch.fnmatch(target, w) for w in d["wild"])
name_re = re.compile(r"(?<![\w-])%s(?![\w-])" % re.escape(prim)) if prim else None

# 1. rename the interface in every config file that mentions it
if rename:
    for f in d["files"]:
        t = rd(f)
        n = name_re.sub(target, t)
        if f.startswith("/etc/sysconfig/network-scripts/"):
            n = re.sub(r"^(\s*NAME\s*=\s*\"?)%s" % re.escape(target), r"\g<1>%s" % prim, n, flags=re.M)
        change(f, n, "interface %s -> %s" % (prim, target))
        base = posixpath.basename(f)
        if base == "ifcfg-%s" % prim:
            newp = posixpath.join(posixpath.dirname(f), "ifcfg-%s" % target)
            if not exists(newp):
                g.mv(f, newp); print("CHANGE\t%s -> %s" % (f, newp), flush=True)

# 2. udev persistent-net rules: keep the name, point it at the new MAC
if d["persist"]:
    want = target if rename else (prim or "")
    out, done = [], False
    for l in rd(d["persist"]).splitlines(True):
        if 'SUBSYSTEM=="net"' in l and not l.lstrip().startswith("#"):
            nm = re.search(r'NAME="([^"]+)"', l)
            if not done and (not want or (nm and nm.group(1) == want) or not nm):
                l = re.sub(r'ATTR\{address\}=="[^"]*"', 'ATTR{address}=="%s"' % mac, l); done = True
            else:
                l = "# ferryman: " + l
        out.append(l)
    if not done:   # no rule names the configured NIC: re-enable the first one
        for i, l in enumerate(out):
            if l.startswith("# ferryman: ") and "ATTR{address}" in l:
                out[i] = re.sub(r'ATTR\{address\}=="[^"]*"', 'ATTR{address}=="%s"' % mac,
                                l[len("# ferryman: "):])
                break
    change(d["persist"], "".join(out), "udev rule re-pointed at %s" % mac)

# 3. ifcfg HWADDR for the primary NIC
for f in d["ifcfg_hw"]:
    f2 = f if exists(f) else posixpath.join(posixpath.dirname(f), "ifcfg-%s" % target)
    t = rd(f2)
    dev = re.search(r"^\s*DEVICE\s*=\s*\"?([^\"\s]+)", t, re.M)
    if dev and dev.group(1) not in (prim, target): continue
    change(f2, re.sub(r"^(\s*HWADDR\s*=\s*\"?)[0-9A-Fa-f:]{17}", r"\g<1>%s" % mac.upper(), t, flags=re.M),
           "HWADDR -> %s" % mac)

# 4. netplan macaddress / systemd .link MACAddress (only when unambiguous)
for f in d["macfiles"]:
    t = rd(f)
    pat = r"(macaddress\s*:\s*['\"]?)[0-9A-Fa-f:]{17}" if f.endswith((".yaml", ".yml")) \
          else r"(^\s*MACAddress\s*=\s*)[0-9A-Fa-f:]{17}"
    if len(re.findall(pat, t, re.M)) == 1:
        change(f, re.sub(pat, r"\g<1>%s" % mac, t, flags=re.M), "MAC match -> %s" % mac)
    else:
        print("WARN\t%s matches several MACs - left alone" % f, flush=True)

g.umount_all(); g.shutdown(); g.close()
print("DONE\tbackups of changed files are inside the guest under %s" % BACKUP_DIR, flush=True)
PY

# parse_meta <ovf|vmx> <file> <collect_disks 0|1>
parse_meta() {
  local mode=$1 file=$2 collect=$3 meta k v c
  meta=$(python3 -c "$PY_PARSER" "$mode" "$file") || die "Could not parse $file"
  while IFS=$'\t' read -r k v c; do
    case $k in
      NAME)     M_NAME=$v ;;
      MEMORY)   M_MEMORY=$v ;;
      CPUS)     M_CPUS=$v ;;
      FIRMWARE) M_FIRMWARE=$v ;;
      OSHINT)   M_OSHINT=$v ;;
      OSTYPE)   M_OSTYPE=$v ;;
      SOURCE)   M_SOURCE=$v ;;
      WARN)     warn "$v" ;;
      DISK)     if (( collect )); then DISKS+=("$v"); DISK_COMP+=("$c"); fi ;;
    esac
  done <<< "$meta"
}

# ----------------------------- helpers ---------------------------------------
cleanup() {
  local rc=$?
  if [[ -n $WORK_TMP && -d $WORK_TMP ]]; then
    rm -rf -- "$WORK_TMP"
  fi
  if (( rc != 0 && VM_CREATED && !SUCCESS && !DRY_RUN )); then
    if (( KEEP_ON_FAIL )); then
      warn "Import failed. Partial VM $VMID left in place (--keep-on-fail)."
    else
      warn "Import failed - removing partially created VM $VMID ..."
      qm destroy "$VMID" --purge 1 --destroy-unreferenced-disks 1 >/dev/null 2>&1 || \
        warn "Could not remove VM $VMID automatically; run: qm destroy $VMID"
    fi
  fi
}
trap cleanup EXIT
trap 'die "Interrupted"' INT TERM
trap 'echo "${C_R}[x]${C_0} Command failed (line $LINENO): $BASH_COMMAND" >&2' ERR

prepare_workdir() {
  [[ -n $WORK_TMP ]] && return
  mkdir -p "$WORKDIR"
  WORK_TMP=$(mktemp -d "$WORKDIR/pve-import.XXXXXX")
}

sanitize_name() {
  local n
  n=$(printf '%s' "$1" | tr -c 'A-Za-z0-9.-' '-' | sed -E 's/-+/-/g; s/^[-.]+//; s/[-.]+$//')
  n=${n:0:63}
  printf '%s' "${n:-imported-vm}"
}

# Turn a -flat.vmdk / -s001.vmdk extent into its descriptor if present
resolve_vmdk() {
  local f=$1 dir base
  dir=$(dirname "$f"); base=$(basename "$f")
  if [[ $base =~ ^(.+)-flat\.vmdk$ && -f "$dir/${BASH_REMATCH[1]}.vmdk" ]]; then
    warn "$base is a data extent; using descriptor ${BASH_REMATCH[1]}.vmdk instead" >&2
    f="$dir/${BASH_REMATCH[1]}.vmdk"
  elif [[ $base =~ ^(.+)-s[0-9]{3}\.vmdk$ && -f "$dir/${BASH_REMATCH[1]}.vmdk" ]]; then
    warn "$base is a split extent; using descriptor ${BASH_REMATCH[1]}.vmdk instead" >&2
    f="$dir/${BASH_REMATCH[1]}.vmdk"
  fi
  readlink -f "$f"
}

verify_manifest() {
  local mf=$1 dir line algo file want got re='^(SHA1|SHA256|SHA512)\((.+)\)= *([0-9a-fA-F]+)'
  dir=$(dirname "$mf")
  info "Verifying checksums from $(basename "$mf") (can take a while on big disks) ..."
  while IFS= read -r line || [[ -n $line ]]; do
    line=${line%$'\r'}
    [[ $line =~ $re ]] || continue
    algo=${BASH_REMATCH[1],,}; file=${BASH_REMATCH[2]}; want=${BASH_REMATCH[3],,}
    [[ -f "$dir/$file" ]] || die "Manifest lists $file but it is not in the OVA"
    got=$("${algo}sum" "$dir/$file" | awk '{print $1}')
    [[ $got == "$want" ]] || die "Checksum mismatch for $file - the OVA may be corrupt (use --no-verify to skip)"
    ok "  $file OK"
  done < "$mf"
}

bus_opts() {  # extra disk options per bus
  case $1 in
    sata)        echo ",discard=on" ;;
    scsi|virtio) echo ",iothread=1,discard=on" ;;
    *)           echo "" ;;
  esac
}

disk_format() {  # disk_format <path>  -> qemu format name (vmdk, raw, qcow2...)
  { qemu-img info -U "$1" 2>/dev/null || true; } | awk -F': ' '/^file format/{print $2; exit}'
}

vol_path_fmt() {  # vol_path_fmt <volid>  -> sets VP / VF, returns 1 if not a local path
  VP=$( { pvesm path "$1" 2>/dev/null || true; } )
  [[ $VP == /* ]] || { VP=""; return 1; }
  VF=$(disk_format "$VP"); VF=${VF:-raw}
  return 0
}

vm_mac()    { { qm config "$1" 2>/dev/null || true; } | sed -n 's/^net0: [a-z0-9]*=\([0-9A-Fa-f:]\{17\}\).*/\1/p' | tr 'A-F' 'a-f'; }
vm_bridge() { { qm config "$1" 2>/dev/null || true; } | sed -n 's/^net0: .*bridge=\([^,]*\).*/\1/p'; }

# ----------------------------- guest inspection ------------------------------
have_guestfs() { python3 -c 'import guestfs' >/dev/null 2>&1; }

guest_run() {  # guest_run <mode> <disk> <format> [mac]
  LIBGUESTFS_BACKEND=direct timeout 900 python3 -c "$PY_GUEST" "$@" || return $?
}

guest_inspect() {  # guest_inspect <disk> <format> [mac]
  local path=$1 fmt=$2 mac=${3:-} out k v
  info "Looking inside the guest disk (first run builds the libguestfs appliance, ~1 min) ..."
  out=$(guest_run inspect "$path" "$fmt" ${mac:+"$mac"} 2>/dev/null) || {
    warn "Couldn't inspect the guest disk - falling back to defaults"; return 0; }
  while IFS=$'\t' read -r k v; do
    case $k in
      TYPE)    G_TYPE=$v ;;     PRODUCT) G_PRODUCT=$v ;;  KERNEL)  G_KERNEL=$v ;;
      VSCSI)   G_VSCSI=$v ;;    VNET)    G_VNET=$v ;;     AHCI)    G_AHCI=$v ;;
      INITRD)  G_INITRD=$v ;;   NICS)    G_NICS=$v ;;     NETCFG)  G_NETCFG=$v ;;
      PERSIST) : ;;             TARGET)  G_TARGET=$v ;;   NEEDFIX) G_NEEDFIX=$v ;;
      REASON)  G_REASON=$v ;;   WARN)    G_WARNS+=("$v") ;;
    esac
  done <<< "$out"
  if [[ -n $G_TYPE && $G_TYPE != unknown ]]; then
    G_INSPECTED=1
  else
    warn "No operating system recognised on the disk - falling back to defaults"
  fi
  return 0
}

guest_fix() {  # guest_fix <disk> <format> <mac>
  local out line rc=0
  out=$(guest_run fix "$1" "$2" "$3" 2>&1) || rc=$?
  while IFS= read -r line; do
    case $line in
      CHANGE$'\t'*) ok "  ${line#*$'\t'}" ;;
      WARN$'\t'*)   warn "  ${line#*$'\t'}" ;;
      SKIP$'\t'*|DONE$'\t'*) info "  ${line#*$'\t'}" ;;
    esac
  done <<< "$out"
  if (( rc )); then
    warn "Guest fix failed: $(tail -n1 <<< "$out")"
    return 1
  fi
  return 0
}

# Refine OSTYPE / BUS / NIC from what's actually inside the disk.
# Only touches values the user didn't pass on the command line.
auto_hw_from_guest() {
  (( G_INSPECTED )) || return 0
  case $G_TYPE in
    linux)
      [[ -n $OSTYPE_USER ]] || OSTYPE=l26
      if [[ -z $BUS_USER ]]; then
        if [[ $G_VSCSI == 1 && $G_INITRD != dep && $G_INITRD != dracut ]]; then BUS=scsi
        elif [[ $G_AHCI == 1 ]]; then BUS=sata
        else BUS=ide
        fi
      fi
      if [[ -z $NIC_USER ]]; then
        if [[ $G_VNET == 1 ]]; then NIC_MODEL=virtio; else NIC_MODEL=e1000; fi
      fi
      ;;
    freebsd|netbsd|openbsd)
      [[ -n $OSTYPE_USER ]] || OSTYPE=other
      [[ -n $BUS_USER ]] || BUS=sata
      if [[ -z $NIC_USER ]]; then
        case ${G_NICS%%,*} in
          vtnet*|vio*) NIC_MODEL=virtio ;;
          re*)         NIC_MODEL=rtl8139 ;;
          vmx*)        NIC_MODEL=vmxnet3 ;;
          *)           NIC_MODEL=e1000 ;;
        esac
      fi
      ;;
  esac
  return 0
}

print_guest_summary() {
  (( G_INSPECTED )) || return 0
  local w
  printf '  %-12s %s\n' "Inside:" "${G_PRODUCT:-$G_TYPE}${G_KERNEL:+ (kernel $G_KERNEL)}"
  if [[ $G_TYPE == linux ]]; then
    printf '  %-12s virtio-scsi %s, virtio-net %s, AHCI %s%s\n' "Drivers:" \
      "$( [[ $G_VSCSI == 1 ]] && echo yes || echo NO)" "$( [[ $G_VNET == 1 ]] && echo yes || echo NO)" \
      "$( [[ $G_AHCI == 1 ]] && echo yes || echo NO)" "${G_INITRD:+, initramfs: $G_INITRD}"
  fi
  printf '  %-12s %s\n' "Guest net:" "${G_NICS:-no interface configured}${G_NETCFG:+ via $G_NETCFG}$(
    [[ $G_NEEDFIX == 1 && -n $G_TARGET && $G_TARGET != "${G_NICS%%,*}" ]] && echo " -> will be $G_TARGET")"
  if [[ $G_NEEDFIX == 1 ]]; then
    if (( FIX )); then
      printf '  %-12s %s\n' "Guest fix:" "${C_Y}yes${C_0} - $G_REASON"
    else
      printf '  %-12s %s\n' "Guest fix:" "${C_R}needed but skipped (--no-fix)${C_0} - $G_REASON"
    fi
  elif [[ $G_TYPE == linux ]]; then
    printf '  %-12s %s\n' "Guest fix:" "not needed"
  fi
  for w in "${G_WARNS[@]}"; do printf '  %-12s %s\n' "${C_Y}Warning:${C_0}" "$w"; done
  return 0
}

# Apply the network fix to the boot volume (VM must be stopped).
apply_guest_fix() {  # apply_guest_fix <vmid> <volid>
  local id=$1 vol=$2 mac
  [[ $G_NEEDFIX == 1 ]] || return 0
  if (( ! FIX )); then warn "Guest network needs fixing ($G_REASON) but --no-fix was given"; return 0; fi
  if (( DRY_RUN )); then
    printf '    %s(dry-run)%s fix guest network config: %s\n' "$C_Y" "$C_0" "$G_REASON"; return 0
  fi
  mac=$(vm_mac "$id")
  [[ -n $mac ]] || { warn "VM $id has no NIC - skipping guest network fix"; return 0; }
  vol_path_fmt "$vol" || { warn "$vol isn't a local block device/file (Ceph/iSCSI?) - skipping guest fix"; return 0; }
  info "Fixing the guest's network config ($G_REASON) ..."
  guest_fix "$VP" "$VF" "$mac" || warn "The VM may still not get an IP; use the console or GRUB fix"
  return 0
}

# ----------------------------- IP discovery ----------------------------------
wait_for_ip() {  # wait_for_ip <vmid> <seconds>
  local id=$1 wait=$2 mac br ip waited=0
  mac=$(vm_mac "$id"); br=$(vm_bridge "$id")
  [[ -n $mac ]] || { warn "VM $id has no net0 NIC"; return 1; }
  if ! command -v arp-scan >/dev/null; then
    warn "arp-scan isn't installed, so the IP can't be looked up (apt install arp-scan)"
    echo "    MAC: $mac   bridge: $br"
    return 1
  fi
  if qm config "$id" | grep -q '^net0:.*tag='; then
    warn "The NIC is on a VLAN tag - the host can only see it if it has an address on that VLAN"
  fi
  info "Waiting up to ${wait}s for VM $id ($mac) to get an IP on $br ..."
  while :; do
    ip=$( { ip -4 neigh show dev "$br" 2>/dev/null || true; } | awk -v m="$mac" 'tolower($0) ~ m {print $1; exit}')
    if [[ -z $ip ]]; then
      ip=$( { timeout 25 arp-scan -q -x -I "$br" -l 2>/dev/null || true; } | awk -v m="$mac" 'tolower($2)==m {print $1; exit}')
    fi
    if [[ -n $ip ]]; then
      FOUND_IP=$ip
      ok "VM $id is up at ${C_W}${ip}${C_0}  (MAC $mac)"
      return 0
    fi
    (( waited >= wait )) && break
    sleep 10; waited=$((waited + 10))
  done
  warn "No IP seen for $mac after ${wait}s."
  echo "    - Check the console: has it reached a login prompt yet?"
  echo "    - Watch for DHCP requests:  tcpdump -eni $br ether host $mac"
  echo "    - Run the guest checks:     $(basename "$0") --repair $id   (shut the VM down first)"
  return 1
}

# ----------------------------- repair an existing VM -------------------------
repair_vm() {  # repair_vm <vmid>
  local id=$1 cfg line v bootkey curbus curnic net0 newnet i ans
  local -a keys=() vols=()
  [[ $id =~ ^[0-9]+$ ]] || die "--repair needs a numeric VMID"
  qm status "$id" >/dev/null 2>&1 || die "VM $id not found on this node"
  qm status "$id" | grep -q 'status: stopped' || die "VM $id is running - shut it down first (qm shutdown $id)"
  (( GUESTFS_OK )) || die "--repair needs python3-guestfs: apt install python3-guestfs libguestfs-tools"

  cfg=$(qm config "$id")
  bootkey=$(sed -n 's/^boot: .*order=\([a-z]*[0-9]*\).*/\1/p' <<< "$cfg")
  while IFS= read -r line; do
    v=${line#*: }
    if [[ ${line%%:*} == "$bootkey" ]]; then
      keys=("${line%%:*}" "${keys[@]}"); vols=("${v%%,*}" "${vols[@]}")
    else
      keys+=("${line%%:*}"); vols+=("${v%%,*}")
    fi
  done < <(grep -E '^(scsi|sata|ide|virtio)[0-9]+:' <<< "$cfg" | grep -v 'media=cdrom' || true)
  (( ${#keys[@]} )) || die "VM $id has no disks"

  vol_path_fmt "${vols[0]}" || die "Can't reach ${vols[0]} as a local path (Ceph/iSCSI storage isn't supported for guest checks)"
  guest_inspect "$VP" "$VF" "$(vm_mac "$id")"
  (( G_INSPECTED )) || die "Couldn't identify the OS on ${vols[0]}"

  curbus=${keys[0]%%[0-9]*}
  net0=$(sed -n 's/^net0: //p' <<< "$cfg")
  curnic=${net0%%=*}
  BUS=$BUS_USER NIC_MODEL=$NIC_USER
  OSTYPE=${OSTYPE_USER:-$(sed -n 's/^ostype: //p' <<< "$cfg")}
  auto_hw_from_guest
  BUS=${BUS:-$curbus} NIC_MODEL=${NIC_MODEL:-$curnic}

  echo
  echo "${C_W}================ Repair plan: VM $id ================${C_0}"
  printf '  %-12s %s\n' "Name:" "$(sed -n 's/^name: //p' <<< "$cfg")"
  print_guest_summary
  printf '  %-12s %s\n' "Disk bus:" "$curbus$( [[ $BUS != "$curbus" ]] && echo " -> ${C_Y}$BUS${C_0}" || echo " (ok)")"
  if [[ -n $net0 ]]; then
    printf '  %-12s %s\n' "NIC:" "$curnic$( [[ $NIC_MODEL != "$curnic" ]] && echo " -> ${C_Y}$NIC_MODEL${C_0} (MAC kept)" || echo " (ok)")"
  fi
  echo "${C_W}=====================================================${C_0}"
  echo

  if [[ $BUS == "$curbus" && ( -z $net0 || $NIC_MODEL == "$curnic" ) && $G_NEEDFIX != 1 ]]; then
    ok "Nothing to fix - the hardware and guest network config already match."
  else
    if (( ! ASSUME_YES && ! DRY_RUN )); then
      read -r -p "Apply these changes? [y/N] " ans
      [[ $ans =~ ^y(es)?$ ]] || die "Aborted by user"
    fi
    apply_guest_fix "$id" "${vols[0]}"
    if [[ -n $net0 && $NIC_MODEL != "$curnic" ]]; then
      newnet="${NIC_MODEL}=${net0#*=}"            # same MAC and options, new model
      run qm set "$id" --net0 "$newnet"
    fi
    if [[ $BUS != "$curbus" ]]; then
      for i in "${!keys[@]}"; do run qm set "$id" --delete "${keys[$i]}"; done
      [[ $BUS == scsi ]] && run qm set "$id" --scsihw virtio-scsi-single
      for i in "${!vols[@]}"; do run qm set "$id" "--${BUS}${i}" "${vols[$i]}$(bus_opts "$BUS")"; done
      run qm set "$id" --boot "order=${BUS}0"
    fi
    [[ -n $OSTYPE ]] && run qm set "$id" --ostype "$OSTYPE"
    ok "VM $id repaired."
  fi

  if (( START )); then
    info "Starting VM $id ..."
    run qm start "$id"
    if (( WAIT_IP && ! DRY_RUN )); then wait_for_ip "$id" "$IP_WAIT" || true; fi
  else
    echo "  Start it and print the IP with:  qm start $id && $(basename "$0") --find-ip $id"
  fi
}

# ----------------------------- argument parsing ------------------------------
while (( $# )); do
  case $1 in
    -i|--vmid)     VMID=${2:?"$1 needs a value"}; shift 2 ;;
    -s|--storage)  STORAGE=${2:?"$1 needs a value"}; shift 2 ;;
    -n|--name)     NAME=${2:?"$1 needs a value"}; shift 2 ;;
    -m|--memory)   MEMORY=${2:?"$1 needs a value"}; shift 2 ;;
    -c|--cores)    CORES=${2:?"$1 needs a value"}; shift 2 ;;
    -b|--bridge)   BRIDGE=${2:?"$1 needs a value"}; shift 2 ;;
    --vlan)        VLAN=${2:?"$1 needs a value"}; shift 2 ;;
    --bus)         BUS=${2,,}; shift 2 ;;
    --nic)         NIC_MODEL=${2,,}; shift 2 ;;
    --bios)        BIOS=${2,,}; shift 2 ;;
    --ostype)      OSTYPE=${2:?"$1 needs a value"}; shift 2 ;;
    --cpu)         CPU_TYPE=${2:?"$1 needs a value"}; shift 2 ;;
    --format)      FORMAT=${2,,}; shift 2 ;;
    --vmx)         VMX_FILE=${2:?"$1 needs a value"}; shift 2 ;;
    --workdir)     WORKDIR=${2:?"$1 needs a value"}; shift 2 ;;
    --start)       START=1; shift ;;
    --no-wait)     WAIT_IP=0; shift ;;
    --ip-wait)     IP_WAIT=${2:?"$1 needs a value"}; shift 2 ;;
    --no-inspect)  INSPECT=0; shift ;;
    --no-fix)      FIX=0; shift ;;
    --repair)      REPAIR_ID=${2:?"$1 needs a VMID"}; shift 2 ;;
    --find-ip)     FINDIP_ID=${2:?"$1 needs a VMID"}; shift 2 ;;
    --no-verify)   VERIFY=0; shift ;;
    --keep-on-fail) KEEP_ON_FAIL=1; shift ;;
    --dry-run)     DRY_RUN=1; shift ;;
    -y|--yes)      ASSUME_YES=1; shift ;;
    -V|--version)  echo "ferryman $VERSION"; exit 0 ;;
    -h|--help)     usage; exit 0 ;;
    --)            shift; INPUTS+=("$@"); break ;;
    -*)            die "Unknown option: $1 (see --help)" ;;
    *)             INPUTS+=("$1"); shift ;;
  esac
done

# remember what the user set explicitly, so auto-detection never overrides it
BUS_USER=$BUS NIC_USER=$NIC_MODEL OSTYPE_USER=$OSTYPE

[[ -n $REPAIR_ID || -n $FINDIP_ID ]] || (( ${#INPUTS[@]} )) || { usage; exit 1; }

[[ -z $BUS       || $BUS  =~ ^(scsi|sata|ide|virtio)$ ]]   || die "--bus must be scsi, sata, ide or virtio"
[[ -z $NIC_MODEL || $NIC_MODEL =~ ^(virtio|e1000|e1000e|vmxnet3|rtl8139)$ ]] || die "--nic must be virtio, e1000, e1000e, vmxnet3 or rtl8139"
[[ -z $BIOS      || $BIOS =~ ^(seabios|ovmf)$ ]]           || die "--bios must be seabios or ovmf"
[[ -z $FORMAT    || $FORMAT =~ ^(qcow2|raw|vmdk)$ ]]       || die "--format must be qcow2, raw or vmdk"
[[ -z $MEMORY    || $MEMORY =~ ^[0-9]+$ ]]                 || die "--memory must be a number (MB)"
[[ -z $CORES     || $CORES  =~ ^[0-9]+$ ]]                 || die "--cores must be a number"
[[ -z $VLAN      || $VLAN   =~ ^[0-9]+$ ]]                 || die "--vlan must be a number"
[[ $IP_WAIT =~ ^[0-9]+$ ]]                                 || die "--ip-wait must be a number of seconds"

# ----------------------------- pre-flight ------------------------------------
[[ $EUID -eq 0 ]] || die "Run this as root on the Proxmox node"
for cmd in qm pvesm pvesh qemu-img python3 tar numfmt; do
  command -v "$cmd" >/dev/null || die "Required command '$cmd' not found (is this a Proxmox VE node?)"
done
for f in "${INPUTS[@]}"; do [[ -f $f ]] || die "File not found: $f"; done

if (( INSPECT )); then
  if have_guestfs; then
    GUESTFS_OK=1
  else
    warn "python3-guestfs not installed - skipping guest checks/fixes (apt install python3-guestfs libguestfs-tools)"
  fi
fi

# ----------------------------- standalone modes ------------------------------
if [[ -n $FINDIP_ID ]]; then
  qm status "$FINDIP_ID" >/dev/null 2>&1 || die "VM $FINDIP_ID not found on this node"
  qm status "$FINDIP_ID" | grep -q 'status: running' || die "VM $FINDIP_ID isn't running (qm start $FINDIP_ID)"
  wait_for_ip "$FINDIP_ID" "$IP_WAIT"; exit $?
fi
if [[ -n $REPAIR_ID ]]; then
  repair_vm "$REPAIR_ID"; exit 0
fi

IMPORT_CMD=(qm disk import)
qm help disk import >/dev/null 2>&1 || IMPORT_CMD=(qm importdisk)   # older PVE

FIRST=${INPUTS[0]}
case $FIRST in
  *.ova|*.ovf) (( ${#INPUTS[@]} == 1 )) || die "Give one OVA/OVF at a time"; MODE=appliance ;;
  *.vmx)       (( ${#INPUTS[@]} == 1 )) || die "Give one VMX at a time";     MODE=vmx ;;
  *.vmdk)      MODE=vmdk
               for f in "${INPUTS[@]}"; do
                 [[ $f == *.vmdk ]] || die "Can't mix VMDKs with other file types ($f)"
               done ;;
  *)           die "Unsupported file type: $FIRST (expected .ova, .ovf, .vmx or .vmdk)" ;;
esac

# ----------------------------- gather source info ----------------------------
case $MODE in
  appliance)
    if [[ $FIRST == *.ova ]]; then
      prepare_workdir
      need=$(stat -c %s "$FIRST")
      avail=$(df -PB1 "$WORK_TMP" | awk 'NR==2{print $4}')
      (( avail > need + 1073741824 )) || \
        die "Not enough space in $WORKDIR to extract the OVA ($(hr "$need") needed, $(hr "$avail") free). Use --workdir."
      info "Extracting $(basename "$FIRST") ($(hr "$need")) to $WORK_TMP ..."
      tar -xf "$FIRST" -C "$WORK_TMP" --no-same-owner || die "Failed to extract OVA (is it a valid tar archive?)"
      OVF=$(find "$WORK_TMP" -maxdepth 2 -type f -iname '*.ovf' | head -n1)
    else
      OVF=$(readlink -f "$FIRST")
    fi
    [[ -n ${OVF:-} ]] || die "No .ovf descriptor found inside the OVA"
    if (( VERIFY )); then
      MF=$(find "$(dirname "$OVF")" -maxdepth 1 -type f -iname '*.mf' | head -n1)
      if [[ -n $MF ]]; then verify_manifest "$MF"; else info "No manifest (.mf) found - skipping checksum verification"; fi
    fi
    info "Reading $(basename "$OVF") ..."
    parse_meta ovf "$OVF" 1
    ;;
  vmx)
    info "Reading $(basename "$FIRST") ..."
    parse_meta vmx "$(readlink -f "$FIRST")" 1
    ;;
  vmdk)
    for f in "${INPUTS[@]}"; do
      r=$(resolve_vmdk "$f")
      [[ " ${DISKS[*]-} " == *" $r "* ]] || { DISKS+=("$r"); DISK_COMP+=(""); }
    done
    if [[ -z $VMX_FILE ]]; then
      mapfile -t vmxs < <(find "$(dirname "${DISKS[0]}")" -maxdepth 1 -type f -iname '*.vmx')
      if (( ${#vmxs[@]} == 1 )); then
        VMX_FILE=${vmxs[0]}
      elif (( ${#vmxs[@]} > 1 )); then
        warn "Several .vmx files next to the disk; pass --vmx to pick one. Using defaults."
      fi
    fi
    if [[ -n $VMX_FILE ]]; then
      [[ -f $VMX_FILE ]] || die "VMX file not found: $VMX_FILE"
      info "Reading VM settings from $(basename "$VMX_FILE")"
      parse_meta vmx "$VMX_FILE" 0
    else
      info "No .vmx found - using default hardware settings (override with -m/-c/--bios/--ostype)"
    fi
    ;;
esac

(( ${#DISKS[@]} )) || die "No disks found to import"

# ----------------------------- look inside the guest -------------------------
# Read-only inspection of the *source* disk, so the plan (and --dry-run) can
# show what was found. Compressed OVF disks are inspected after import instead.
if (( GUESTFS_OK )) && [[ -z ${DISK_COMP[0]} && -f ${DISKS[0]} ]]; then
  src_fmt=$(disk_format "${DISKS[0]}")
  guest_inspect "${DISKS[0]}" "${src_fmt:-vmdk}"
fi

# ----------------------------- decide settings -------------------------------
NAME=$(sanitize_name "${NAME:-${M_NAME:-$(basename "${FIRST%.*}")}}")
MEMORY=${MEMORY:-${M_MEMORY:-2048}}
CORES=${CORES:-${M_CPUS:-2}}
OSTYPE=${OSTYPE:-${M_OSTYPE:-other}}
if [[ -z $BIOS ]]; then
  [[ ${M_FIRMWARE:-} == efi ]] && BIOS=ovmf || BIOS=seabios
fi
auto_hw_from_guest
# Without guest inspection: Linux has VirtIO drivers built in; Windows/unknown
# guests get emulated hardware that works without extra drivers.
if [[ -z $BUS ]]; then
  [[ $OSTYPE == l26 ]] && BUS=scsi || BUS=sata
fi
if [[ -z $NIC_MODEL ]]; then
  [[ $OSTYPE == l26 ]] && NIC_MODEL=virtio || NIC_MODEL=e1000
fi

case $BUS in
  ide) MAXD=4 ;;
  sata) MAXD=6 ;;
  scsi) MAXD=31 ;;
  virtio) MAXD=16 ;;
esac
DOPTS=$(bus_opts "$BUS")
(( ${#DISKS[@]} <= MAXD )) || die "$BUS supports at most $MAXD disks; this VM has ${#DISKS[@]} (try --bus scsi)"

# Storage checks
STYPE=$(pvesm status --storage "$STORAGE" 2>/dev/null | awk 'NR==2{print $2}') || true
IMG_STORES=$(pvesm status --content images 2>/dev/null | awk 'NR>1{print $1}') || true
[[ -n $STYPE ]] || die "Storage '$STORAGE' not found. Storages that accept VM disks: $(echo $IMG_STORES)"
grep -qx -- "$STORAGE" <<< "$IMG_STORES" || die "Storage '$STORAGE' is not enabled for 'Disk image' content"
case $STYPE in dir|nfs|cifs|glusterfs|cephfs|btrfs) FILEBASED=1 ;; esac
if (( FILEBASED )); then
  FORMAT=${FORMAT:-qcow2}
else
  [[ -z $FORMAT || $FORMAT == raw ]] || warn "Storage type '$STYPE' only supports raw; ignoring --format $FORMAT"
  FORMAT=raw
fi

# VMID
if [[ -z $VMID ]]; then
  VMID=$(pvesh get /cluster/nextid)
else
  [[ $VMID =~ ^[0-9]+$ ]] || die "--vmid must be a number"
  pvesh get /cluster/nextid --vmid "$VMID" >/dev/null 2>&1 || die "VMID $VMID is already in use"
fi

[[ -d /sys/class/net/$BRIDGE ]] || warn "Bridge '$BRIDGE' doesn't exist on this node - the VM will have no working network until fixed"

# Check every disk is readable by qemu-img
for i in "${!DISKS[@]}"; do
  d=${DISKS[$i]}
  [[ -f $d ]] || die "Disk file missing: $d"
  if [[ -z ${DISK_COMP[$i]} ]]; then
    vs=$( { qemu-img info -U "$d" 2>/dev/null || true; } | awk -F': ' '/^virtual size/{print $2; exit}')
    [[ -n $vs ]] || die "qemu-img can't read $(basename "$d"). For descriptor VMDKs make sure the matching -flat / -sNNN / snapshot files are in the same folder."
    DISK_SIZE[$i]=$vs
  else
    DISK_SIZE[$i]="(${DISK_COMP[$i]} compressed)"
  fi
done

# ----------------------------- summary ---------------------------------------
NET="${NIC_MODEL},bridge=${BRIDGE}${VLAN:+,tag=$VLAN}"
echo
echo "${C_W}================ Import plan ================${C_0}"
printf '  %-12s %s\n' "Source:" "$FIRST ($MODE)"
[[ -n $M_SOURCE ]] && printf '  %-12s %s\n' "Built in:" "$M_SOURCE"
[[ -n $M_OSHINT ]] && printf '  %-12s %s\n' "Guest OS:" "$M_OSHINT"
print_guest_summary
printf '  %-12s %s\n' "VMID:" "$VMID" "Name:" "$NAME" "Memory:" "${MEMORY} MB" \
  "Cores:" "$CORES" "CPU type:" "$CPU_TYPE" "OS type:" "$OSTYPE" \
  "Firmware:" "$BIOS$([[ $BIOS == ovmf ]] && echo ' (UEFI, q35, secure boot off)')" \
  "Network:" "$NET" "Storage:" "$STORAGE ($STYPE, $FORMAT)" "Disk bus:" "$BUS"
for i in "${!DISKS[@]}"; do
  printf '  %-12s %s -> %s%d  [%s]\n' "Disk $((i+1)):" "$(basename "${DISKS[$i]}")" "$BUS" "$i" "${DISK_SIZE[$i]}"
done
echo "${C_W}=============================================${C_0}"
echo

if (( ! ASSUME_YES && ! DRY_RUN )); then
  read -r -p "Proceed with import? [y/N] " ans
  [[ $ans =~ ^y(es)?$ ]] || die "Aborted by user"
fi

# ----------------------------- create VM -------------------------------------
info "Creating VM $VMID ..."
CREATE=(qm create "$VMID" --name "$NAME" --memory "$MEMORY" --cores "$CORES" --sockets 1
        --cpu "$CPU_TYPE" --ostype "$OSTYPE" --bios "$BIOS" --scsihw virtio-scsi-single
        --net0 "$NET")
if [[ $BIOS == ovmf ]]; then
  EFI="${STORAGE}:1,efitype=4m,pre-enrolled-keys=0"
  (( FILEBASED )) && EFI+=",format=$FORMAT"
  CREATE+=(--machine q35 --efidisk0 "$EFI")
fi
run "${CREATE[@]}"
VM_CREATED=1

# ----------------------------- import disks ----------------------------------
for i in "${!DISKS[@]}"; do
  src=${DISKS[$i]}
  if [[ -n ${DISK_COMP[$i]} ]]; then
    [[ ${DISK_COMP[$i]} == gzip ]] || die "Unsupported disk compression '${DISK_COMP[$i]}' for $(basename "$src")"
    prepare_workdir
    info "Decompressing $(basename "$src") ..."
    if (( ! DRY_RUN )); then
      gunzip -c "$src" > "$WORK_TMP/disk$i.vmdk"
    fi
    src="$WORK_TMP/disk$i.vmdk"
  fi

  info "Importing disk $((i+1))/${#DISKS[@]}: $(basename "${DISKS[$i]}") -> $STORAGE"
  IMP=("${IMPORT_CMD[@]}" "$VMID" "$src" "$STORAGE")
  (( FILEBASED )) && IMP+=(--format "$FORMAT")
  run "${IMP[@]}"

  if (( DRY_RUN )); then
    VOL="${STORAGE}:vm-${VMID}-disk-$i"
  else
    VOL=$(qm config "$VMID" | awk '/^unused[0-9]+:/{sub(/^unused[0-9]+: */,""); print; exit}')
    [[ -n $VOL ]] || die "Imported disk not found in VM config"
    [[ ${DISK_COMP[$i]} ]] && rm -f -- "$src"
  fi
  (( i == 0 )) && BOOT_VOL=$VOL
  run qm set "$VMID" "--${BUS}${i}" "${VOL}${DOPTS}"
done

run qm set "$VMID" --boot "order=${BUS}0"

# ----------------------------- guest fixes -----------------------------------
if (( GUESTFS_OK )); then
  if (( ! G_INSPECTED && ! DRY_RUN )) && vol_path_fmt "$BOOT_VOL"; then
    guest_inspect "$VP" "$VF"          # compressed source: inspect the imported copy
    print_guest_summary
  fi
  apply_guest_fix "$VMID" "$BOOT_VOL"
fi

SUCCESS=1
ok "VM $VMID ($NAME) imported successfully."

if (( START )); then
  info "Starting VM $VMID ..."
  run qm start "$VMID"
  if (( WAIT_IP && ! DRY_RUN )); then wait_for_ip "$VMID" "$IP_WAIT" || true; fi
fi

# ----------------------------- next steps ------------------------------------
echo
echo "${C_W}Next steps:${C_0}"
echo "  - Open the console: Proxmox web UI -> VM $VMID -> Console"
if (( ! START )); then
  echo "  - Start it and get its IP:  qm start $VMID && $(basename "$0") --find-ip $VMID"
fi
echo "  - Uninstall VMware Tools inside the guest, then install qemu-guest-agent"
echo "    and enable it with: qm set $VMID --agent enabled=1"
if [[ $OSTYPE == win* ]]; then
  echo "  - Windows: install the VirtIO drivers (virtio-win ISO). Then you can switch"
  echo "    to faster hardware: --nic virtio and disks on scsi (virtio-scsi-single)."
fi
if [[ $OSTYPE == other ]] && (( ! G_INSPECTED )); then
  echo "  - Guest OS was unknown, so safe SATA + e1000 hardware was used."
  echo "    For Linux guests you can re-run with --ostype l26 for VirtIO."
fi
if (( ! G_INSPECTED )); then
  echo "  - Network adapters change, so the guest may need its IP config redone"
  echo "    (Linux interface names like ens160 usually become ens18)."
  echo "    Install python3-guestfs and run --repair $VMID to fix that automatically."
fi
if [[ $BIOS == seabios && $MODE == vmdk && -z $VMX_FILE ]]; then
  echo "  - If it doesn't boot, the source may have been UEFI: qm set $VMID --bios ovmf"
  echo "    (plus an EFI disk: qm set $VMID --efidisk0 ${STORAGE}:1,efitype=4m,pre-enrolled-keys=0)"
fi
if [[ -n $FOUND_IP ]]; then
  echo
  echo "${C_G}${C_W}  VM $VMID ($NAME)  ->  $FOUND_IP${C_0}"
fi
