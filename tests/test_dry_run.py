#!/usr/bin/env python3
"""Test --dry-run bout-en-bout de install.sh sur ChromeOS factice :
aucune ecriture, le programme affiche doit etre complet."""
import hashlib
import os
import shutil
import subprocess
import tarfile
import tempfile
import unittest

import fake_chromeos

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))


def make_fake_rootfs(tmp):
    path = os.path.join(tmp, "astra-cm1406-rootfs-0.1.0.tar.gz")
    with tarfile.open(path, "w:gz") as tf:
        info = tarfile.TarInfo("./etc/hostname")
        data = b"astra\n"
        info.size = len(data)
        import io
        tf.addfile(info, io.BytesIO(data))
    with open(path, "rb") as fh:
        digest = hashlib.sha256(fh.read()).hexdigest()
    with open(path + ".sha256", "w") as f:
        f.write(f"{digest}  {os.path.basename(path)}\n")
    return path


class TestDryRun(unittest.TestCase):
    def setUp(self):
        self.base = tempfile.mkdtemp(prefix="cm1406-dry.")
        self.addCleanup(shutil.rmtree, self.base, ignore_errors=True)
        fake_chromeos.make_fake_sysfs(self.base, system_on_usb=False)
        self.bindir = fake_chromeos.make_stubs(self.base)
        # Modules/firmware/devkeys factices pour les hooks AC_*
        self.kver = "6.6.147-factice"
        os.makedirs(os.path.join(self.base, "modules", self.kver), exist_ok=True)
        os.makedirs(os.path.join(self.base, "firmware", "mediatek", "mt7925"), exist_ok=True)
        devkeys = os.path.join(self.base, "devkeys")
        os.makedirs(devkeys, exist_ok=True)
        for n in ("kernel.keyblock", "kernel_data_key.vbprivk"):
            open(os.path.join(devkeys, n), "w").close()
        self.rootfs = make_fake_rootfs(self.base)
        self.env = fake_chromeos.bash_env(self.base, self.bindir, {
            "FORCE_BOARD": "1",
            "AC_KVER": self.kver,
            "AC_MODULES_DIR": os.path.join(self.base, "modules", self.kver),
            "AC_FIRMWARE_DIR": os.path.join(self.base, "firmware"),
            "AC_DEVKEYS_DIR": devkeys,
            "AC_STATE_DIR": os.path.join(self.base, "state"),
            "AC_WORK": self.base,
            "AC_MOUNT": os.path.join(self.base, "mnt"),
        })

    def test_install_dry_run(self):
        r = subprocess.run(
            ["bash", os.path.join(REPO, "install.sh"),
             "--dry-run", "--rootfs", self.rootfs],
            capture_output=True, text=True, env=self.env, cwd=REPO,
        )
        out = r.stdout + r.stderr
        self.assertEqual(r.returncode, 0, out[-3000:])
        self.assertIn("DRY RUN", out)
        self.assertIn("programme :", out)
        # Terrain 38 : plus de verification SHA256 dans l'installateur.
        self.assertNotIn("SHA256 verifie", out)
        self.assertIn("rootfs :", out)
        self.assertIn("/dev/sdb", out)
        self.assertIn("re-signer le noyau", out)

    @unittest.skipIf(os.geteuid() == 0, "root dans ce conteneur : le garde-fou ne s'applique pas")
    def test_nonroot_without_dry_run_refused(self):
        r = subprocess.run(
            ["bash", os.path.join(REPO, "install.sh")],
            capture_output=True, text=True, env=self.env, cwd=REPO,
        )
        self.assertNotEqual(r.returncode, 0)
        self.assertIn("sudo bash install.sh", r.stdout + r.stderr)


if __name__ == "__main__":
    unittest.main()
