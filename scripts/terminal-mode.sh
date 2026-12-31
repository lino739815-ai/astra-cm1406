#!/bin/bash
# Mode terminal : retour a l'etat Wi-Fi d'avant le terrain 8 (a la
# demande expresse de l'utilisateur). A lancer depuis ChromeOS VT2 :
#   sudo bash scripts/terminal-mode.sh [/dev/sdX]
#
# Avant le terrain 8, la cle n'avait PAS de service wpa-supplicant :
# l'assistant ne detectait aucun reseau, ne bloquait pas sur
# "Connexion impossible", et le bureau/terminal etait accessible.
# Terrain 15 (retour terrain) : retirer le supplicant ne suffit pas,
# la carte reste detectee. Ce script MASQUE donc la carte elle-meme :
#   1. service wpa-supplicant supprime (comme avant le terrain 8) ;
#   2. pilote mt7925e blacklisté + retire des modules charges au boot
#      -> plus AUCUNE interface Wi-Fi : la carte n'est pas detectee ;
#   3. wlan declare non gere par NetworkManager (ceinture-bretelles).
# Reversible : relancer fix-wifi.sh (demasque tout). Aucune
# reinstallation de la cle.
set -uo pipefail

die() { echo "[-] $*" >&2; exit 1; }

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
. "$ROOT_DIR/scripts/lib-chromeos.sh"

[[ $EUID -eq 0 ]] || die "Lancez en root (sudo, depuis VT2)."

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
echo "== Mode terminal sur la cle $DEV (partition $P2)"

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
mount "$P2" "$MNT" || die "Impossible de monter $P2 (cle branchee ?)."

SVC="$MNT/System/Library/Astra/services/wpa-supplicant.service"
if [[ -f "$SVC" ]]; then
  rm -f "$SVC"
  echo "--- service wpa-supplicant supprime de la cle (etat pre-terrain 8 restaure)"
else
  echo "--- service wpa-supplicant deja absent de la cle : rien a faire"
fi

# Terrain 15 : masquer la carte Wi-Fi elle-meme (plus d'interface wlan).
mkdir -p "$MNT/etc/modprobe.d"
cat > "$MNT/etc/modprobe.d/blacklist-cm1406.conf" <<'EOF'
# Mode terminal (terrain 15) : carte Wi-Fi MT7925 masquee pour retrouver
# l'acces au terminal. Supprime automatiquement par fix-wifi.sh.
blacklist mt7925e
EOF
MODLOAD="$MNT/etc/modules-load.d/astra-cm1406.conf"
if [[ -f "$MODLOAD" ]]; then
  sed -i '/^mt7925e$/d' "$MODLOAD"
  echo "--- mt7925e retire des modules charges au demarrage"
fi
mkdir -p "$MNT/etc/NetworkManager/conf.d"
cat > "$MNT/etc/NetworkManager/conf.d/zz-cm1406-terminal.conf" <<'EOF'
# Mode terminal (terrain 15) : Wi-Fi non gere par NetworkManager.
# Supprime automatiquement par fix-wifi.sh.
[keyfile]
unmanaged-devices=interface-name:wlan*,interface-name:wl*
EOF
echo "--- carte Wi-Fi masquee (pilote blacklisté, NM en ignore l'interface)"
sync
umount "$MNT" || true
rmdir "$MNT" 2>/dev/null || true
trap - EXIT

cat <<EOF
[+] Mode terminal actif sur $DEV.
Redemarrez sur la cle (eteindre, rallumer, Ctrl+U) : la carte Wi-Fi
ne sera PAS detectee du tout (plus d'interface wlan), l'assistant ne
proposera aucun reseau et ne bloquera plus, et le bureau/terminal
sera accessible.
Depuis ce terminal, vous pouvez lancer les diagnostics et la
connexion facon Arch :
  sudo -i
  /usr/local/libexec/cm1406/wifi-diag
  /usr/local/libexec/cm1406/cm1406-wifi-connect --bare "KAMS"
Pour ANNULER (revenir a l'etat actuel : scan + terrains 8 a 13) :
depuis ChromeOS, relancez simplement :  sudo bash scripts/fix-wifi.sh
EOF
