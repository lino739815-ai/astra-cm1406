#!/usr/bin/env python3
"""Noyau permux (linux-image-permux) pour CM1406 — terrain 55.

Le noyau ChromeOS de nos cles tient le Mali-G57 via le DDK ARM
r54p1 compile en dur (terrain 54) : aucun module panfrost/panthor
n'existe dans ce noyau, donc Mesa panfrost ne peut pas accelerer.
Permux (Debian pour la meme machine) boote un noyau mainline
(linux-next + patches targuet MT8189) avec panfrost : nous
adoptons la meme voie, en slot d'essai avec repli ChromeOS.

Ce module telecharge le .deb linux-image-permux depuis le depot
APT permux (meme machinerie d'index que permux_gpu : Filename
echappes, version la plus elevee) et installe dans le rootfs :
  boot/permux-kernel/Image, dtb/*.dtb, cmdline.upstream, kver
  usr/lib/modules/<kver>/            (modules du noyau permux)
plus les outils Debian necessaires sur la machine au moment de
l'installation et au boot : update-initramfs (+ kmod, cpio,
klibc-utils) pour generer l'initrd en chroot arm64, mkimage
(u-boot-tools) pour assembler le FIT signe, cgpt/futility
(vboot-utils) pour la promotion de slot (service kernel-check).

Sous-commandes :
  install <rootfs>                  (builder, appele par make-rootfs)
  select-dtb <dtbdir> <devicetree>  (installeur : DTB de CET appareil,
                                     compare compatible + linux,keymap
                                     avec l'arbre en cours d'execution)
  its <image> <initrd> <dtb> <out>  (source FIT pour mkimage)

Pur stdlib (+ helpers de permux_gpu, meme dossier).
"""
import os
import re
import shutil
import struct
import subprocess
import sys
import tempfile

try:
    import permux_gpu
except ImportError:  # charge depuis un autre cwd (make-rootfs)
    import importlib.util
    _p = os.path.join(os.path.dirname(os.path.abspath(__file__)),
                      "permux_gpu.py")
    _spec = importlib.util.spec_from_file_location("permux_gpu", _p)
    permux_gpu = importlib.util.module_from_spec(_spec)
    _spec.loader.exec_module(permux_gpu)

DEBIAN_POOL = "https://deb.debian.org/debian/pool/main"
# (repertoire pool, paquet, architectures acceptees)
DEB_TOOLS = (
    ("initramfs-tools", "initramfs-tools", ("all", "arm64")),
    ("kmod", "kmod", ("arm64",)),
    ("cpio", "cpio", ("arm64",)),
    ("klibc", "klibc-utils", ("arm64",)),
    ("u-boot", "u-boot-tools", ("arm64",)),
    ("vboot-utils", "vboot-utils", ("arm64",)),
)
KERNEL_DEST = "boot/permux-kernel"


def _kernel_deb_entry(idx):
    """(paquet versionne, entree d'index) via le meta-paquet permux."""
    meta = idx.get("linux-image-permux")
    if not meta:
        raise RuntimeError("linux-image-permux absent de l'index permux")
    m = re.search(r"(linux-image-[A-Za-z0-9][A-Za-z0-9+._~-]*)",
                  meta.get("Depends", ""))
    if not m:
        raise RuntimeError("Depends linux-image-* introuvable")
    entry = idx.get(m.group(1))
    if not entry:
        raise RuntimeError(f"{m.group(1)} absent de l'index permux")
    return m.group(1), entry


def _debian_deb_url(fetch, srcpkg, arches):
    """URL du .deb arm64/all le plus recent dans le pool Debian."""
    listing = fetch(f"{DEBIAN_POOL}/{srcpkg[0]}/{srcpkg}/")
    if isinstance(listing, bytes):
        listing = listing.decode("utf-8", "replace")
    best_url, best_ver = None, None
    for fn in re.findall(r'href="([^"]+\.deb)"', listing):
        base = fn.split("/")[-1]
        parts = base[:-4].split("_")
        if len(parts) < 3:
            continue
        ver, arch = parts[-2], parts[-1]
        if arch not in arches:
            continue
        if best_ver is None or permux_gpu._debver_cmp(ver, best_ver) > 0:
            best_url = f"{DEBIAN_POOL}/{srcpkg[0]}/{srcpkg}/{base}"
            best_ver = ver
    return best_url


def _embed_debian_tools(root, fetch, log):
    """Extrait initramfs-tools/kmod/cpio/klibc/mkimage/cgpt dans root.

    Best effort par paquet : l'installateur degrade proprement en
    noyau ChromeOS seul si un outil manque (prepare_permux_kernel).
    """
    done = []
    for srcpkg, _pkg, arches in DEB_TOOLS:
        try:
            url = _debian_deb_url(fetch, srcpkg, arches)
            if not url:
                log(f"   [warn] {srcpkg}: aucun .deb dans le pool Debian")
                continue
            permux_gpu.extract_deb(fetch(url), root)
            done.append(srcpkg)
        except Exception as e:
            log(f"   [warn] outil {srcpkg} non integre ({e})")
    return done


def install_kernel(root, fetch=None, log=print):
    """Integre Image + DTBs + modules du noyau permux dans root.

    Retourne la version du noyau (kver). Leve en cas d'echec reseau
    ou de structure inattendue (l'appelant degrade en warn : sans
    boot/permux-kernel, l'installateur reste en mode historique).
    """
    fetch = fetch or permux_gpu._fetch
    idx = permux_gpu.parse_packages(
        permux_gpu._index_text(fetch, permux_gpu.PERMUX_INDEX))
    pkg, entry = _kernel_deb_entry(idx)
    url = (permux_gpu.PERMUX_BASE + "/"
           + permux_gpu._unescape_filename(entry["Filename"]).lstrip("/"))
    log(f"== Telechargement du noyau permux {pkg} ({entry.get('Version')})")
    data = fetch(url)
    stage = tempfile.mkdtemp(prefix="permux-kernel.")
    try:
        permux_gpu.extract_deb(data, stage)
        images = [os.path.join(stage, "boot", n)
                  for n in os.listdir(os.path.join(stage, "boot"))
                  if n.startswith("Image-")]
        if len(images) != 1:
            raise RuntimeError(f"Image(s) inattendue(s) dans le .deb: {images}")
        image = images[0]
        kver = os.path.basename(image)[len("Image-"):]
        dtb_src = os.path.join(stage, "boot", f"dtb-{kver}")
        mod_src = os.path.join(stage, "usr/lib/modules", kver)
        if not os.path.isdir(dtb_src) or not os.path.isdir(mod_src):
            raise RuntimeError("DTB ou modules absents du .deb noyau")
        dest = os.path.join(root, KERNEL_DEST)
        os.makedirs(os.path.join(dest, "dtb"), exist_ok=True)
        shutil.copyfile(image, os.path.join(dest, "Image"))
        cmdline = os.path.join(stage, "boot", f"cmdline-{kver}")
        if os.path.isfile(cmdline):
            shutil.copyfile(cmdline, os.path.join(dest, "cmdline.upstream"))
        dtbs = [n for n in os.listdir(dtb_src) if n.endswith(".dtb")]
        for n in dtbs:
            shutil.copyfile(os.path.join(dtb_src, n),
                            os.path.join(dest, "dtb", n))
        shutil.copytree(mod_src, os.path.join(root, "usr/lib/modules", kver),
                        symlinks=True, dirs_exist_ok=True)
        with open(os.path.join(dest, "kver"), "w") as f:
            f.write(kver + "\n")
    finally:
        shutil.rmtree(stage, ignore_errors=True)
    tools = _embed_debian_tools(root, fetch, log)
    log(f"== noyau permux {kver} integre : Image + {len(dtbs)} DTB + "
        f"modules ; outils Debian : {', '.join(tools) or 'aucun (voir warn)'}")
    depmod = shutil.which("depmod")
    if depmod:
        r = subprocess.run([depmod, "-b", root, kver],
                           capture_output=True, text=True, timeout=600)
        if r.returncode:
            log(f"   [warn] depmod hote en echec ({r.returncode}) : "
                "depmod final au chroot par update-initramfs (installateur)")
    else:
        log("   [warn] depmod absent sur l'hote : modules.dep genere "
            "au chroot par update-initramfs (installateur)")
    return kver


# ---------------------------------------------------------------------------
# Selecteur de DTB pour l'appareil en cours (installateur)
# ---------------------------------------------------------------------------

def fdt_properties(data):
    """{chemin/noeud: {propriete: octets}} d'un blob FDT (parseur minimal)."""
    if len(data) < 40 or data[:4] != b"\xd0\x0d\xfe\xed":
        return {}
    (_magic, _total, off_struct, off_strings, _rsv, _ver, _last_comp,
     _boot_cpu, _size_strings, size_struct) = struct.unpack_from(
        ">10I", data, 0)
    props, stack = {}, []
    off, end = off_struct, off_struct + size_struct

    def cstr(blob, start):
        stop = blob.index(b"\0", start)
        return blob[start:stop].decode("utf-8", "replace"), stop + 1

    while off + 4 <= end:
        (token,) = struct.unpack_from(">I", data, off)
        off += 4
        if token == 1:  # BEGIN_NODE
            name, off = cstr(data, off)
            off = (off + 3) & ~3
            stack.append(name)
        elif token == 2:  # END_NODE
            if stack:
                stack.pop()
        elif token == 3:  # PROP
            ln, nameoff = struct.unpack_from(">II", data, off)
            off += 8
            val = data[off:off + ln]
            off += (ln + 3) & ~3
            try:
                pname, _ = cstr(data, off_strings + nameoff)
            except ValueError:
                break
            path = "/" + "/".join(s for s in stack if s)
            props.setdefault(path, {})[pname] = val
        elif token == 9:  # END
            break
    return props


def _read_bytes(path):
    try:
        with open(path, "rb") as f:
            return f.read()
    except OSError:
        return b""


def _compat_list(raw):
    return [s.decode("utf-8", "replace") for s in raw.split(b"\0") if s]


def _running_keymap(dt_dir):
    km = _read_bytes(os.path.join(
        dt_dir, "soc/spi@11010800/ec@0/keyboard-controller/linux,keymap"))
    if km:
        return km
    for dirpath, dirs, files in os.walk(dt_dir):
        if os.path.basename(dirpath) == "keyboard-controller" \
                and "linux,keymap" in files:
            return _read_bytes(os.path.join(dirpath, "linux,keymap"))
    return b""


def select_dtb(dtb_dir, dt_dir):
    """Nom du .dtb correspondant a l'appareil (compatible + keymap)."""
    run_compat = _compat_list(_read_bytes(os.path.join(dt_dir, "compatible")))
    run_keymap = _running_keymap(dt_dir)
    best, best_score = "", (-1, -1, -1)
    try:
        names = sorted(os.listdir(dtb_dir))
    except OSError:
        return ""
    for fn in names:
        if not fn.endswith(".dtb"):
            continue
        props = fdt_properties(_read_bytes(os.path.join(dtb_dir, fn)))
        compat = _compat_list(props.get("/", {}).get("compatible", b""))
        keymap = b""
        for path, p in props.items():
            if path.endswith("/keyboard-controller") and "linux,keymap" in p:
                keymap = p["linux,keymap"]
                break
        common = 0
        for a, b in zip(compat, run_compat):
            if a != b:
                break
            common += 1
        score = (1 if run_keymap and keymap == run_keymap else 0,
                 common,
                 1 if compat and run_compat and compat[0] == run_compat[0]
                 else 0)
        if score > best_score:
            best, best_score = fn, score
    return best if best_score > (-1, -1, -1) else ""


def make_its(image, initrd, dtb, out):
    """Source FIT mono-DTB pour mkimage (chemins tels que passes)."""
    txt = f"""/dts-v1/;
/ {{
    description = "astra-cm1406 permux kernel";
    #address-cells = <1>;
    images {{
        kernel {{
            description = "kernel";
            data = /incbin/("{image}");
            type = "kernel";
            arch = "arm64";
            os = "linux";
            compression = "none";
        }};
        ramdisk {{
            description = "initramfs";
            data = /incbin/("{initrd}");
            type = "ramdisk";
            arch = "arm64";
            os = "linux";
            compression = "none";
        }};
        fdt {{
            description = "tarkin device tree";
            data = /incbin/("{dtb}");
            type = "flat_dt";
            arch = "arm64";
            compression = "none";
        }};
    }};
    configurations {{
        default = "conf";
        conf {{
            description = "boot";
            kernel = "kernel";
            ramdisk = "ramdisk";
            fdt = "fdt";
        }};
    }};
}};
"""
    with open(out, "w") as f:
        f.write(txt)


def main(argv=None):
    argv = list(sys.argv[1:] if argv is None else argv)
    if not argv:
        print(__doc__.splitlines()[0], file=sys.stderr)
        return 2
    cmd, args = argv[0], argv[1:]
    if cmd == "install" and len(args) == 1:
        print(install_kernel(args[0]))
        return 0
    if cmd == "select-dtb" and len(args) == 2:
        name = select_dtb(args[0], args[1])
        if not name:
            return 3
        print(name)
        return 0
    if cmd == "its" and len(args) == 4:
        make_its(args[0], args[1], args[2], args[3])
        return 0
    print(__doc__.splitlines()[0], file=sys.stderr)
    return 2


if __name__ == "__main__":
    raise SystemExit(main())
