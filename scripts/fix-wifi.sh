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
  if curl --fail --location --show-error --progress-bar --proto-redir =https --max-time 120 \
       "$FW_URL/$blob" -o "$FW_DIR/$blob.tmp" && [[ -s "$FW_DIR/$blob.tmp" ]]; then
    mv -f "$FW_DIR/$blob.tmp" "$FW_DIR/$blob"
    echo "   [ok] $blob installe"
  else
    rm -f "$FW_DIR/$blob.tmp"
    echo "   [!] $blob indisponible (reseau ?) : le Wi-Fi risque de rester muet. Relancez ce script avec du reseau." >&2
  fi
done

# Outil iw : absent de l'ISO Astra (constat terrain). Fourni via la
# release "tools-vX.Y.Z" du depot (archive .tar.gz autonome, workflow
# build-tools) : extraction au simple tar, aucun parseur .deb sur le
# Chromebook. Echec = avertissement seulement : country=FR (overlay)
# reste le mecanisme principal du pays reglementaire.
TOOLS_VERSION="0.1.0"
TOOLS_URL="https://github.com/lino739815-ai/astra-cm1406/releases/download/tools-v${TOOLS_VERSION}/astra-cm1406-tools-${TOOLS_VERSION}.tar.gz"
provision_iw() { # racine du rootfs assemblee
  local mnt="$1" tmp iwbin libdir
  if [[ -x "$mnt/usr/sbin/iw" ]]; then
    echo "   [ok] iw deja present dans le rootfs"
    return 0
  fi
  tmp="$(mktemp -d)" || return 0
  echo "   recuperation des outils astra-cm1406 (iw, absent de l'ISO)..."
  if ! curl --fail --location --progress-bar --max-time 120 "$TOOLS_URL" -o "$tmp/tools.tar.gz"; then
    echo "   [!] telechargement des outils echoue (reseau ? release tools-v${TOOLS_VERSION} absente ?) : iw non installe, country=FR reste actif." >&2
    rm -rf "$tmp"; return 0
  fi
  mkdir -p "$tmp/x"
  if ! tar -xzf "$tmp/tools.tar.gz" -C "$tmp/x" 2>/dev/null; then
    echo "   [!] archive outils illisible : iw non installe." >&2
    rm -rf "$tmp"; return 0
  fi
  iwbin="$tmp/x/usr/sbin/iw"
  libdir="$tmp/x/usr/lib/aarch64-linux-gnu"
  if [[ ! -x "$iwbin" || ! -e "$libdir/libnl-genl-3.so.200" ]]; then
    echo "   [!] contenu de l'archive outils inattendu : iw non installe." >&2
    rm -rf "$tmp"; return 0
  fi
  if ! LD_LIBRARY_PATH="$libdir" "$iwbin" --version >/dev/null 2>&1; then
    echo "   [!] iw de l'archive outils ne demarre pas sur cet appareil : non installe." >&2
    rm -rf "$tmp"; return 0
  fi
  if ! install -D -m 755 "$iwbin" "$mnt/usr/sbin/iw"; then
    echo "   [!] copie de iw dans le rootfs echouee." >&2
    rm -rf "$tmp"; return 0
  fi
  mkdir -p "$mnt/usr/lib/aarch64-linux-gnu"
  cp -a "$libdir"/libnl-genl-3.so.200* "$mnt/usr/lib/aarch64-linux-gnu/" 2>/dev/null || true
  cp -a "$libdir"/libnl-3.so.200* "$mnt/usr/lib/aarch64-linux-gnu/" 2>/dev/null || true
  echo "   [ok] iw installe dans le rootfs (iw reg set FR a chaud + diagnostic complet)"
  rm -rf "$tmp"
  return 0
}
# Determinisme firmware MT7925 : les copies ChromeOS (machine de reference
# fonctionnelle) ecrasent celles de l'ISO aux deux emplacements possibles.
if [[ -d /lib/firmware/mediatek/mt7925 ]]; then
  mkdir -p "$MNT/usr/lib/firmware/mediatek/mt7925" "$FW_DIR"
  cp -a /lib/firmware/mediatek/mt7925/. "$MNT/usr/lib/firmware/mediatek/mt7925/"
  cp -a /lib/firmware/mediatek/mt7925/. "$FW_DIR/"
  echo "--- firmwares MT7925 ChromeOS recopies (priorite sur ceux de l'ISO)"
fi
# Terrain 13 (recette Arch) : le port fonctionnel copie TOUT /lib/firmware
# de ChromeOS, dont regulatory.db (lu par cfg80211 pour les regles FR).
# On recopie au minimum regulatory.db aux deux emplacements possibles.
if [[ -s /lib/firmware/regulatory.db ]]; then
  mkdir -p "$MNT/usr/lib/firmware/updates"
  cp -a /lib/firmware/regulatory.db "$MNT/usr/lib/firmware/regulatory.db"
  cp -a /lib/firmware/regulatory.db "$MNT/usr/lib/firmware/updates/regulatory.db"
  echo "--- regulatory.db ChromeOS recopie (regles FR pour cfg80211)"
fi
provision_iw "$MNT"

# 2.+3.+4. Overlay a jour (modules, service rfkill, autodiagnostic)
if [[ -d "$OVERLAY" ]]; then
  install -D -m 644 "$OVERLAY/etc/modules-load.d/astra-cm1406.conf" \
    "$MNT/etc/modules-load.d/astra-cm1406.conf"
  install -D -m 644 "$OVERLAY/System/Library/Astra/services/cm1406-wifi.service" \
    "$MNT/System/Library/Astra/services/cm1406-wifi.service"
  install -D -m 644 "$OVERLAY/System/Library/Astra/services/wpa-supplicant.service" \
    "$MNT/System/Library/Astra/services/wpa-supplicant.service"
  install -D -m 755 "$OVERLAY/usr/local/libexec/cm1406/wifi-unblock" \
    "$MNT/usr/local/libexec/cm1406/wifi-unblock"
  install -D -m 755 "$OVERLAY/usr/local/libexec/cm1406/wifi-diag" \
    "$MNT/usr/local/libexec/cm1406/wifi-diag"
  install -D -m 755 "$OVERLAY/usr/local/libexec/cm1406/cm1406-wifi-connect" \
    "$MNT/usr/local/libexec/cm1406/cm1406-wifi-connect"
  install -D -m 755 "$OVERLAY/usr/local/libexec/cm1406/cm1406-wifi-unmask" \
    "$MNT/usr/local/libexec/cm1406/cm1406-wifi-unmask"
  install -D -m 755 "$OVERLAY/etc/NetworkManager/dispatcher.d/01-cm1406-rfkill" \
    "$MNT/etc/NetworkManager/dispatcher.d/01-cm1406-rfkill"
  install -D -m 600 "$OVERLAY/etc/wpa_supplicant/wpa_supplicant.conf" \
    "$MNT/etc/wpa_supplicant/wpa_supplicant.conf"
  install -D -m 644 "$OVERLAY/etc/NetworkManager/conf.d/zz-cm1406.conf" \
    "$MNT/etc/NetworkManager/conf.d/zz-cm1406.conf"
  # Terrain 12 : les profils Wi-Fi crees AVANT les defauts globaux
  # (terrain 11 : PMF/FILS off, bande bg, MLO off) peuvent avoir fige
  # d'anciennes valeurs dans leur keyfile. On les supprime : ils seront
  # recrees par l'assistant avec les defauts actuels au prochain essai.
  # (Le mot de passe du reseau devra etre retape une fois.)
  rm -f "$MNT"/etc/NetworkManager/system-connections/*.nmconnection
  echo "--- anciens profils Wi-Fi NM supprimes (ils seront recrees aux defauts terrain 11)"
  install -D -m 644 "$OVERLAY/etc/modprobe.d/cfg80211.conf" \
    "$MNT/etc/modprobe.d/cfg80211.conf"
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
# Terrain 15 : sortie du mode terminal (demasquage de la carte) si active.
if [[ -f "$MNT/etc/modprobe.d/blacklist-cm1406.conf" ]]; then
  rm -f "$MNT/etc/modprobe.d/blacklist-cm1406.conf"
  echo "--- mode terminal desactive (blacklist mt7925e retiree, carte demasquee)"
fi
rm -f "$MNT/etc/NetworkManager/conf.d/zz-cm1406-terminal.conf" 2>/dev/null || true
sync
# Verification lisible par l'utilisateur AVANT demontage (sortie finale).
V_IW=$([[ -x "$MNT/usr/sbin/iw" ]] && echo PRESENT || echo ABSENT)
V_SUP=$([[ -f "$MNT/System/Library/Astra/services/wpa-supplicant.service" ]] && echo PRESENT || echo ABSENT)
V_CTRY=$(grep -m1 '^country=' "$MNT/etc/wpa_supplicant/wpa_supplicant.conf" 2>/dev/null || echo "country absent")
umount "$MNT" || true
rmdir "$MNT" 2>/dev/null || true
trap - EXIT

cat <<EOF
[+] Correctif applique sur $DEV.
Verification sur la cle : iw=$V_IW | service wpa-supplicant=$V_SUP | $V_CTRY
(ATTENTION si un element est ABSENT : recopiez-moi la sortie complete ci-dessus.)
Redemarrez sur la cle (eteindre, rallumer, Ctrl+U) : dans l'assistant
Astra, la page reseau doit lister les Wi-Fi a portee, et la connexion
doit passer (les anciens profils Wi-Fi ont ete supprimes : re-tapez le
mot de passe du reseau une fois). Controle rapide apres demarrage
(terminal Astra, sudo -i) :
  iw reg get | head -3     (doit afficher country FR)
Si toujours aucun reseau ou connexion impossible : depuis ChromeOS, lancez
  sudo bash scripts/check-usb.sh
et envoyez la sortie — en particulier la section
/var/log/astra/cm1406.log (elle dira : module charge ? rfkill ?
firmware charge ? wlan0 present ?).
EOF
