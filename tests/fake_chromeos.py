#!/usr/bin/env python3
"""Fabrique un faux ChromeOS testable : sysfs, proc, et commandes stubbees
(rootdev, crossystem, cgpt, futility). Utilise par les tests de
scripts/lib-chromeos.sh et de l'installeur en --dry-run."""
import os
import stat


def _write(path, data, mode=0o644):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w") as f:
        f.write(data)
    os.chmod(path, mode)


def _resolve_chain(path):
    # Symlink final pour readlink -f : pointe vers un vrai dossier.
    os.makedirs(path, exist_ok=True)
    return path


def make_fake_sysfs(base, system_on_usb=False):
    """base/sys/block/{sdb(USB),sda(interne),mmcblk0(interne)} + base/proc/1/mountinfo."""
    sysdir = os.path.join(base, "sys")
    blk = os.path.join(sysdir, "block")
    dev_usb = os.path.join(sysdir, "devices/pci0000:00/0000:00:14.0/usb1/1-1/1-1:1.0/host0/target0:0:0/0:0:0:0/block/sdb")
    _write(os.path.join(dev_usb, "dev"), "8:16\n")
    _write(os.path.join(dev_usb, "sdb1", "dev"), "8:17\n")
    _write(os.path.join(dev_usb, "sdb2", "dev"), "8:18\n")
    os.makedirs(os.path.join(dev_usb, "sdb1"), exist_ok=True)
    os.makedirs(os.path.join(dev_usb, "sdb2"), exist_ok=True)
    _write(os.path.join(dev_usb, "sdb1", "dev"), "8:17\n")
    _write(os.path.join(dev_usb, "sdb2", "dev"), "8:18\n")
    for name, devid in (("sda", "8:0"), ("mmcblk0", "179:0")):
        d = os.path.join(sysdir, f"devices/pci0000:00/0000:00:1f.2/block/{name}")
        _write(os.path.join(d, "dev"), devid + "\n")

    def link(name, target):
        os.makedirs(os.path.join(blk), exist_ok=True)
        os.makedirs(os.path.join(sysdir, "class/block"), exist_ok=True)
        for parent in (blk, os.path.join(sysdir, "class/block")):
            p = os.path.join(parent, name)
            if os.path.lexists(p):
                os.unlink(p)
            os.symlink(target, p)

    link("sdb", dev_usb)
    link("sda", os.path.join(sysdir, "devices/pci0000:00/0000:00:1f.2/block/sda"))
    link("mmcblk0", os.path.join(sysdir, "devices/pci0000:00/0000:00:1f.2/block/mmcblk0"))

    proc1 = os.path.join(base, "proc/1")
    if system_on_usb:
        mounts = "25 1 8:16 / / rw,relatime - ext4 /dev/sdb rw\n"
    else:
        mounts = "25 1 179:0 / / rw,relatime - ext4 /dev/mmcblk0p5 rw\n"
    _write(os.path.join(proc1, "mountinfo"), mounts)
    return sysdir, os.path.join(base, "proc")


STUB_ROOTDEV = """#!/bin/bash
case "$*" in
  *" -d"*) echo /dev/mmcblk0 ;;
  *) echo /dev/mmcblk0p5 ;;
esac
"""

STUB_CROSSYSTEM = """#!/bin/bash
STATE="${CROSSYSTEM_STATE:?}"
touch "$STATE"
get() { awk -F= -v k="$1" '$1==k {print $2}' "$STATE" | tail -n1; }
setv() {
  awk -F= -v k="${1%%=*}" '$1!=k' "$STATE" > "$STATE.tmp" 2>/dev/null || true
  echo "$1" >> "$STATE.tmp"; mv "$STATE.tmp" "$STATE"
}
for a in "$@"; do
  case "$a" in
    *=*) setv "$a" ;;
    dev_boot_signed_only) v=$(get "$a"); [ -n "$v" ] && echo "$v" || echo 1 ;;
    dev_boot_external|dev_boot_usb) v=$(get "$a"); [ -n "$v" ] && echo "$v" || echo 0 ;;
    *) v=$(get "$a"); [ -n "$v" ] && echo "$v" || exit 1 ;;
  esac
done
"""

STUB_CGPT = """#!/bin/bash
# Repond aux requetes "show" utilisees par le projet.
args="$*"
label="${CGPT_P2_LABEL:-ASTRA}"
case "$args" in
  *"show -i 1 -t"*) echo "fe3a2a5d-4f32-41a7-b725-accc3285a309" ;;
  *"show -i 2 -l"*) echo "$label" ;;
  *"show -i 2 -u"*) echo "11111111-2222-3333-4444-555555555555" ;;
  *"show"*) echo " 1 BIOS_START     8192  131072 KERN-A" ;;
  *) : ;;
esac
exit 0
"""

STUB_FUTILITY = "#!/bin/bash\nexit 0\n"


def make_stubs(base):
    bindir = os.path.join(base, "bin")
    os.makedirs(bindir, exist_ok=True)
    for name, body in (("rootdev", STUB_ROOTDEV), ("crossystem", STUB_CROSSYSTEM),
                       ("cgpt", STUB_CGPT), ("futility", STUB_FUTILITY)):
        _write(os.path.join(bindir, name), body, 0o755)
    return bindir


def bash_env(base, bindir, extra=None):
    env = dict(os.environ)
    env["PATH"] = bindir + os.pathsep + env.get("PATH", "")
    env["AC_SYSFS"] = os.path.join(base, "sys")
    env["AC_PROCFS"] = os.path.join(base, "proc")
    env["CROSSYSTEM_STATE"] = os.path.join(base, "crossystem.state")
    if extra:
        env.update(extra)
    return env
