#!/bin/bash
# Diagnostic d'une cle astra-cm1406 depuis ChromeOS (apres un demarrage
# rate ou bloque). Monte p2 en lecture seule, verifie le rootfs installe,
# les modules du noyau courant, le couple noyau signe / fstab, et montre
# les journaux Astra du dernier demarrage.
#   sudo bash scripts/check-usb.sh [/dev/sdX]
# Code retour 1 si au moins un [PROBLEM] est trouve.
set -uo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
. "$ROOT_DIR/scripts/lib-chromeos.sh"

PROBLEMS=0
ok() { echo "[OK] $*"; }
problem() { echo "[PROBLEM] $*"; PROBLEMS=$((PROBLEMS + 1)); }
info() { echo "[i] $*"; }

DEV="${1:-}"
if [[ -z "$DEV" ]]; then
  candidates=()
  while IFS= read -r d; do
    ac_is_astra_stick "$d" && candidates+=("$d")
  done < <(ac_usb_disks)
  if [[ ${#candidates[@]} -eq 0 ]]; then
    echo "[-] Aucune cle astra-cm1406 trouvee parmi les disques USB." >&2
    ac_usb_disks | sed 's/^/    USB vu : /' >&2
    exit 1
  fi
  DEV="${candidates[0]}"
  [[ ${#candidates[@]} -gt 1 ]] && info "Plusieurs cles astra-cm1406 : analyse de la premiere ($DEV). Precisez le peripherique pour une autre."
fi

ac_is_astra_stick "$DEV" || problem "$DEV n'a pas la forme d'une cle astra-cm1406 (p1 noyau + racine ASTRA)"
ROOT_IDX="$(ac_astra_root_index "$DEV")"
P1="$(ac_part "$DEV" 1)"; P2="$(ac_part "$DEV" "$ROOT_IDX")"
info "Cle : $DEV"
cgpt show "$DEV" 2>/dev/null || true

# Flags de demarrage USB
for f in $(ac_usb_boot_flags); do
  v="$(crossystem "$f" 2>/dev/null || echo '?')"
  if [[ "$v" == 1 ]]; then ok "$f=1"; else problem "$f=$v (demarrage USB refuse par le firmware) — sudo bash scripts/repair-boot.sh"; fi
done
v="$(crossystem dev_boot_signed_only 2>/dev/null || echo '?')"
[[ "$v" == 0 ]] && ok "dev_boot_signed_only=0" || problem "dev_boot_signed_only=$v (le noyau signe Developpeur sera refuse)"

T="$(mktemp -d /var/tmp/astra-cm1406-check.XXXXXX)"
cleanup_tmp() {
  mountpoint -q "$T/root" 2>/dev/null && umount "$T/root" 2>/dev/null || true
  rm -rf "$T"
}
trap cleanup_tmp EXIT

# Noyau signe sur p1
if futility vbutil_kernel --verify < <(dd if="$P1" bs=1M status=none 2>/dev/null) >/dev/null 2>&1 \
   || { dd if="$P1" of="$T/kern.bin" bs=1M status=none 2>/dev/null && futility vbutil_kernel --verify "$T/kern.bin" >/dev/null 2>&1; }; then
  ok "noyau signe sur p1 verifie par futility"
else
  problem "noyau sur p1 invalide ou illisible — sudo bash scripts/set-cmdline.sh $DEV --normal"
fi

# Racine montee en lecture seule
mkdir -p "$T/root"
if ! mount -o ro,noload "$P2" "$T/root" 2>/dev/null; then
  problem "impossible de monter $P2 en lecture seule"
  echo "== $PROBLEMS probleme(s) trouve(s)"
  exit 1
fi
R="$T/root"

if [[ -f "$R/var/lib/astra-cm1406/installed.txt" ]]; then
  ok "marqueur d'installation present :"
  sed 's/^/      /' "$R/var/lib/astra-cm1406/installed.txt"
else
  problem "pas de marqueur d'installation (var/lib/astra-cm1406/installed.txt) : rootfs incomplet ?"
fi

for f in System/Core/astra-init System/Core/sysboard System/Core/astrad System/Library/Astra/services/astrad.service System/Library/Astra/services/cm1406.service; do
  if [[ -e "$R/$f" ]]; then ok "$f present"; else problem "$f ABSENT du rootfs"; fi
done
# /sbin/init est un lien ABSOLU vers /System/Core/astra-init : -e le
# resoudrait cote ChromeOS (ou il n'existe pas). Tester le lien lui-meme.
if [[ -e "$R/sbin/init" || -L "$R/sbin/init" || -e "$R/usr/sbin/init" || -L "$R/usr/sbin/init" ]]; then
  ok "/sbin/init present (lien vers astra-init)"
else
  problem "/sbin/init ABSENT"
fi

# Modules du noyau ChromeOS courant
kv="$(uname -r)"
if [[ -d "$R/usr/lib/modules/$kv" ]]; then
  ok "modules pour le noyau courant $kv recopies"
else
  have="$(ls "$R/usr/lib/modules" 2>/dev/null | tr '\n' ' ')"
  problem "modules du noyau courant $kv absents (presents : ${have:-aucun}) — apres une mise a jour ChromeOS, refaites la cle : sudo bash install.sh"
fi
if [[ -d "$R/usr/lib/firmware/updates/mediatek" ]]; then
  ok "firmwares ChromeOS recopies (firmware/updates/mediatek)"
else
  problem "firmwares ChromeOS (firmware/updates) introuvables ou incomplets dans le rootfs"
fi
# Les 3 blobs MT7925 que le pilote demande par leur nom linux-firmware :
# absents = pas d'interface Wi-Fi (constat sur l'appareil, correctif 0.1.1).
for blob in WIFI_MT7925_PATCH_MCU_1_1_hdr.bin WIFI_RAM_CODE_MT7925_1_1.bin BT_RAM_CODE_MT7925_1_1_hdr.bin; do
  if find "$R/usr/lib/firmware" -name "$blob" -size +0c 2>/dev/null | grep -q .; then
    ok "firmware MT7925 $blob present"
  else
    problem "firmware MT7925 $blob ABSENT du rootfs — sudo bash scripts/fix-wifi.sh"
  fi
done
if grep -q '^mt7925e' "$R/etc/modules-load.d/astra-cm1406.conf" 2>/dev/null; then
  ok "modules-load charge mt7925e explicitement"
else
  problem "modules-load ne charge pas mt7925e — sudo bash scripts/fix-wifi.sh"
fi
if [[ -x "$R/etc/NetworkManager/dispatcher.d/01-cm1406-rfkill" ]]; then
  ok "hook dispatcher rfkill présent (re-blocages EC tardifs)"
else
  problem "hook dispatcher rfkill absent — sudo bash scripts/fix-wifi.sh"
fi
if grep -qx 'country=FR' "$R/etc/wpa_supplicant/wpa_supplicant.conf" 2>/dev/null; then
  ok "wpa_supplicant : country=FR (domaine reglementaire, sinon scan vide)"
else
  problem "wpa_supplicant sans country=FR : le scan Wi-Fi risque d'etre vide — sudo bash scripts/fix-wifi.sh"
fi
if grep -qx 'wifi.scan-rand-mac-address=no' "$R/etc/NetworkManager/conf.d/zz-cm1406.conf" 2>/dev/null; then
  ok "scan NM sans MAC randomisee (firmware MT7925)"
else
  problem "scan-rand-mac non desactive pour le MT7925 — sudo bash scripts/fix-wifi.sh"
fi
if [[ -x "$R/usr/sbin/iw" ]]; then
  ok "outil iw present (reglage radio a chaud, diagnostic complet)"
else
  problem "outil iw ABSENT du rootfs — sudo bash scripts/fix-wifi.sh (release tools)"
fi
if [[ -f "$R/etc/modprobe.d/blacklist-cm1406.conf" ]]; then
  ok "mode terminal ACTIF : carte Wi-Fi masquee (install de 0 ou terminal-mode.sh) — pas de scan voulu, terminal accessible ; sudo bash scripts/fix-wifi.sh pour demasquer"
fi
if [[ -f "$R/System/Library/Astra/services/wpa-supplicant.service" ]]; then
  ok "service wpa-supplicant present (sans lui NM ne peut pas scanner)"
else
  problem "service wpa-supplicant ABSENT : Wi-Fi impossible (NM unavailable) — sudo bash scripts/fix-wifi.sh"
fi
if grep -q 'ieee80211_regdom=FR' "$R/etc/modprobe.d/cfg80211.conf" 2>/dev/null; then
  ok "modprobe cfg80211 : ieee80211_regdom=FR (domaine des le chargement)"
else
  problem "modprobe cfg80211 sans regdom FR — sudo bash scripts/fix-wifi.sh"
fi

# fstab coherente avec la cle
want_uuid="$(cgpt show -i "$ROOT_IDX" -u "$DEV" 2>/dev/null | tr '[:upper:]' '[:lower:]')"
fstab_uuid="$(awk '$2 == "/" { print $1 }' "$R/etc/fstab" 2>/dev/null | sed 's/^PARTUUID=//' | tr '[:upper:]' '[:lower:]')"
if [[ -n "$want_uuid" && "$fstab_uuid" == "$want_uuid" ]]; then
  ok "fstab : PARTUUID de la racine = celui de p$ROOT_IDX"
else
  problem "fstab incoherent (fstab: ${fstab_uuid:-?} / cle p$ROOT_IDX: ${want_uuid:-?}) — le noyau monterait une autre racine"
fi

# Groupes utilises par les services de l'overlay CM1406
for g in video render audio input wheel; do
  if grep -q "^$g:" "$R/etc/group" 2>/dev/null; then ok "groupe $g present"; else problem "groupe $g absent de /etc/group du rootfs"; fi
done

echo
echo "----- /var/log/astra/cm1406.log (autodiagnostic du dernier demarrage)"
if [[ -f "$R/var/log/astra/cm1406.log" ]]; then
  tail -n 80 "$R/var/log/astra/cm1406.log"
else
  echo "(absent : astra-init n'a peut-etre pas demarre, ou le 1er demarrage n'a pas eu lieu)"
fi
echo
echo "----- journaux Astra recent (init, astrad, sysboard)"
for f in "$R"/var/log/astra/*.log; do
  [[ -f "$f" ]] || continue
  echo "--- $f"
  tail -n 15 "$f"
done
echo
echo "----- fin de /var/log/messages"
tail -n 30 "$R/var/log/messages" 2>/dev/null || echo "(absent)"

echo "== $PROBLEMS probleme(s) trouve(s)"
[[ $PROBLEMS -eq 0 ]]
