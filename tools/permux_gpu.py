#!/usr/bin/env python3
"""Pilotes GPU permux (Mesa 26.3 panfrost/panvk + VAAPI) pour le CM1406.

Source : le depot APT de permux (Debian pour CM1406, meme machine),
paquets arm64 permux-opengl / permux-vulkan / permux-vaapi construits
depuis Mesa 26.3.3 patche (projet permuxlinux/permux, dossiers mesa/).
- permux-opengl : bibliotheques Mesa legerement installees a cote du
  systeme dans /usr/lib/permux/gl/lib, activees par ld.so.conf.d —
  ici ce sont les fichiers du .deb qui sont copies a cote apres
  activation par le fichier ld.so.conf.d de l'overlay ;
- permux-vulkan : driver panvk experimental pour Mali-G57 ;
- permux-vaapi : driver VA-API v4l2_request + firmware SCP linux-firmware.

Utilise par tools/make-rootfs.py (embarquement au build CI, terrain 37)
et par install/install-usb.sh (provisionnement a l'installation si le
tarball ne les contient pas encore). Extraction .deb en pur python3
stdlib (ar + tar.xz/gz) : le Chromebook n'a pas toujours ar/dpkg-deb.

Usage :
  permux_gpu.py install <racine-du-rootfs>
  permux_gpu.py extract <fichier.deb> <destination> [prefixe-a-retirer]
"""
import gzip
import hashlib
import io
import lzma
import os
import re
import shutil
import sys
import tarfile
import urllib.request

PERMUX_BASE = "https://apt.permux.qd.je"
PERMUX_INDEX = PERMUX_BASE + "/dists/trixie/main/binary-arm64/Packages"
DEBIAN_BASE = "https://deb.debian.org/debian"
DEBIAN_INDEX = DEBIAN_BASE + "/dists/trixie/main/binary-arm64/Packages.xz"
GPU_PACKAGES = ("permux-opengl", "permux-vulkan", "permux-vaapi")
# SONAME -> paquet Debian qui le fournit, si absent de la racine.
RUNTIME_LIBS = {
    "libvulkan.so.1": "libvulkan1",
    "libva.so.2": "libva2",
    "libva-drm.so.2": "libva-drm2",
    "libdisplay-info.so.2": "libdisplay-info2",
}
LIBDIR = "usr/lib/aarch64-linux-gnu"


def _fetch(url, timeout=180):
    req = urllib.request.Request(
        url, headers={"User-Agent": "astra-cm1406/terrain37"})
    with urllib.request.urlopen(req, timeout=timeout) as r:
        return r.read()


def _order(c):
    # dpkg order() : chiffre/fin de chaine -> 0, lettre -> code ASCII,
    # '~' -> -1 (Trie avant tout, meme le vide), autre -> code + 256.
    if not c or c.isdigit():
        return 0
    if c.isalpha():
        return ord(c)
    if c == "~":
        return -1
    return ord(c) + 256


def _verrevcmp(a, b):
    """verrevcmp de dpkg : compare deux composantes de version Debian."""
    i = j = 0
    la, lb = len(a), len(b)
    while i < la or j < lb:
        first_diff = 0
        while ((i < la and not a[i].isdigit())
               or (j < lb and not b[j].isdigit())):
            ca = _order(a[i] if i < la else "")
            cb = _order(b[j] if j < lb else "")
            if ca != cb:
                return -1 if ca < cb else 1
            if i < la:
                i += 1
            if j < lb:
                j += 1
        while i < la and a[i] == "0":
            i += 1
        while j < lb and b[j] == "0":
            j += 1
        while i < la and j < lb and a[i].isdigit() and b[j].isdigit():
            if not first_diff and a[i] != b[j]:
                first_diff = -1 if a[i] < b[j] else 1
            i += 1
            j += 1
        if i < la and a[i].isdigit():
            return 1
        if j < lb and b[j].isdigit():
            return -1
        if first_diff:
            return first_diff
    return 0


def _debver_cmp(a, b):
    """Comparaison de versions Debian completes (epoch:amont-revision)."""
    def split(v):
        epoch = 0
        if ":" in v:
            head, v = v.split(":", 1)
            epoch = int(head) if head.isdigit() else 0
        if "-" in v:
            upstream, revision = v.rsplit("-", 1)
        else:
            upstream, revision = v, ""
        return epoch, upstream, revision

    ea, ua, ra = split(a or "")
    eb, ub, rb = split(b or "")
    if ea != eb:
        return -1 if ea < eb else 1
    c = _verrevcmp(ua, ub)
    return c or _verrevcmp(ra, rb)


def _unescape_filename(name):
    """Desechappe un Filename d'index : le generateur permux echappe
    les '_' en '\\_' (et '|' en '\\|') dans ses stanzas — demandes tels
    quels, les downloads partent en 404 et le SHA256 ne colle plus
    (terrain 37b, corrige le 'SHA256 different' signale sur machine).
    Les index Debian n'echappent rien : sans effet la-bas.
    """
    return re.sub(r"\\(.)", r"\1", name)


def parse_packages(text):
    """Index Packages (texte) -> {paquet: {Filename, SHA256, ...}}.

    Le depot permux liste PLUSIEURS versions par paquet, triees par
    nom de fichier (lexicographique : 0.2.10 avant 0.2.3 !) : on garde
    la stanza de version la plus elevee (comparaison Debian), pas la
    premiere.
    """
    out = {}
    cur = {}

    def flush():
        pkg = cur.get("Package")
        if pkg and cur.get("Filename"):
            old = out.get(pkg)
            if old is None or _debver_cmp(cur.get("Version", ""),
                                           old.get("Version", "")) > 0:
                out[pkg] = dict(cur)

    for line in text.splitlines():
        if not line.strip():
            flush()
            cur = {}
            continue
        if line[0] in " \t":
            continue
        key, _, val = line.partition(":")
        cur[key.strip()] = val.strip()
    flush()
    return out


def _index_text(fetch, url):
    data = fetch(url)
    if url.endswith(".xz"):
        data = lzma.decompress(data)
    elif url.endswith(".gz"):
        data = gzip.decompress(data)
    return data.decode("utf-8", "replace")


def _ar_members(data):
    """Membres d'une archive ar (.deb) : [(nom, octets)]."""
    if not data.startswith(b"!<arch>\n"):
        raise ValueError("archive ar invalide (pas un .deb ?)")
    off = 8
    longnames = b""
    members = []
    while off + 60 <= len(data):
        hdr = data[off:off + 60]
        name = hdr[0:16].decode("utf-8", "replace").strip()
        try:
            size = int(hdr[48:58].decode().strip() or "0")
        except ValueError:
            break
        body = data[off + 60:off + 60 + size]
        if name == "//":
            longnames = body
        elif name.startswith("/") and name[1:].isdigit():
            start = int(name[1:])
            end = longnames.find(b"\n", start)
            name = longnames[start:end].decode("utf-8", "replace").rstrip("/")
        else:
            name = name.rstrip("/")
        members.append((name, body))
        off += 60 + size + (size & 1)
    return members


def _deb_data_tar(data):
    for name, body in _ar_members(data):
        if name.startswith("data.tar"):
            if name.endswith(".xz"):
                return lzma.decompress(body)
            if name.endswith(".gz"):
                return gzip.decompress(body)
            if name.endswith(".zst"):
                try:
                    from compression import zstd
                    return zstd.decompress(body)
                except ImportError as e:
                    raise RuntimeError(
                        "data.tar.zst non supporte par ce python3 "
                        f"({e}) : installer le module zstandard") from e
            return body
    raise ValueError("data.tar introuvable dans le .deb")


def extract_deb(data, dest, strip_prefix=None, include_prefix=None):
    """Extrait le payload d'un .deb (octets) vers le dossier dest.

    strip_prefix : prefixe retire des chemins (extraction partielle
      sous dest, ex. usr/lib/permux/gl/lib du .deb permux-opengl) ;
    include_prefix : ne garde que les membres sous ce prefixe.
    Retourne la liste des chemins relatifs extraits.
    """
    tar_bytes = _deb_data_tar(data)
    done = []
    with tarfile.open(fileobj=io.BytesIO(tar_bytes), mode="r:") as tf:
        for m in tf.getmembers():
            name = m.name
            while name.startswith("./"):
                name = name[2:]
            if include_prefix:
                inc = include_prefix.strip("/")
                if name != inc and not name.startswith(inc + "/"):
                    continue
            if strip_prefix:
                sp = strip_prefix.strip("/")
                if name == sp:
                    continue
                if name.startswith(sp + "/"):
                    name = name[len(sp) + 1:]
            if not name or name == ".":
                continue
            if ".." in name.split("/") or os.path.isabs(name):
                continue
            target = os.path.join(dest, name)
            parent = os.path.dirname(target)
            if parent:
                os.makedirs(parent, exist_ok=True)
            if m.isdir():
                os.makedirs(target, exist_ok=True)
                continue
            if os.path.lexists(target):
                if os.path.isdir(target) and not os.path.islink(target):
                    shutil.rmtree(target)
                else:
                    os.remove(target)
            if m.issym():
                os.symlink(m.linkname, target)
                done.append(name)
                continue
            if m.islnk():
                src = os.path.join(dest, m.linkname.lstrip("./"))
                if os.path.isfile(src):
                    shutil.copyfile(src, target)
                    done.append(name)
                continue
            f = tf.extractfile(m)
            if f is None:
                continue
            with open(target, "wb") as out:
                shutil.copyfileobj(f, out)
            try:
                os.chmod(target, m.mode & 0o777)
            except OSError:
                pass
            done.append(name)
    return done


def _check_sha(data, entry, log):
    want = entry.get("SHA256")
    if want and hashlib.sha256(data).hexdigest() != want:
        log(f"   [warn] SHA256 mismatch pour {entry.get('Filename')} : paquet ignore")
        return False
    return True


def install_gpu(root, fetch=None, log=print):
    """Installe les pilotes GPU permux dans la racine rootfs donnee.

    Retourne la liste des paquets effectivement installes. Leve en cas
    d'echec reseau sur l'index permux (l'appelant decide du repli) ;
    les paquets absents/mauvais sont ignores avec avertissement.
    """
    fetch = fetch or _fetch
    installed = []
    idx = parse_packages(_index_text(fetch, PERMUX_INDEX))
    for pkg in GPU_PACKAGES:
        entry = idx.get(pkg)
        if not entry:
            log(f"   [warn] {pkg} absent de l'index permux : ignore")
            continue
        url = PERMUX_BASE + "/" + _unescape_filename(entry["Filename"]).lstrip("/")
        log(f"== Telechargement {pkg} ({entry['Filename']})...")
        data = fetch(url)
        if not _check_sha(data, entry, log):
            continue
        if pkg == "permux-opengl":
            n = extract_deb(
                data, os.path.join(root, "usr/lib/permux/gl/lib"),
                strip_prefix="usr/lib/permux/gl/lib",
                include_prefix="usr/lib/permux/gl/lib")
        else:
            n = extract_deb(data, root)
        installed.append(pkg)
        log(f"   {pkg} : {len(n)} fichiers extraits")
    # Bibliotheques runtime absentes de la racine (chargeur Vulkan, VA-API).
    missing = sorted({p for s, p in RUNTIME_LIBS.items()
                      if not os.path.exists(os.path.join(root, LIBDIR, s))})
    if missing:
        didx = parse_packages(_index_text(fetch, DEBIAN_INDEX))
        for pkg in missing:
            entry = didx.get(pkg)
            if not entry:
                log(f"   [warn] {pkg} absent de l'index Debian : ignore")
                continue
            url = DEBIAN_BASE + "/" + entry["Filename"].lstrip("/")
            log(f"== Telechargement {pkg} (runtime manquant)...")
            data = fetch(url)
            if not _check_sha(data, entry, log):
                continue
            n = extract_deb(data, root)
            installed.append(pkg)
            log(f"   {pkg} : {len(n)} fichiers extraits")
    if "permux-opengl" in installed:
        confd = os.path.join(root, "etc/ld.so.conf.d")
        os.makedirs(confd, exist_ok=True)
        with open(os.path.join(confd, "00-permux-opengl.conf"), "w") as f:
            f.write("/usr/lib/permux/gl/lib\n")
    return installed


def main(argv=None):
    argv = list(sys.argv[1:] if argv is None else argv)
    if argv[:1] == ["extract"] and len(argv) in (3, 4):
        with open(argv[1], "rb") as f:
            data = f.read()
        strip = argv[3] if len(argv) == 4 else None
        out = extract_deb(data, argv[2], strip_prefix=strip,
                          include_prefix=strip)
        print(f"{len(out)} fichiers extraits vers {argv[2]}")
        return 0
    if argv[:1] == ["install"] and len(argv) == 2:
        done = install_gpu(argv[1])
        print("GPU installee :", ", ".join(done) or "rien (voir avertissements)")
        return 0
    print(__doc__)
    return 2


if __name__ == "__main__":
    raise SystemExit(main())
