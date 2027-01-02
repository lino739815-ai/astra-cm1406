#!/usr/bin/env python3
"""Construit l'archive rootfs astra-cm1406 depuis l'ISO astraOS ARM64 officielle.

    python3 tools/make-rootfs.py --iso astraOS-27.1.2-aarch64.iso \
        --out astra-cm1406-rootfs-0.1.0.tar.gz --version 0.1.0

Autres entrees acceptees : --squashfs root.sqfs, --rootfs-dir DIR (deja extrait).
Requis : unsquashfs (squashfs-tools), bsdtar si present (sinon lecteur ISO9660
integre), tar + gzip. Sur une machine ordinaire ou en CI ; jamais sur le
Chromebook (pas de python3 en ChromeOS, voir docs/PORT.md).

Transformations appliquees au rootfs Debian+Astra extrait du squashfs :
  - noyau Debian retire (vmlinuz/initrd dans /boot, /usr/lib/modules/*) :
    le noyau et ses modules seront ceux de ChromeOS, recopies sur la cle
    par install/install-usb.sh au moment de l'installation ;
  - overlay materiel CM1406 (hardware/overlay) applique ;
  - machine-id vide, cles SSH d'hote absentes, racine verrouillee,
    aucun utilisateur humain (l'assistant Astra du 1er demarrage en cree un) ;
  - fstab mis en attente (l'installeur ecrit le vrai PARTUUID).
Le resultat est verifie (astra-init en PID 1, binaire ARM64, services)
avant empaquetage en .tar.gz deterministe + fichier .sha256.
"""
import argparse
import io
import os
import re
import shutil
import stat
import struct
import subprocess
import sys
import tarfile
import tempfile
import urllib.request

SECTOR = 2048


def log(msg):
    print(msg, flush=True)


def die(msg):
    print(f"[-] make-rootfs: {msg}", file=sys.stderr)
    raise SystemExit(1)


def sha256_of(path):
    import hashlib

    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 22), b""):
            h.update(chunk)
    return h.hexdigest()


# --------------------------------------------------------------------------
# Extraction du fichier astra/root.sqfs depuis l'ISO (bsdtar, sinon ISO9660)
# --------------------------------------------------------------------------

def _rr_name(rec, name_len):
    """Nom Rock Ridge (entree NM) d'un enregistrement, ou None."""
    for start in (33 + name_len, 33 + name_len + 1):
        if start % 2 and start < len(rec):
            start += 1
        pos = start
        parts = []
        while pos + 4 <= len(rec) and rec[pos] != 0:
            sig = rec[pos:pos + 2]
            ln = rec[pos + 2]
            if ln < 4 or pos + ln > len(rec):
                break
            if sig == b"NM" and ln > 5:
                parts.append(rec[pos + 5:pos + ln])
            elif sig == b"ST":
                break
            pos += ln
        if parts:
            return b"".join(parts).decode("utf-8", "surrogateescape")
    return None


def _dir_records(data):
    """Enregistrements ISO9660 d'un bloc-annuaire (bytes) -> [(nom, extent, taille, flags)]."""
    out = []
    off = 0
    while off < len(data):
        ln = data[off]
        if ln == 0:
            off += SECTOR - (off % SECTOR)
            continue
        rec = data[off:off + ln]
        if len(rec) < 34:
            break
        extent = struct.unpack_from("<I", rec, 2)[0]
        size = struct.unpack_from("<I", rec, 10)[0]
        flags = rec[25]
        name_len = rec[32]
        raw = rec[33:33 + name_len]
        name = _rr_name(rec, name_len)
        if name is None:
            name = raw.decode("ascii", "replace")
            name = re.sub(r";\d+$", "", name)
            if flags & 0x02 and name.endswith("."):
                name = name[:-1]
        out.append((name, extent, size, flags))
        off += ln
    return out


def iso_extract_file(iso_path, inner, out_path):
    """Extrait un fichier d'une ISO9660 (un seul extent) par lecture directe."""
    parts = [p for p in inner.split("/") if p]
    with open(iso_path, "rb") as f:

        def read_at(sector, size):
            f.seek(sector * SECTOR)
            return f.read(size)

        pvd = read_at(16, SECTOR)
        if len(pvd) < 190 or pvd[0] != 1:
            die(f"{iso_path} : volume primaire ISO9660 introuvable")
        extent = struct.unpack_from("<I", pvd, 156 + 2)[0]
        size = struct.unpack_from("<I", pvd, 156 + 10)[0]
        for i, part in enumerate(parts):
            records = _dir_records(read_at(extent, size))
            hit = None
            for name, ext, sz, flags in records:
                if name.upper() == part.upper():
                    hit = (name, ext, sz, flags)
                    break
            if hit is None:
                die(f"{inner} introuvable dans {iso_path} (cherche {part})")
            _, extent, size, flags = hit
            if i == len(parts) - 1:
                if flags & 0x80:
                    die(f"{inner} est en multi-extent dans l'ISO : installez bsdtar "
                        "(libarchive-tools) pour l'extraire.")
                with open(out_path, "wb") as out:
                    remaining = size
                    here, off = extent, 0
                    while remaining > 0:
                        chunk = min(remaining, 1 << 22)
                        f.seek(here * SECTOR + off)
                        blob = f.read(chunk)
                        if not blob:
                            die(f"{inner} : lecture courte dans l'ISO")
                        out.write(blob)
                        remaining -= len(blob)
                        off += len(blob)
                return out_path
    die(f"{inner} introuvable dans {iso_path}")


def extract_squashfs_from_iso(iso_path, out_path):
    """astra/root.sqfs -> out_path, via bsdtar si present, sinon ISO9660 integre."""
    inner = "astra/root.sqfs"
    if shutil.which("bsdtar"):
        with open(out_path, "wb") as out:
            r = subprocess.run(["bsdtar", "-xOf", iso_path, inner], stdout=out)
        if r.returncode == 0 and os.path.getsize(out_path) > 0:
            return out_path
        log("   bsdtar n'a pas pu lire l'ISO, repli sur le lecteur ISO9660 integre...")
    iso_extract_file(iso_path, inner, out_path)
    return out_path


def check_squashfs_magic(path):
    with open(path, "rb") as f:
        magic = f.read(4)
    if magic != b"hsqs":
        die(f"{path} n'est pas un squashfs (magic {magic!r}) — mauvaise ISO ?")
    return path


def unsquashfs_extract(sqfs_path, dest, use_sudo=True):
    exe = shutil.which("unsquashfs")
    if not exe:
        die("unsquashfs absent : installez squashfs-tools (sudo apt install squashfs-tools).")
    if os.path.exists(dest):
        shutil.rmtree(dest)
    cmd = []
    if os.geteuid() != 0 and use_sudo and shutil.which("sudo"):
        cmd += ["sudo"]
    cmd += [exe, "-d", dest, "-no-progress", "-f", sqfs_path]
    log(f"== Extraction du rootfs ({' '.join(cmd)})...")
    r = subprocess.run(cmd, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, text=True)
    if r.returncode != 0:
        die(f"unsquashfs a echoue : {r.stderr.strip()[-400:]}")
    return dest


# --------------------------------------------------------------------------
# Transformations du rootfs
# --------------------------------------------------------------------------

def _remove_children(path):
    if not os.path.isdir(path):
        return
    for child in os.listdir(path):
        p = os.path.join(path, child)
        if os.path.islink(p) or os.path.isfile(p):
            os.unlink(p)
        else:
            shutil.rmtree(p)


def strip_debian_kernel(root):
    """Retire noyau/modules Debian : ceux de ChromeOS seront recopies par l'installeur."""
    moddir = os.path.join(root, "usr/lib/modules")
    _remove_children(moddir)
    os.makedirs(moddir, exist_ok=True)
    with open(os.path.join(moddir, "README-cm1406.txt"), "w") as f:
        f.write(
            "Ce repertoire est volontairement vide de modules Debian dans\n"
            "l'archive astra-cm1406. install/install-usb.sh y recopie les\n"
            "modules du noyau ChromeOS ( /lib/modules/<version-en-cours> )\n"
            "au moment de l'installation sur la cle : le CM1406 (MT8189)\n"
            "ne demarre pas avec le noyau Debian generique de l'ISO ARM64.\n"
            "Terrain 55 : le noyau mainline permux (panfrost) peut aussi\n"
            "s'y trouver sous son <kver> (voir /boot/permux-kernel/kver) :\n"
            "il est signe en slot d'essai, le noyau ChromeOS restant le\n"
            "repli garanti.\n"
        )
    bootdir = os.path.join(root, "boot")
    stripped = 0
    for dirpath, _dirs, files in os.walk(bootdir):
        for name in files:
            if (name.startswith(("vmlinuz", "initrd", "config-", "System.map-"))
                    or name in ("vmlinuz", "initrd.img")):
                os.unlink(os.path.join(dirpath, name))
                stripped += 1
    log(f"   noyau Debian retire ({stripped} fichier(s) dans /boot, modules vides)")


def sanitize(root):
    mid = os.path.join(root, "etc/machine-id")
    if os.path.isfile(mid):
        open(mid, "w").close()
    sshdir = os.path.join(root, "etc/ssh")
    if os.path.isdir(sshdir):
        for name in os.listdir(sshdir):
            if name.startswith("ssh_host_"):
                os.unlink(os.path.join(sshdir, name))
    lists = os.path.join(root, "var/lib/apt/lists")
    _remove_children(lists)
    cachedir = os.path.join(root, "var/cache/apt")
    if os.path.isdir(cachedir):
        for name in os.listdir(cachedir):
            if name.endswith(".bin"):
                os.unlink(os.path.join(cachedir, name))
    with open(os.path.join(root, "etc/hostname"), "w") as f:
        f.write("astra\n")
    with open(os.path.join(root, "etc/fstab"), "w") as f:
        f.write("# ecrit par install/install-usb.sh (PARTUUID de la partition racine de la cle)\n")
    resolv = os.path.join(root, "etc/resolv.conf")
    if os.path.isfile(resolv) and not os.path.islink(resolv):
        os.unlink(resolv)
        os.symlink("/run/NetworkManager/resolv.conf", resolv)


def apply_overlay(root, overlay, version):
    if overlay:
        shutil.copytree(overlay, root, symlinks=True, dirs_exist_ok=True)
    vf = os.path.join(root, "etc/astra-cm1406/port-version")
    if os.path.isfile(vf):
        with open(vf) as f:
            content = f.read().replace("__ASTRA_CM1406_VERSION__", version)
        with open(vf, "w") as f:
            f.write(content)
    for rel in ("usr/local/libexec/cm1406/bootcheck", "usr/local/bin/cm1406-diag"):
        p = os.path.join(root, rel)
        if os.path.isfile(p):
            os.chmod(p, 0o755)


def upstream_version(root):
    p = os.path.join(root, "usr/lib/os-release")
    try:
        with open(p) as f:
            for line in f:
                m = re.match(r'VERSION_ID="?([^"\n]+)"?', line)
                if m:
                    return m.group(1)
    except OSError:
        pass
    return "?"


def parse_passwd(root):
    rows = []
    with open(os.path.join(root, "etc/passwd")) as f:
        for line in f:
            flds = line.rstrip("\n").split(":")
            if len(flds) >= 7:
                try:
                    uid = int(flds[2])
                except ValueError:
                    continue
                rows.append((flds[0], uid))
    return rows


# --------------------------------------------------------------------------
# Verification du rootfs transforme
# --------------------------------------------------------------------------

def _resolve_in_root(root, target):
    """Chemin absolu du rootfs -> chemin reel dans l'arbre extrait."""
    return os.path.join(root, target.lstrip("/"))


def verify_root(root):
    errors = []
    warns = []

    def need(cond, msg):
        if not cond:
            errors.append(msg)

    # PID 1 : /sbin/init doit mener a /System/Core/astra-init (executable).
    init = os.path.join(root, "sbin/init")
    need(os.path.lexists(init), "/sbin/init absent")
    if os.path.islink(init):
        target = os.readlink(init)
        real = _resolve_in_root(root, target) if target.startswith("/") else \
            os.path.normpath(os.path.join(os.path.dirname(init), target))
        need(os.path.isfile(real) and os.access(real, os.X_OK),
             f"/sbin/init -> {target} : cible absente ou non executable")
    for rel in ("System/Core/astra-init", "System/Core/astrad",
                "System/Core/sysboard", "System/Core/astra-update"):
        p = os.path.join(root, rel)
        need(os.path.isfile(p) and os.access(p, os.X_OK), f"{rel} absent ou non executable")
    for rel in ("System/Library/Astra/services/astrad.service",
                "System/Library/Astra/services/network.service",
                "System/Library/Astra/services/elogind.service",
                "System/Library/Astra/services/dbus.service",
                "System/Library/Astra/services/cm1406.service",
                "etc/modules-load.d/astra-cm1406.conf",
                "etc/wireplumber/wireplumber.conf.d/51-cm1406-audio.conf",
                "usr/share/alsa/ucm2/mt8189_rt5650/HiFi.conf",
                "usr/share/alsa/ucm2/mt8189_rt5650/mt8189_rt5650.conf",
                "usr/local/libexec/cm1406/bootcheck"):
        need(os.path.lexists(os.path.join(root, rel)), f"service/fichier absent : {rel}")

    # Binaire ARM64 : evite de paqueter par erreur l'ISO x86_64.
    board = os.path.join(root, "System/Core/sysboard")
    if os.path.isfile(board):
        with open(board, "rb") as f:
            head = f.read(20)
        if len(head) == 20 and head[:4] == b"\x7fELF":
            machine = struct.unpack_from("<H", head, 18)[0]
            need(machine == 183, f"sysboard est un binaire e_machine={machine}, pas AArch64 (183) — mauvaise ISO ?")
        else:
            warns.append("sysboard n'est pas un ELF lisible : verification d'architecture passee")

    # Aucun noyau Debian residuel (sauf le noyau permux de terrain 55,
    # integre apres transform_root par embed_kernel : logo si kver).
    moddir = os.path.join(root, "usr/lib/modules")
    leftovers = [n for n in os.listdir(moddir)] if os.path.isdir(moddir) else []
    pk = os.path.join(root, "boot/permux-kernel/kver")
    allowed = [[], ["README-cm1406.txt"]]
    if os.path.isfile(pk):
        kver = open(pk).read().strip()
        allowed.append(sorted(["README-cm1406.txt", kver]))
        allowed.append([kver])
    need(sorted(leftovers) in allowed,
         f"modules Debian residuels dans /usr/lib/modules : {leftovers}")
    bootdir = os.path.join(root, "boot")
    stray = []
    for dirpath, _d, files in os.walk(bootdir):
        stray += [n for n in files if n.startswith(("vmlinuz", "initrd"))]
    need(not stray, f"noyau Debian residuel dans /boot : {stray}")

    # Aucun utilisateur humain : c'est l'assistant Astra qui cree le 1er compte.
    try:
        humans = [n for n, uid in parse_passwd(root) if 1000 <= uid < 60000]
    except OSError:
        humans = ["<passwd illisible>"]
    need(not humans, f"utilisateur(s) humain(s) deja presents : {humans} (l'assistant Astra ne se declencherait pas)")

    # Racine verrouillee.
    try:
        with open(os.path.join(root, "etc/shadow")) as f:
            for line in f:
                flds = line.rstrip("\n").split(":")
                if flds and flds[0] == "root":
                    need(len(flds) > 1 and flds[1].startswith(("!", "*")),
                         "compte root non verrouille dans /etc/shadow")
                    break
            else:
                errors.append("aucune ligne root dans /etc/shadow")
    except OSError:
        errors.append("/etc/shadow illisible")

    mid = os.path.join(root, "etc/machine-id")
    if os.path.isfile(mid) and os.path.getsize(mid) > 0:
        warns.append("machine-id non vide (sera regenere par astra-init au 1er demarrage)")

    return errors, warns


# --------------------------------------------------------------------------
# Fichiers integres au tarball (terrain 17 : installation sans reseau)
# --------------------------------------------------------------------------
FW_BASE = ("https://git.kernel.org/pub/scm/linux/kernel/git/firmware/"
           "linux-firmware.git/plain/mediatek/mt7925")
FW_BLOBS = ("WIFI_MT7925_PATCH_MCU_1_1_hdr.bin", "WIFI_RAM_CODE_MT7925_1_1.bin",
            "BT_RAM_CODE_MT7925_1_1_hdr.bin")
TOOLS_URL = ("https://github.com/lino739815-ai/astra-cm1406/releases/download/"
             "tools-v{version}/astra-cm1406-tools-{version}.tar.gz")


def _fetch(url, timeout=60):
    with urllib.request.urlopen(url, timeout=timeout) as r:
        return r.read()


def embed_extras(root, version, fetch=None):
    """Integre iw (+libnl) et les blobs MT7925 dans le rootfs construit.

    Terrain 17 : ces fichiers etaient recuperes a l'installation
    (provision_iw / ensure_mt7925_firmware), ce qui allongeait chaque
    installation de 0 sur mauvaise connexion. Desormais le tarball les
    contient deja : l'installateur ne telecharge (quasiment) plus que
    le tarball lui-meme (reprenable). Echec ici = avertissement
    seulement, les replis cote installateur existent toujours.
    Desactivable : ASTRA_EMBED_EXTRAS=0. `fetch(url) -> bytes`
    injectable pour les tests.
    """
    if fetch is None and os.environ.get("ASTRA_EMBED_EXTRAS", "1") == "0":
        log("== embed_extras desactive (ASTRA_EMBED_EXTRAS=0)")
        return
    fetch = fetch or _fetch
    # Firmwares MT7925 aux deux emplacements listes par l'installateur.
    for blob in FW_BLOBS:
        try:
            data = fetch(f"{FW_BASE}/{blob}")
        except Exception as e:  # pas de reseau : repli installateur
            log(f"   [warn] firmware {blob} non telecharge ({e}) : repli installateur")
            continue
        for sub in ("usr/lib/firmware/updates/mediatek/mt7925",
                    "usr/lib/firmware/mediatek/mt7925"):
            dest = os.path.join(root, sub, blob)
            os.makedirs(os.path.dirname(dest), exist_ok=True)
            with open(dest, "wb") as f:
                f.write(data)
    # Outil iw absent de l'ISO Astra (release tools-<version>).
    try:
        data = fetch(TOOLS_URL.format(version=version))
        with tarfile.open(fileobj=io.BytesIO(data), mode="r:gz") as tf:
            for raw_name in tf.getnames():
                name = raw_name[2:] if raw_name.startswith("./") else raw_name
                if name != "usr/sbin/iw" and not name.startswith(
                        "usr/lib/aarch64-linux-gnu/libnl"):
                    continue
                member = tf.extractfile(raw_name)
                if member is None:
                    continue
                dest = os.path.join(root, name)
                os.makedirs(os.path.dirname(dest), exist_ok=True)
                with open(dest, "wb") as f:
                    f.write(member.read())
                if name == "usr/sbin/iw":
                    os.chmod(dest, 0o755)
        log("== iw + libnl integres au rootfs (aucun telechargement a l'install)")
    except Exception as e:
        log(f"   [warn] outils iw non integres ({e}) : repli provision_iw a l'install")


MESA_TARBALL_URL = ("https://github.com/lino739815-ai/astra-cm1406/releases/"
                    "download/mesa-v0.1.0/astra-mesa-v0.1.0.tar.gz")
MESA_MARKER = "usr/share/astra-cm1406/mesa-ours.version"


def embed_mesa(root, fetch=None):
    """Integre NOTRE Mesa (compile en CI depuis les sources upstream).

    Terrain 56 (demande utilisateur) : plus aucun binaire GPU permux.
    Le workflow build-mesa compile le paquet source Mesa de Debian
    trixie (Mesa upstream : panfrost + gallium-va) et publie les
    bibliotheques arm64 en release mesa-v0.1.0 ; le builder les
    telecharge et les extrait par-dessus le Mesa Debian du rootfs
    (memes chemins standards, aucun chemin cote). Sous le noyau
    d'essai terrain 55 (pilote panfrost upstream), c'est ce Mesa
    qui accelere le Mali-G57.
    Desactivable : ASTRA_EMBED_MESA=0. Echec = avertissement seulement :
    le Mesa Debian du rootfs (panfrost deja present) reste en place,
    et l'installateur retente le telechargement (provision_mesa).
    """
    if fetch is None and os.environ.get("ASTRA_EMBED_MESA", "1") == "0":
        log("== embed_mesa desactive (ASTRA_EMBED_MESA=0)")
        return
    fetch = fetch or _fetch
    # Nettoyage paranoiaque : aucun residu userspace permux (terrain 37).
    legacy = os.path.join(root, "usr/lib/permux")
    if os.path.isdir(legacy):
        shutil.rmtree(legacy, ignore_errors=True)
        log("   ancien arbre GPU permux purge (/usr/lib/permux)")
    try:
        data = fetch(MESA_TARBALL_URL)
    except Exception as e:
        log(f"   [warn] Mesa maison non telecharge ({e}) : Mesa Debian du rootfs conserve")
        return
    try:
        done = 0
        with tarfile.open(fileobj=io.BytesIO(data), mode="r:gz") as tf:
            for raw_name in tf.getnames():
                name = raw_name[2:] if raw_name.startswith("./") else raw_name
                if not (name.startswith("usr/lib/aarch64-linux-gnu/")
                        or name == MESA_MARKER):
                    continue
                member = tf.extractfile(raw_name)
                if member is None:
                    continue
                dest = os.path.join(root, name)
                os.makedirs(os.path.dirname(dest), exist_ok=True)
                with open(dest, "wb") as f:
                    f.write(member.read())
                mode = tf.getmember(raw_name).mode
                if mode:
                    os.chmod(dest, mode)
                done += 1
        if done == 0:
            log("   [warn] tarball Mesa maison vide ou chemins inattendus : Mesa Debian conserve")
            return
        log(f"== Mesa maison integre au rootfs ({done} fichier(s), release mesa-v0.1.0)")
        vf = os.path.join(root, MESA_MARKER)
        if os.path.isfile(vf):
            log(f"   version : {open(vf).read().strip()}")
        # Cache ld.so a jour pour le 1er demarrage (best effort en cross ;
        # le service cm1406-gpu regenere le cache natif a chaque boot).
        ld = shutil.which("ldconfig")
        if ld:
            r = subprocess.run([ld, "-r", root], capture_output=True,
                               text=True, timeout=180)
            if r.returncode:
                log(f"   [warn] ldconfig cross en echec ({r.returncode}) : "
                    "le service cm1406-gpu regenere le cache au boot")
    except Exception as e:
        log(f"   [warn] Mesa maison non integre ({e}) : Mesa Debian du rootfs conserve")


def _load_permux_kernel():
    try:
        import permux_kernel
        return permux_kernel
    except ImportError:
        import importlib.util
        p = os.path.join(os.path.dirname(os.path.abspath(__file__)),
                         "permux_kernel.py")
        if not os.path.exists(p):
            return None
        spec = importlib.util.spec_from_file_location("permux_kernel", p)
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)
        return mod


def embed_kernel(root, fetch=None):
    """Integre le noyau permux (mainline + panfrost) dans le rootfs.

    Terrain 55 : le noyau ChromeOS tient le Mali-G57 en DDK proprio
    (terrain 54) — Mesa panfrost ne peut pas accelerer dessus. Le
    noyau permux (linux-image-permux, meme depot APT que les
    pilotes terrain 37) est embarque (Image, DTBs tarkin, modules)
    avec les outils Debian d'amorcage (update-initramfs, mkimage,
    cgpt). L'installateur le signe en slot d'essai avec repli
    ChromeOS automatique. Desactivable : ASTRA_EMBED_KERNEL=0.
    Echec = avertissement seulement : sans boot/permux-kernel,
    l'installateur garde son mode historique mono-noyau.
    """
    if fetch is None and os.environ.get("ASTRA_EMBED_KERNEL", "1") == "0":
        log("== embed_kernel desactive (ASTRA_EMBED_KERNEL=0)")
        return
    mod = _load_permux_kernel()
    if mod is None:
        log("   [warn] tools/permux_kernel.py introuvable : noyau permux non integre")
        return
    try:
        kver = mod.install_kernel(root, fetch=fetch or _fetch, log=log)
        log(f"== Noyau permux {kver} integre au rootfs (slot d'essai a l'install)")
    except Exception as e:
        log(f"   [warn] noyau permux non integre ({e}) : mode mono-noyau ChromeOS")


def transform_root(root, overlay, version):
    log("== Transformation du rootfs pour CM1406...")
    strip_debian_kernel(root)
    sanitize(root)
    apply_overlay(root, overlay, version)
    # Terrain 46 : repertoires de premier niveau en root:root dans
    # l'arbre transforme (l'installeur fait de meme apres extraction,
    # cf. install-usb.sh). Constat appareil : /etc owned by 1000 ->
    # polkitd refuse de charger ses regles (canonicalisation
    # 'unsafe path transition'). Sans root, chown echoue : simple
    # avertissement (pack_rootfs force --owner=0 de toute facon).
    for _name in ("etc", "usr", "var", "boot", "root", "home", "srv",
                  "opt", "mnt", "media", "tmp", "System"):
        _p = os.path.join(root, _name)
        if os.path.isdir(_p) and not os.path.islink(_p):
            try:
                os.chown(_p, 0, 0)
            except PermissionError:
                log(f"   [warn] terrain 46 : chown root:root {_name} impossible sans privilege (pack --owner=0 compensera)")
                break
    # Terrain 47 : rules.d lisible par polkitd (utilisateur polkitd
    # apres chute de privileges) : 0755 explicite, meme sans root.
    _pd = os.path.join(root, "etc/polkit-1")
    _rd = os.path.join(_pd, "rules.d")
    os.makedirs(_rd, exist_ok=True)
    os.chmod(_rd, 0o755)
    if os.path.isdir(_pd):
        os.chmod(_pd, 0o755)
    errors, warns = verify_root(root)
    for w in warns:
        log(f"   [warn] {w}")
    if errors:
        for e in errors:
            print(f"[-] make-rootfs: verification: {e}", file=sys.stderr)
        raise SystemExit(1)
    log("== Rootfs verifie : PID 1 Astra, binaire ARM64, aucun noyau Debian, aucun compte (assistant au 1er demarrage)")


# --------------------------------------------------------------------------
# Empaquetage
# --------------------------------------------------------------------------

def pack_rootfs(root, out_path):
    tmp = out_path + ".tmp"
    cmd = (f"tar --sort=name --numeric-owner --owner=0 --group=0 -cf - -C {root!r} . "
           f"| gzip -n -9 > {tmp!r}")
    log(f"== Empaquetage -> {out_path} (tar.gz, quelques minutes)...")
    r = subprocess.run(["/bin/sh", "-c", cmd])
    if r.returncode != 0:
        die("tar/gzip a echoue pendant l'empaquetage")
    os.replace(tmp, out_path)
    digest = sha256_of(out_path)
    with open(out_path + ".sha256", "w") as f:
        f.write(f"{digest}  {os.path.basename(out_path)}\n")
    log(f"== {out_path} : {os.path.getsize(out_path) >> 20} Mio, sha256={digest[:16]}...")
    return digest


# --------------------------------------------------------------------------

def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    src = ap.add_mutually_exclusive_group(required=True)
    src.add_argument("--iso", help="ISO astraOS aarch64 officielle")
    src.add_argument("--squashfs", help="astra/root.sqfs extrait de l'ISO")
    src.add_argument("--rootfs-dir", help="rootfs deja extrait (tests, dev)")
    here = os.path.dirname(os.path.abspath(__file__))
    repo = os.path.dirname(here)
    ap.add_argument("--overlay", default=os.path.join(repo, "hardware", "overlay"))
    ap.add_argument("--out", required=True, help="archive .tar.gz de sortie")
    ap.add_argument("--version", default=None, help="version du port (defaut : fichier VERSION)")
    ap.add_argument("--workdir", default=None)
    ap.add_argument("--keep-work", action="store_true")
    ap.add_argument("--expected-sha256", default=None, help="SHA256 attendu de l'ISO (abandon si different)")
    ap.add_argument("--no-sudo", action="store_true", help="ne jamais passer par sudo pour unsquashfs")
    args = ap.parse_args(argv)

    version = args.version
    if not version:
        vfile = os.path.join(repo, "VERSION")
        version = open(vfile).read().strip() if os.path.exists(vfile) else "0.0.0-dev"

    workdir = args.workdir or tempfile.mkdtemp(prefix="astra-cm1406-build.")
    made_workdir = args.workdir is None
    root = os.path.join(workdir, "rootfs")
    try:
        if args.iso:
            log(f"== ISO : {args.iso}")
            if args.expected_sha256:
                got = sha256_of(args.iso)
                if got.lower() != args.expected_sha256.lower():
                    die(f"SHA256 de l'ISO different (attendu {args.expected_sha256}, obtenu {got})")
                log("   SHA256 de l'ISO verifie")
            sqfs = check_squashfs_magic(extract_squashfs_from_iso(
                args.iso, os.path.join(workdir, "root.sqfs")))
            unsquashfs_extract(sqfs, root, use_sudo=not args.no_sudo)
            # Le .sqfs temporaire fait ~1,4 Gio : supprime apres extraction
            # pour laisser la place au rootfs extrait + a l'archive finale (CI).
            try:
                os.unlink(sqfs)
            except OSError:
                pass
        elif args.squashfs:
            unsquashfs_extract(check_squashfs_magic(args.squashfs), root,
                               use_sudo=not args.no_sudo)
        else:
            if os.path.abspath(args.rootfs_dir) == os.path.abspath(root):
                die("--workdir/rootfs doit differer de --rootfs-dir")
            log(f"== Rootfs fourni : {args.rootfs_dir} (copie de travail dans {workdir})")
            shutil.copytree(args.rootfs_dir, root, symlinks=True)

        log(f"   astraOS upstream detecte : version {upstream_version(root)}")
        transform_root(root, args.overlay, version)
        embed_extras(root, version)
        embed_mesa(root)
        embed_kernel(root)
        out_abs = os.path.abspath(args.out)
        os.makedirs(os.path.dirname(out_abs), exist_ok=True)
        pack_rootfs(root, out_abs)
        log(f"== Termine : {out_abs} (+ .sha256)")
        log("   Sur le CM1406 : telechargez cette archive et son .sha256 dans Downloads,")
        log("   puis sudo bash install.sh --rootfs ~/MyFiles/Downloads/<archive> (voir README).")
    finally:
        if made_workdir and not args.keep_work:
            shutil.rmtree(workdir, ignore_errors=True)
        elif args.keep_work:
            log(f"   arbre de travail conserve : {workdir}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
