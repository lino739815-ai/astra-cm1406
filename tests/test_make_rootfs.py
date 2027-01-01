#!/usr/bin/env python3
"""Tests du builder tools/make-rootfs.py sur un rootfs factice minimal."""
import io
import os
import shutil
import struct
import subprocess
import sys
import tarfile
import tempfile
import unittest

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
BUILDER = os.path.join(REPO, "tools", "make-rootfs.py")
sys.path.insert(0, os.path.join(REPO, "tools"))


def write(path, data, mode=None):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "wb") as f:
        f.write(data if isinstance(data, bytes) else data.encode())
    if mode is not None:
        os.chmod(path, mode)


def elf_arm64():
    head = bytearray(64)
    head[:4] = b"\x7fELF"
    head[4] = 2  # 64 bits
    head[5] = 1  # little-endian
    struct.pack_into("<H", head, 18, 183)  # EM_AARCH64
    return bytes(head)


def make_fixture(root, human=False):
    for name in ("astra-init", "astrad", "astra-update"):
        write(os.path.join(root, f"System/Core/{name}"), "#!/bin/sh\nexit 0\n", 0o755)
    write(os.path.join(root, "System/Core/sysboard"), elf_arm64(), 0o755)
    for svc in ("astrad", "network", "elogind", "dbus"):
        write(os.path.join(root, f"System/Library/Astra/services/{svc}.service"), "[Service]\n")
    os.makedirs(os.path.join(root, "usr/sbin"), exist_ok=True)
    os.symlink("/System/Core/astra-init", os.path.join(root, "usr/sbin/init"))
    os.symlink("usr/sbin", os.path.join(root, "sbin"))
    # Noyau Debian a retirer
    write(os.path.join(root, "usr/lib/modules/6.1.0-factice/kernel/x.ko"), "module")
    write(os.path.join(root, "boot/vmlinuz-6.1.0-factice"), "noyau")
    write(os.path.join(root, "boot/initrd.img-6.1.0-factice"), "initrd")
    write(os.path.join(root, "boot/config-6.1.0-factice"), "config")
    # Base Debian minimale
    passwd = "root:x:0:0:root:/root:/bin/bash\n"
    if human:
        passwd += "ada:x:1000:1000:Ada:/home/ada:/bin/bash\n"
    write(os.path.join(root, "etc/passwd"), passwd)
    write(os.path.join(root, "etc/shadow"), "root:!:20000:0:99999:7:::\n")
    write(os.path.join(root, "etc/group"), "root:x:0:\nvideo:x:44:\nrender:x:991:\naudio:x:29:\ninput:x:42:\nwheel:x:980:\n")
    write(os.path.join(root, "etc/machine-id"), "0123456789abcdef0123456789abcdef\n")
    write(os.path.join(root, "etc/hostname"), "astra\n")
    write(os.path.join(root, "etc/resolv.conf"), "nameserver 127.0.0.1\n")
    write(os.path.join(root, "etc/ssh/ssh_host_rsa_key"), "cle factice")
    write(os.path.join(root, "usr/lib/os-release"), 'NAME="astraOS"\nVERSION_ID="27.1.2"\n')


def run_builder(*args):
    return subprocess.run(
        [sys.executable, BUILDER, *args],
        capture_output=True, text=True, cwd=REPO,
    )


class TestMakeRootfs(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="cm1406-test.")
        self.addCleanup(shutil.rmtree, self.tmp, ignore_errors=True)
        self.fixture = os.path.join(self.tmp, "fixture")
        make_fixture(self.fixture)
        self.out = os.path.join(self.tmp, "astra-cm1406-rootfs-9.9.tar.gz")

    def test_transform_and_pack(self):
        r = run_builder("--rootfs-dir", self.fixture, "--out", self.out, "--version", "9.9")
        self.assertEqual(r.returncode, 0, r.stderr[-2000:])
        self.assertTrue(os.path.exists(self.out + ".sha256"))
        names = []
        infos = {}
        with tarfile.open(self.out) as tf:
            for m in tf.getmembers():
                names.append(m.name)
                infos[m.name] = m
            # machine-id vide
            mid = tf.extractfile("./etc/machine-id").read()
            self.assertEqual(mid, b"")
            # version du port injectee
            ver = tf.extractfile("./etc/astra-cm1406/port-version").read().decode().strip()
            self.assertEqual(ver, "9.9")
        joined = "\n".join(names)
        self.assertIn("usr/lib/modules/README-cm1406.txt", joined)
        self.assertNotIn("6.1.0-factice", joined)
        self.assertNotIn("vmlinuz", joined)
        self.assertNotIn("initrd.img", joined)
        self.assertIn("System/Library/Astra/services/cm1406.service", joined)
        self.assertIn("usr/share/alsa/ucm2/mt8189_rt5650/HiFi.conf", joined)
        self.assertIn("etc/modules-load.d/astra-cm1406.conf", joined)
        self.assertTrue(infos["./etc/resolv.conf"].issym(), "resolv.conf doit etre un lien NM")
        self.assertTrue(infos["./usr/local/libexec/cm1406/bootcheck"].mode & 0o111)

    def test_embed_extras_integre_iw_et_firmwares(self):
        import importlib.util
        spec = importlib.util.spec_from_file_location("make_rootfs", BUILDER)
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)
        buf = io.BytesIO()
        with tarfile.open(fileobj=buf, mode="w:gz") as tf:
            for name, data in (("usr/sbin/iw", b"IW"),
                               ("usr/lib/aarch64-linux-gnu/libnl-genl-3.so.200", b"L1"),
                               ("usr/lib/aarch64-linux-gnu/libnl-3.so.200", b"L2")):
                info = tarfile.TarInfo(name)
                info.size = len(data)
                tf.addfile(info, io.BytesIO(data))
        tools_tar = buf.getvalue()

        def fake_fetch(url):
            if "astra-cm1406-tools" in url:
                return tools_tar
            return b"BLOB:" + url.encode()

        root = tempfile.mkdtemp()
        self.addCleanup(lambda: shutil.rmtree(root, ignore_errors=True))
        mod.embed_extras(root, "0.1.0", fetch=fake_fetch)
        with open(os.path.join(root, "usr", "sbin", "iw"), "rb") as f:
            self.assertEqual(f.read(), b"IW")
        for sub in ("updates", ""):
            blob = os.path.join(root, "usr/lib/firmware", sub,
                                "mediatek/mt7925/WIFI_RAM_CODE_MT7925_1_1.bin")
            self.assertTrue(os.path.exists(blob), blob)

    def test_embed_gpu_permux_deb_synthetic(self):
        # Terrain 37 : tools/permux_gpu.py telecharge les .deb permux
        # (index APT, sans verification SHA depuis le terrain 38) et
        # les extrait dans la racine : OpenGL
        # cote a cote sous /usr/lib/permux/gl/lib (symlinks preserves),
        # Vulkan/VAAPI a leur place systeme, ld.so.conf.d ecrit.
        import hashlib
        import lzma

        import permux_gpu

        def ar_member(name, data):
            hdr = f"{name:<16}{0:<12}{0:<6}{0:<6}{0o100644:<8}{len(data):<10}`\n".encode()
            assert len(hdr) == 60
            return hdr + data + (b"\n" if len(data) % 2 else b"")

        def make_deb(files):
            tarbuf = io.BytesIO()
            with tarfile.open(fileobj=tarbuf, mode="w") as tf:
                for path, data in files:
                    if isinstance(data, str):  # lien symbolique -> cible
                        ti = tarfile.TarInfo(path)
                        ti.type = tarfile.SYMTYPE
                        ti.linkname = data
                        ti.mode = 0o777
                        tf.addfile(ti)
                    else:
                        ti = tarfile.TarInfo(path)
                        ti.size = len(data)
                        ti.mode = 0o644
                        tf.addfile(ti, io.BytesIO(data))
            payload = lzma.compress(tarbuf.getvalue())
            return (b"!<arch>\n" + ar_member("debian-binary", b"2.0\n")
                    + ar_member("data.tar.xz", payload))

        debs = {
            "permux-opengl": make_deb([
                ("usr/lib/permux/gl/lib/libEGL_mesa.so.0", b"EGL"),
                ("usr/lib/permux/gl/lib/libEGL.so.1", "libEGL_mesa.so.0")]),
            "permux-vulkan": make_deb([
                ("usr/lib/aarch64-linux-gnu/libvulkan_permux_g57.so", b"VK"),
                ("usr/share/vulkan/icd.d/permux_g57_icd.json", b"{}")]),
            "permux-vaapi": make_deb([
                ("usr/local/lib/va/v4l2_request_drv_video.so", b"VA"),
                ("usr/lib/firmware/updates/mediatek/mt8189/scp.img", b"SCP")]),
        }
        # Index facon depot permux reel (terrain 37b) : DEUX stanzas par
        # paquet (l'ancienne version d'abord — tri lexicographique des
        # noms de fichiers) et Filename echappes (\_). Le code doit
        # prendre la version la plus elevee et desembrasser le nom,
        # sinon le serveur renvoie une erreur et le SHA256 diverge.
        index = ""
        for pkg, blob in debs.items():
            index += (f"Package: {pkg}\nVersion: 0\n"
                      f"Filename: pool/main/{pkg}\\_0\\_arm64.deb\n"
                      f"SHA256: {'0' * 64}\n\n")
            index += (f"Package: {pkg}\nVersion: 1\n"
                      f"Filename: pool/main/{pkg}\\_1\\_arm64.deb\n"
                      f"SHA256: {hashlib.sha256(blob).hexdigest()}\n\n")

        def fake_fetch(url):
            if url == permux_gpu.PERMUX_INDEX:
                return index.encode()
            if "\\" in url:
                raise AssertionError(f"backslash non desechappe dans {url}")
            for pkg, blob in debs.items():
                if url.endswith(f"{pkg}_1_arm64.deb"):
                    return blob
            raise AssertionError(url)

        root = tempfile.mkdtemp()
        self.addCleanup(lambda: shutil.rmtree(root, ignore_errors=True))
        # Runtimes deja presents : pas de telechargement Debian attendu.
        for soname in permux_gpu.RUNTIME_LIBS:
            write(os.path.join(root, "usr/lib/aarch64-linux-gnu", soname), b"RT")
        done = permux_gpu.install_gpu(root, fetch=fake_fetch,
                                      log=lambda *a: None)
        self.assertEqual(done, ["permux-opengl", "permux-vulkan", "permux-vaapi"])
        egl = os.path.join(root, "usr/lib/permux/gl/lib/libEGL_mesa.so.0")
        self.assertTrue(os.path.exists(egl))
        with open(os.path.join(root, "usr/lib/permux/gl/lib/libEGL.so.1"), "rb") as f:
            self.assertEqual(f.read(), b"EGL")  # symlink suivi
        self.assertTrue(os.path.exists(os.path.join(
            root, "usr/lib/firmware/updates/mediatek/mt8189/scp.img")))
        self.assertTrue(os.path.exists(os.path.join(
            root, "usr/share/vulkan/icd.d/permux_g57_icd.json")))
        with open(os.path.join(root, "etc/ld.so.conf.d/00-permux-opengl.conf")) as f:
            self.assertIn("/usr/lib/permux/gl/lib", f.read())

    def test_debver_cmp_permux_versions(self):
        # Terrain 37b : le depot permux trie ses stanzas par nom de
        # fichier (0.2.10 avant 0.2.3/0.2.9 lexicographiquement) —
        # la comparaison doit etre celle de dpkg, pas strcoll.
        import permux_gpu

        cmp = permux_gpu._debver_cmp
        self.assertLess(cmp("0.2.9", "0.2.10"), 0)
        self.assertLess(cmp("0.2.15", "0.2.16"), 0)
        self.assertLess(cmp("0.2.6", "0.2.13"), 0)
        self.assertGreater(cmp("0.2.10", "0.2.3"), 0)
        self.assertEqual(cmp("1.0", "1.0"), 0)
        self.assertLess(cmp("1.0~rc1", "1.0"), 0)       # '~' trie avant tout
        self.assertLess(cmp("1.0", "1.0-1"), 0)         # revision absente < "1"
        self.assertGreater(cmp("1:0.1", "9.9"), 0)      # epoch d'abord
        self.assertEqual(permux_gpu._unescape_filename(
            r"pool/main/permux-opengl\_0.2.16\_arm64.deb"),
            "pool/main/permux-opengl_0.2.16_arm64.deb")

    def test_human_user_rejected(self):
        shutil.rmtree(self.fixture, ignore_errors=True)
        make_fixture(self.fixture, human=True)
        r = run_builder("--rootfs-dir", self.fixture, "--out", self.out, "--version", "9.9")
        self.assertNotEqual(r.returncode, 0)
        self.assertIn("humain", r.stderr + r.stdout)

    def test_squashfs_roundtrip(self):
        mksq = shutil.which("mksquashfs")
        if not mksq:
            self.skipTest("mksquashfs absent (installe squashfs-tools en CI)")
        sqfs = os.path.join(self.tmp, "root.sqfs")
        # NB : ni -no-progress ni -quiet n'existent pour mksquashfs (ce sont
        # des options d'unsquashfs) : la moindre option inconnue lui fait
        # imprimer sa syntaxe et sortir en erreur.
        r = subprocess.run([mksq, self.fixture, sqfs],
                           capture_output=True, text=True)
        self.assertEqual(r.returncode, 0, r.stderr)
        # Sans --no-sudo : comme en usage reel sur un PC, le builder passe
        # par sudo pour unsquashfs quand il n'est pas root (CI incluse).
        r = run_builder("--squashfs", sqfs, "--out", self.out, "--version", "9.9")
        self.assertEqual(r.returncode, 0, (r.stderr + r.stdout)[-2000:])


# --------------------------------------------------------------------------
# Lecteur ISO9660 integre : ISO minimale fabriquee a la main
# --------------------------------------------------------------------------

def iso_record(name_bytes, extent, size, flags):
    name_len = len(name_bytes)
    length = 33 + name_len + (1 if name_len % 2 else 0)
    rec = bytearray(length)
    rec[0] = length
    struct.pack_into("<I", rec, 2, extent)
    struct.pack_into("<I", rec, 10, size)
    rec[25] = flags
    rec[32] = name_len
    rec[33:33 + name_len] = name_bytes
    return bytes(rec)


def make_iso(path, file_content):
    img = bytearray(2048 * 24)
    # Descripteur primaire en secteur 16, record racine en +156
    img[16 * 2048] = 1
    img[16 * 2048 + 1:16 * 2048 + 6] = b"CD001"
    rootrec = iso_record(b"\x00", 20, 2048, 2)
    img[16 * 2048 + 156:16 * 2048 + 156 + len(rootrec)] = rootrec
    # Annuaire racine (secteur 20) : un sous-repertoire ASTRA (secteur 21)
    d = iso_record(b"ASTRA", 21, 2048, 2)
    img[20 * 2048:20 * 2048 + len(d)] = d
    # Annuaire ASTRA (secteur 21) : ROOT.SQFS en secteur 22
    d = iso_record(b"ROOT.SQFS;1", 22, len(file_content), 0)
    img[21 * 2048:21 * 2048 + len(d)] = d
    img[22 * 2048:22 * 2048 + len(file_content)] = file_content
    with open(path, "wb") as f:
        f.write(bytes(img))


class TestIsoReader(unittest.TestCase):
    def test_extract(self):
        import importlib.util

        spec = importlib.util.spec_from_file_location("make_rootfs", BUILDER)
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)
        tmp = tempfile.mkdtemp(prefix="cm1406-iso.")
        self.addCleanup(shutil.rmtree, tmp, ignore_errors=True)
        iso = os.path.join(tmp, "factice.iso")
        content = b"hsqs" + bytes(range(256)) * 10
        make_iso(iso, content)
        out = os.path.join(tmp, "root.sqfs")
        mod.iso_extract_file(iso, "astra/root.sqfs", out)
        with open(out, "rb") as f:
            self.assertEqual(f.read(), content)


if __name__ == "__main__":
    unittest.main()
