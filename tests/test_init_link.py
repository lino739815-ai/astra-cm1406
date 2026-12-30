#!/usr/bin/env python3
"""Regression : /sbin/init du rootfs Astra est un lien ABSOLU vers
/System/Core/astra-init. Depuis ChromeOS, `test -e $MNT/sbin/init` suit
ce lien jusqu'a la racine de l'hote (ou la cible n'existe pas) et declare
a tort le rootfs anormal — bug vu sur l'appareil le 2026-12-30.
L'installeur doit tester le lien lui-meme (-L), pas sa cible cote hote."""
import os
import re
import shutil
import subprocess
import tempfile
import unittest

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
INSTALL_USB = os.path.join(REPO, "install", "install-usb.sh")


def extract_function(path, name):
    with open(path) as f:
        text = f.read()
    pattern = "^" + re.escape(name) + r"\(\) \{.*?^\}\n"
    m = re.search(pattern, text, re.M | re.S)
    if not m:
        raise AssertionError(f"fonction {name} introuvable dans {path}")
    return m.group(0)


class TestInitLink(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="cm1406-initlink.")
        self.addCleanup(shutil.rmtree, self.tmp, ignore_errors=True)
        self.root = os.path.join(self.tmp, "rootfs")
        # Arborescence comme le rootfs Astra reel :
        #   sbin -> usr/sbin ; usr/sbin/init -> /System/Core/astra-init (absolu)
        os.makedirs(os.path.join(self.root, "usr/sbin"))
        os.makedirs(os.path.join(self.root, "System/Core"))
        with open(os.path.join(self.root, "System/Core/astra-init"), "w") as f:
            f.write("#!/bin/sh\n")
        os.chmod(os.path.join(self.root, "System/Core/astra-init"), 0o755)
        os.symlink("/System/Core/astra-init",
                   os.path.join(self.root, "usr/sbin/init"))
        os.symlink("usr/sbin", os.path.join(self.root, "sbin"))
        self.fn = extract_function(INSTALL_USB, "rootfs_init_present")

    def run_fn(self, root):
        script = self.fn + f'\nrootfs_init_present "{root}"\n'
        return subprocess.run(["bash", "-c", script],
                              capture_output=True, text=True)

    def test_absolute_symlink_not_flagged_missing(self):
        # Le piege : -e classique echoue cote hote (cible absolue absente)...
        r = subprocess.run(["bash", "-c", f'test -e "{self.root}/sbin/init"'],
                           capture_output=True, text=True)
        self.assertNotEqual(r.returncode, 0,
                            "test -e devrait echouer : preuve que le piege existe")
        # ...mais la fonction de l'installeur doit accepter le rootfs.
        r = self.run_fn(self.root)
        self.assertEqual(r.returncode, 0, r.stderr)

    def test_missing_init_detected(self):
        os.unlink(os.path.join(self.root, "usr/sbin/init"))
        r = self.run_fn(self.root)
        self.assertNotEqual(r.returncode, 0)


if __name__ == "__main__":
    unittest.main()
