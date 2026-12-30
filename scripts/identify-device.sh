#!/bin/bash
# Premiere verification sur le CM1406, avant tout installation :
# carte, noyau ChromeOS, outils presents, flags USB, cles vues.
#   bash scripts/identify-device.sh        (depuis crosh VT2, chronos)
set -u

echo "== astra-cm1406 : identification de l'appareil"
echo "compatible : $(tr '\0' ' ' 2>/dev/null < /proc/device-tree/compatible || echo illisible)"
case "$(tr '\0' ' ' 2>/dev/null < /proc/device-tree/compatible || echo '')" in
  *google,tarkin*) echo "[OK] carte google,tarkin (ASUS CM1406)" ;;
  *) echo "[ATTENTION] pas une carte google,tarkin reconnue" ;;
esac
echo "noyau ChromeOS : $(uname -r)"
echo "modules        : $([[ -d /lib/modules/$(uname -r) ]] && echo presents || echo ABSENTS) (/lib/modules/$(uname -r))"
echo "firmwares      : $([[ -d /lib/firmware ]] && echo presents || echo ABSENTS) (/lib/firmware)"
echo "racine ChromeOS: $(rootdev -s 2>/dev/null) sur $(rootdev -s -d 2>/dev/null)"
echo
echo "outils requis par l'installeur :"
for c in cgpt futility bsdtar mkfs.ext4 blockdev blkid sha256sum curl crossystem rootdev; do
  if command -v "$c" >/dev/null 2>&1; then echo "  [OK] $c"; else echo "  [MANQUANT] $c"; fi
done
echo "cles de signature Developpeur : $([[ -f /usr/share/vboot/devkeys/kernel_data_key.vbprivk ]] && echo presentes || echo ABSENTES)"
echo
echo "flags de demarrage USB :"
for f in dev_boot_external dev_boot_usb dev_boot_signed_only; do
  echo "  $f = $(crossystem "$f" 2>/dev/null || echo '(inconnu de ce firmware)')"
done
echo
echo "disques USB vus par sysfs (candidats pour l'installation) :"
found=0
for d in /sys/block/sd*; do
  [[ -e "$d" ]] || continue
  if [[ "$(readlink -f "$d")" == *"/usb"* ]]; then
    echo "  /dev/$(basename "$d") ($(lsblk -dno SIZE "/dev/$(basename "$d")" 2>/dev/null), $(lsblk -dno MODEL "/dev/$(basename "$d")" 2>/dev/null))"
    found=1
  fi
done
(( found )) || echo "  (aucun — branchez la cle, attendez quelques secondes, reessayez)"
