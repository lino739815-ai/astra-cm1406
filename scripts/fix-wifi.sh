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

# 1b. Outil iw : absent de l'ISO Astra (constat terrain : "sudo: iw :
# commande introuvable"). Sans lui, pas de "iw reg set" a chaud ni de
# scan force dans wifi-diag. On telecharge les .deb Debian arm64
# (bookworm : iw + libnl-genl, data.tar.xz), on extrait binaire + lib,
# auto-test sur l'appareil (arm64 natif), puis installation dans le
# rootfs. Tout echec = avertissement seulement : le mecanisme principal
# du pays reste country=FR dans wpa_supplicant.conf (overlay ci-dessous).
IW_DEB_URL="https://deb.debian.org/debian/pool/main/i/iw/iw_5.19-1_arm64.deb"
GENL_DEB_URLS=(
  "https://deb.debian.org/debian/pool/main/libn/libnl3/libnl-genl-3-200_3.7.0-0.2+b1_arm64.deb"
  "https://deb.debian.org/debian/pool/main/libn/libnl3/libnl-genl-3-200_3.7.0-2_arm64.deb"
)
deb_extract_want() { # deb dest motifs... : extrait les membres data.tar demandes
  local deb="$1" dest="$2"; shift 2
  mkdir -p "$dest"
  if command -v python3 >/dev/null 2>&1; then
    python3 - "$deb" "$dest" "$@" <<'PYEOF'
import sys, tarfile
deb, dest = sys.argv[1], sys.argv[2]
wants = [w[2:] if w.startswith('./') else w for w in sys.argv[3:]]
d = open(deb, 'rb').read()
if d[:8] != b'!<arch>\n':
    sys.exit('pas une archive ar')
off, data = 8, None
while off + 60 <= len(d):
    hdr = d[off:off+60]
    name = hdr[0:16].decode('ascii', 'replace').strip()
    try:
        size = int(hdr[48:58].decode().strip() or 0)
    except ValueError:
        break
    if name.startswith('data.tar'):
        data = d[off+60:off+60+size]
        break
    off += 60 + size + (size & 1)
if data is None:
    sys.exit('data.tar absent')
open(dest + '.tar', 'wb').write(data)
tf = tarfile.open(dest + '.tar', 'r:*')
found = False
for m in tf.getmembers():
    n = m.name[2:] if m.name.startswith('./') else m.name
    if any(n.rstrip('/') == w.rstrip('/') or n.startswith(w) for w in wants):
        try:
            tf.extract(m, dest, filter='fully_trusted')
        except TypeError:
            tf.extract(m, dest)
        found = True
sys.exit(0 if found else 1)
PYEOF
    return $?
  fi
  local arx=""
  command -v ar >/dev/null 2>&1 && arx="ar x"
  [[ -z "$arx" ]] && command -v busybox >/dev/null 2>&1 && arx="busybox ar x"
  [[ -n "$arx" ]] || return 1
  ( cd "$dest" && $arx "$deb" ) || return 1
  mkdir -p "$dest/x"
  tar -xJf "$dest"/data.tar.xz -C "$dest/x" || return 1
  return 0
}
provision_iw() { # racine du rootfs assemblee
  local mnt="$1" tmp iwbin genl_path libdir u ok=""
  if [[ -x "$mnt/usr/sbin/iw" ]]; then
    echo "   [ok] iw deja present dans le rootfs"
    return 0
  fi
  tmp="$(mktemp -d)" || return 0
  echo "   recuperation de l'outil iw (absent de l'ISO Astra)..."
  if ! curl --fail -sS --location --max-time 60 "$IW_DEB_URL" -o "$tmp/iw.deb" 2>/dev/null; then
    echo "   [!] telechargement de iw echoue (reseau ?) : pas d'iw, country=FR reste le mecanisme actif." >&2
    rm -rf "$tmp"; return 0
  fi
  for u in "${GENL_DEB_URLS[@]}"; do
    if curl --fail -sS --location --max-time 60 "$u" -o "$tmp/genl.deb" 2>/dev/null; then ok=1; break; fi
  done
  if [[ -z "$ok" ]]; then
    echo "   [!] telechargement de libnl-genl echoue : iw non installe (country=FR reste actif)." >&2
    rm -rf "$tmp"; return 0
  fi
  if ! deb_extract_want "$tmp/iw.deb" "$tmp/iwx" "usr/sbin/iw" \
     || ! deb_extract_want "$tmp/genl.deb" "$tmp/libx" "usr/lib/aarch64-linux-gnu/libnl-genl-3-200.so.200"; then
    echo "   [!] extraction des .deb impossible ici (ni python3 ni ar+tar) : iw non installe." >&2
    rm -rf "$tmp"; return 0
  fi
  iwbin="$(find "$tmp/iwx" -name iw -type f 2>/dev/null | head -n 1 || true)"
  genl_path="$(find "$tmp/libx" -name 'libnl-genl-3-200.so.200' 2>/dev/null | head -n 1 || true)"
  libdir="$(dirname "$genl_path")"
  if [[ -z "$iwbin" || -z "$genl_path" || ! -d "$libdir" ]]; then
    echo "   [!] fichiers iw/libnl-genl introuvables apres extraction : non installe." >&2
    rm -rf "$tmp"; return 0
  fi
  if ! LD_LIBRARY_PATH="$libdir" "$iwbin" --version >/dev/null 2>&1; then
    echo "   [!] iw extrait ne demarre pas sur cet appareil : non installe." >&2
    rm -rf "$tmp"; return 0
  fi
  if ! install -D -m 755 "$iwbin" "$mnt/usr/sbin/iw"; then
    echo "   [!] copie de iw dans le rootfs echouee." >&2
    rm -rf "$tmp"; return 0
  fi
  mkdir -p "$mnt/usr/lib/aarch64-linux-gnu"
  cp -a "$libdir"/libnl-genl-3-200.so.200* "$mnt/usr/lib/aarch64-linux-gnu/" 2>/dev/null || true
  echo "   [ok] iw installe dans le rootfs (iw reg set FR a chaud + diagnostic complet)"
  rm -rf "$tmp"
  return 0
}
provision_iw "$MNT"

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
  install -D -m 644 "$OVERLAY/etc/NetworkManager/conf.d/zz-cm1406.conf" \
    "$MNT/etc/NetworkManager/conf.d/zz-cm1406.conf"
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
