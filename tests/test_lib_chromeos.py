#!/usr/bin/env python3
"""Tests de scripts/lib-chromeos.sh sur un ChromeOS factice (voir fake_chromeos.py)."""
import os
import shutil
import subprocess
import tempfile
import unittest

import fake_chromeos

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
LIB = os.path.join(REPO, "scripts", "lib-chromeos.sh")


class TestLibChromeos(unittest.TestCase):
    def setUp(self):
        self.base = tempfile.mkdtemp(prefix="cm1406-lib.")
        self.addCleanup(shutil.rmtree, self.base, ignore_errors=True)
        fake_chromeos.make_fake_sysfs(self.base, system_on_usb=False)
        self.bindir = fake_chromeos.make_stubs(self.base)
        self.env = fake_chromeos.bash_env(self.base, self.bindir)

    def run_lib(self, snippet, env_extra=None):
        env = dict(self.env)
        if env_extra:
            env.update(env_extra)
        return subprocess.run(
            ["bash", "-c", f'. "{LIB}"; {snippet}'],
            capture_output=True, text=True, env=env,
        )

    def test_part_naming(self):
        r = self.run_lib('ac_part /dev/sdb 2; ac_part /dev/mmcblk0 2')
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(r.stdout.split(), ["/dev/sdb2", "/dev/mmcblk0p2"])

    def test_usb_disks_lists_only_usb(self):
        r = self.run_lib('ac_usb_disks')
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(r.stdout.split(), ["/dev/sdb"])

    def test_safe_usb_disk_accepted(self):
        # AC_ALLOW_REGULAR_FILE : /dev/sdb n'existe pas comme peripherique
        # bloc dans le conteneur de test ; sysfs factice fait foi.
        r = self.run_lib('ac_is_safe_usb_disk /dev/sdb', {"AC_ALLOW_REGULAR_FILE": "1"})
        self.assertEqual(r.returncode, 0, r.stderr + r.stdout)

    def test_internal_disks_refused(self):
        for dev in ("/dev/sda", "/dev/mmcblk0"):
            r = self.run_lib(f'ac_is_safe_usb_disk {dev}', {"AC_ALLOW_REGULAR_FILE": "1"})
            self.assertNotEqual(r.returncode, 0, dev)

    def test_disk_hosting_system_refused(self):
        base2 = tempfile.mkdtemp(prefix="cm1406-lib2.")
        self.addCleanup(shutil.rmtree, base2, ignore_errors=True)
        fake_chromeos.make_fake_sysfs(base2, system_on_usb=True)
        env = fake_chromeos.bash_env(base2, self.bindir)
        r = subprocess.run(
            ["bash", "-c", f'. "{LIB}"; ac_is_safe_usb_disk /dev/sdb'],
            capture_output=True, text=True, env=env,
        )
        self.assertNotEqual(r.returncode, 0)

    def test_enable_usb_boot(self):
        r = self.run_lib(
            'ac_enable_usb_boot && crossystem dev_boot_signed_only && crossystem dev_boot_external')
        self.assertEqual(r.returncode, 0, r.stderr + r.stdout)
        self.assertEqual(r.stdout.split(), ["0", "1"])

    def test_is_astra_stick(self):
        r = self.run_lib('ac_is_astra_stick /dev/sdb')
        self.assertEqual(r.returncode, 0, r.stderr)
        r = self.run_lib('ac_is_astra_stick /dev/sdb', {"CGPT_P2_LABEL": "AUTRE"})
        self.assertNotEqual(r.returncode, 0)


if __name__ == "__main__":
    unittest.main()
