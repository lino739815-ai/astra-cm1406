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
