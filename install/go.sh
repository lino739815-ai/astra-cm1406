#!/bin/bash
# Point d'entree de astra-cm1406 : choisit la cle USB, propose de reprendre
# une installation interrompue, puis lance install/install-usb.sh.
# Meme rituel que le port Arch du CM1406 : depuis ChromeOS (VT2, chronos),
# sans SSH ni second ordinateur.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(dirname "$HERE")"
VERSION="$(cat "$ROOT/VERSION" 2>/dev/null || echo inconnu)"
STATE_DIR="${AC_STATE_DIR:-/var/tmp/astra-cm1406-install}"
STATE="$STATE_DIR/state"

die() { echo "[-] $*" >&2; exit 1; }

DRY_RUN=0
FRESH=0
PASS=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    --dry-run) DRY_RUN=1; PASS+=("$1"); shift ;;
    --fresh) FRESH=1; shift ;;
    --resume) shift ;;
    -h|--help)
      cat <<'USAGE'
Usage : sudo bash install.sh [options]

Prepare la cle USB astraOS pour l'ASUS CM1406 en une fois : rootfs prebuilt
(telechargement resumable), partitionnement GPT (p1 noyau signe, p2 racine),
modules et firmwares du noyau ChromeOS, activation du demarrage USB.
Au premier demarrage, l'assistant de configuration d'astraOS cree le compte :
aucun mot de passe n'est demande ici. Journal : /var/tmp/astra-cm1406-install.log

Options :
  --dry-run            Verifications et programme seulement ; rien n'est telecharge,
                       ecrit ni modifie. Root non exige.
  --fresh              Ignorer une installation interrompue et recommencer
                       (la cle choisie sera effacee).
  --rootfs <fichier|url>  Archive tar.gz astra-cm1406-rootfs-<version>.tar.gz
                       (ou son URL) au lieu de la release de ce depot.
Autres options : bash install/install-usb.sh --help
USAGE
      exit 0 ;;
    *) PASS+=("$1"); shift ;;
  esac
done

if (( ! DRY_RUN )) && [[ $EUID -ne 0 ]]; then
  die "Lancez en root, dans VT2 : sudo bash install.sh"
fi
echo "=== astra-cm1406 v$VERSION ==="
(( DRY_RUN )) && echo "=== DRY RUN : rien n'est telecharge, ecrit ni modifie ==="

. "$ROOT/scripts/lib-chromeos.sh"

state_get() {
  [[ -f "$STATE" ]] || return 0
  awk -v k="$1" 'index($0, k "=") == 1 { v = substr($0, length(k) + 2) } END { if (v != "") print v }' "$STATE"
}

ROOTFS_ARGS=()
USER_ROOTFS=0
for a in ${PASS[@]+"${PASS[@]}"}; do
  [[ "$a" == --rootfs ]] && USER_ROOTFS=1
done
ROOTFS_NAME="astra-cm1406-rootfs-${VERSION}.tar.gz"
LOCAL_ROOTFS=""
if (( ! USER_ROOTFS )); then
  for dir in /var/tmp "$STATE_DIR/download" /home/chronos/user/MyFiles/Downloads /home/chronos/user/Downloads /home/chronos/u-*/MyFiles/Downloads /home/chronos/u-*/Downloads "$ROOT"; do
    if [[ -f "$dir/$ROOTFS_NAME" ]]; then LOCAL_ROOTFS="$dir/$ROOTFS_NAME"; break; fi
  done
fi
if [[ -n "$LOCAL_ROOTFS" ]]; then
  [[ -f "$LOCAL_ROOTFS.sha256" ]] || die "Trouvé $LOCAL_ROOTFS mais pas son .sha256 a cote. Telechargez aussi le .sha256."
  echo "Rootfs    : $LOCAL_ROOTFS"
  ROOTFS_ARGS=(--rootfs "$LOCAL_ROOTFS")
elif (( USER_ROOTFS )); then
  echo "Rootfs    : donne avec --rootfs"
else
  if [[ -s "$STATE_DIR/download/$ROOTFS_NAME" ]]; then
    echo "Rootfs    : deja telecharge dans $STATE_DIR/download (verifie a nouveau ; une coupure reprend)"
  else
    echo "Rootfs    : sera telecharge depuis la release rootfs-v$VERSION de ce depot (environ 1,5 Go ; une coupure reprend)"
  fi
fi

mapfile -t disks < <(ac_usb_disks)
if (( ${#disks[@]} == 0 )); then
  echo "[-] Aucune cle USB detectee. Rebranchez-la, attendez 5 secondes, essayez un autre port, puis relancez." >&2
  echo "    Messages du noyau :" >&2
  dmesg 2>/dev/null | tail -8 >&2 || true
  exit 1
fi

# Reprise d'une installation interrompue sur la meme cle ?
saved_uuid="$(state_get STICK_PARTUUID | tr '[:upper:]' '[:lower:]')"
if [[ -n "$saved_uuid" && "$(state_get STEP_complete)" != "done" ]] && (( ! FRESH )); then
  resume_dev=""
  for d in "${disks[@]}"; do
    u="$(cgpt show -i 2 -u "$d" 2>/dev/null | tr '[:upper:]' '[:lower:]' || true)"
    if [[ -n "$u" && "$u" == "$saved_uuid" ]]; then resume_dev="$d"; break; fi
  done
  if [[ -n "$resume_dev" ]]; then
    echo
    echo "Une installation interrompue a ete trouvee sur $resume_dev :"
    lsblk -o NAME,SIZE,MODEL,LABEL "$resume_dev" 2>/dev/null || true
    if (( DRY_RUN )); then
      exec env CONFIRM_ERASE="$resume_dev" bash "$HERE/install-usb.sh" --dry-run --resume ${ROOTFS_ARGS[@]+"${ROOTFS_ARGS[@]}"} ${PASS[@]+"${PASS[@]}"} "$resume_dev"
    fi
    read -r -p "La reprendre (les etapes finies sont sautees) ? [Y/n] " ans
    case "${ans:-y}" in
      y|Y|yes|o|O|oui)
        exec env CONFIRM_ERASE="$resume_dev" bash "$HERE/install-usb.sh" --resume ${ROOTFS_ARGS[@]+"${ROOTFS_ARGS[@]}"} ${PASS[@]+"${PASS[@]}"} "$resume_dev" ;;
      *) echo "Pas de reprise : une nouvelle installation commence (la cle choisie sera effacee)." ;;
    esac
  else
    echo "[i] Une installation interrompue existe, mais sa cle n'est pas branchee. Branchez-la et relancez"
    echo "    pour la reprendre, ou continuez ci-dessous pour recommencer sur une autre cle."
  fi
fi

echo "Cles USB detectees (cles et SSD externes) :"
for d in "${disks[@]}"; do
  printf '   %-16s %s %s\n' "$d" "$(lsblk -dno SIZE "$d" 2>/dev/null)" "$(lsblk -dno MODEL "$d" 2>/dev/null | tr ' ' '_')"
done
default="${disks[0]}"
if (( DRY_RUN )); then
  echo "Dry run sur la premiere cle USB : $default"
  exec bash "$HERE/install-usb.sh" --dry-run ${ROOTFS_ARGS[@]+"${ROOTFS_ARGS[@]}"} ${PASS[@]+"${PASS[@]}"} "$default"
fi

DEV=""
read -r -p "Peripherique a EFFACER et installer astraOS dessus [$default] : " DEV
DEV="${DEV:-$default}"
[[ "$DEV" == /dev/* ]] || DEV="/dev/$DEV"
ok=0
for d in "${disks[@]}"; do [[ "$d" == "$DEV" ]] && ok=1; done
[[ $ok == 1 ]] || die "$DEV n'est pas une des cles USB detectees. Abandon."

echo
lsblk -o NAME,SIZE,MODEL,FSTYPE,LABEL,MOUNTPOINT "$DEV" 2>/dev/null || true
echo "TOUTES LES DONNEES DE $DEV SERONT EFFACEES."
read -r -p "Retapez le peripherique pour confirmer ($DEV) : " confirm
[[ "$confirm" == "$DEV" ]] || die "Confirmation differente. Abandon."

exec env CONFIRM_ERASE="$DEV" bash "$HERE/install-usb.sh" ${ROOTFS_ARGS[@]+"${ROOTFS_ARGS[@]}"} ${PASS[@]+"${PASS[@]}"} "$DEV"
