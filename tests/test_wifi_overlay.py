"""Garde-fou du correctif Wi-Fi MT7925 (bug 0.1.0 : aucun réseau vu).

Les 3 firmwares linux-firmware du MT7925 doivent toujours être
garantis par l'installeur ET par scripts/fix-wifi.sh ; le modules-load
de l'overlay doit charger mt7925e explicitement.
"""
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
BLOBS = [
    "WIFI_MT7925_PATCH_MCU_1_1_hdr.bin",
    "WIFI_RAM_CODE_MT7925_1_1.bin",
    "BT_RAM_CODE_MT7925_1_1_hdr.bin",
]


class TestWifiOverlay(unittest.TestCase):
    def test_modules_load_charges_mt7925e(self):
        conf = ROOT / "hardware/overlay/etc/modules-load.d/astra-cm1406.conf"
        lines = [ln.strip() for ln in conf.read_text().splitlines()]
        self.assertIn("mt7925e", lines)
        self.assertIn("btusb", lines)

    def test_firmwares_garantis_partout(self):
        for rel in ("install/install-usb.sh", "scripts/fix-wifi.sh",
                    "scripts/check-usb.sh"):
            text = (ROOT / rel).read_text()
            for blob in BLOBS:
                self.assertIn(blob, text, msg=f"{blob} absent de {rel}")

    def test_service_rfkill_present(self):
        svc = ROOT / ("hardware/overlay/System/Library/Astra/services/"
                      "cm1406-wifi.service")
        self.assertTrue(svc.exists())
        self.assertIn("wifi-unblock", svc.read_text())


if __name__ == "__main__":
    unittest.main()
