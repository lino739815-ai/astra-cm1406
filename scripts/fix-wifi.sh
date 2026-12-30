#!/bin/bash
# Correctif Wi-Fi MT7925 pour une cle astra-cm1406 DEJA installee.
# A lancer depuis ChromeOS VT2 :  sudo bash scripts/fix-wifi.sh [/dev/sdX]
#
# Symptome corrige (vu sur l'appareil, 1er demarrage) : l'assistant Astra
# reste sur "Recherche de reseaux..." sans aucun reseau. Cause : les
# 3 firmwares linux-firmware du MT7925 manquent dans le rootfs (ChromeOS
# ne les fournit pas sous ces noms ; le port Arch du meme appareil les
# telechargeait deja pour la meme raison). Ce script :
#   1. telecharge les blobs manquants dans /usr/lib/firmware/updates/mediatek/mt7925
#   2. ajoute mt7925e aux modules charges au demarrage (+ btusb)
#   3. installe le service de deblocage rfkill (wifi/bluetooth)
#   4. met a jour l'autodiagnostic cm1406 (rfkill, lsmod, nmcli)
# Puis redemarrez sur la cle : le Wi-Fi doit apparaitre dans l'assistant.
# Aucune reinstallation, aucun re-telechargement du rootfs.
set -uo pipefail

die() { echo "[-] $*" >&2; exit 1; }

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
. "$ROOT_DIR/scripts/lib-chromeos.sh"
OVERLAY="$ROOT_DIR/hardware/overlay"

[[ $EUID -eq 0 ]] || die "Lancez en root (sudo, depuis VT2)."
for c in curl mountpoint findmnt; do
  command -v "$c" >/dev/null 2>&1 || die "Commande manquante : $c"
done

DEV="${1:-}"
if [[ -z "$DEV" ]]; then
  candidates=()
  while IFS= read -r d; do
    ac_is_astra_stick "$d" && candidates+=("$d")
  done < <(ac_usb_disks)
  [[ ${#candidates[@]} -ge 1 ]] || die "Aucune cle astra-cm1406 trouvee. Donnez le peripherique : sudo bash $0 /dev/sdX"
  [[ ${#candidates[@]} -gt 1 ]] && die "Plusieurs cles (${candidates[*]}) : precisez laquelle."
  DEV="${candidates[0]}"
fi
ac_is_safe_usb_disk "$DEV" || die "Refus : $DEV n'est pas une cle USB sure (voir ci-dessus)."
ac_is_astra_stick "$DEV" || die "$DEV n'est pas une cle installee par astra-cm1406 (p1 noyau + p2 ASTRA)."
P2="$(ac_part "$DEV" 2)"
echo "== Correctif Wi-Fi sur la cle $DEV (partition $P2)"

MNT="${AC_MOUNT:-/usr/local/astra-cm1406-root}"
mkdir -p "$MNT"
cleanup() {
  mountpoint -q "$MNT" 2>/dev/null && umount "$MNT" 2>/dev/null || true
  rmdir "$MNT" 2>/dev/null || true
}
trap cleanup EXIT
for p in "$DEV"?*; do
  [[ -b "$p" ]] || continue
  findmnt -rn -S "$p" >/dev/null 2>&1 && umount "$p" 2>/dev/null || true
done
mount "$P2" "$MNT" || die "Impossible de monter $P2 (cle branchee ?ub Files app ouvert ?)."

echo "--- diagnostic avant correctif"
echo "modules mt7925/mt76 dans le rootfs :"
find "$MNT/usr/lib/modules" -iname 'mt7925*' -o -iname 'mt76*' 2>/dev/null | head -n 15 || true
echo "firmwares MT7925 presents :"
find "$MNT/usr/lib/firmware" -path '*mt7925*' -type f 2>/dev/null | head -n 20 || true
echo "modules-load actuel :"
cat "$MNT/etc/modules-load.d/astra-cm1406.conf" 2>/dev/null || echo "(fichier absent)"

# 1. Firmwares MT7925 manquants (noms linux-firmware demandes par le pilote)
FW_URL="https://git.kernel.org/pub/scm/linux/kernel/git/firmware/linux-firmware.git/plain/mediatek/mt7925"
FW_BLOBS=(WIFI_MT7925_PATCH_MCU_1_1_hdr.bin WIFI_RAM_CODE_MT7925_1_1.bin BT_RAM_CODE_MT7925_1_1_hdr.bin)
FW_DIR="$MNT/usr/lib/firmware/updates/mediatek/mt7925"
mkdir -p "$FW_DIR"
for blob in "${FW_BLOBS[@]}"; do
  if [[ -s "$FW_DIR/$blob" || -s "$MNT/usr/lib/firmware/mediatek/mt7925/$blob" ]]; then
    echo "   [ok] $blob deja present"
    continue
  fi
  echo "   telechargement de $blob ..."
  if curl --fail --location --show-error --proto-redir =https --max-time 120 \
       "$FW_URL/$blob" -o "$FW_DIR/$blob.tmp" && [[ -s "$FW_DIR/$blob.tmp" ]]; then
    mv -f "$FW_DIR/$blob.tmp" "$FW_DIR/$blob"
    echo "   [ok] $blob installe"
  else
    rm -f "$FW_DIR/$blob.tmp"
    echo "   [!] $blob indisponible (reseau ?) : le Wi-Fi risque de rester muet. Relancez ce script avec du reseau." >&2
  fi
done

# 2.+3.+4. Overlay a jour (modules, service rfkill, autodiagnostic)
if [[ -d "$OVERLAY" ]]; then
  install -D -m 644 "$OVERLAY/etc/modules-load.d/astra-cm1406.conf" \
    "$MNT/etc/modules-load.d/astra-cm1406.conf"
  install -D -m 644 "$OVERLAY/System/Library/Astra/services/cm1406-wifi.service" \
    "$MNT/System/Library/Astra/services/cm1406-wifi.service"
  install -D -m 755 "$OVERLAY/usr/local/libexec/cm1406/wifi-unblock" \
    "$MNT/usr/local/libexec/cm1406/wifi-unblock"
  install -D -m 755 "$OVERLAY/usr/local/libexec/cm1406/wifi-diag" \
    "$MNT/usr/local/libexec/cm1406/wifi-diag"
  install -D -m 755 "$OVERLAY/etc/NetworkManager/dispatcher.d/01-cm1406-rfkill" \
    "$MNT/etc/NetworkManager/dispatcher.d/01-cm1406-rfkill"
  install -D -m 600 "$OVERLAY/etc/wpa_supplicant/wpa_supplicant.conf" \
    "$MNT/etc/wpa_supplicant/wpa_supplicant.conf"
  install -D -m 755 "$OVERLAY/usr/local/libexec/cm1406/bootcheck" \
    "$MNT/usr/local/libexec/cm1406/bootcheck"
  echo "--- overlay CM1406 a jour (modules-load, rfkill, bootcheck)"
else
  echo "[!] Dossier hardware/overlay introuvable a cote du script : ajout minimal des modules seulement." >&2
  mkdir -p "$MNT/etc/modules-load.d"
  for mod in mt7925e btusb; do
    grep -qx "$mod" "$MNT/etc/modules-load.d/astra-cm1406.conf" 2>/dev/null \
      || echo "$mod" >> "$MNT/etc/modules-load.d/astra-cm1406.conf"
  done
fi
sync
umount "$MNT" || true
rmdir "$MNT" 2>/dev/null || true
trap - EXIT

cat <<EOF
[+] Correctif applique sur $DEV.
Redemarrez sur la cle (eteindre, rallumer, Ctrl+U) : dans l'assistant
Astra, la page reseau doit lister les Wi-Fi a portee.
Si toujours aucun reseau : depuis ChromeOS, lancez
  sudo bash scripts/check-usb.sh
et envoyez la sortie — en particulier la section
/var/log/astra/cm1406.log (elle dira : module charge ? rfkill ?
firmware charge ? wlan0 present ?).
EOF
