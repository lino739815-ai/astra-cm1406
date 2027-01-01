#!/bin/bash
# astra-cm1406 : installe astraOS (port ARM64 Debian) sur une cle USB pour
# l'ASUS Chromebook CM1406 (google,tarkin / MT8189), depuis ChromeOS en
# mode Developpeur. Aucun SSH, aucun second ordinateur.
#
# Principe (le meme que le port ArchLinuxARM du meme appareil) :
#   p1 GPT : noyau ChromeOS stock recopile et re-signe avec les cles
#            Developpeur (futility --repack --flags 0), ligne de commande
#            pour racine ext4 sans initrd ;
#   p2 GPT : racine astraOS extraite telle quelle (ext4), plus les modules
#            du noyau et les firmwares recopies depuis ChromeOS en cours.
# ChromeOS interne n'est jamais touche : l'installeur refuse le disque
# interne et tout disque qui n'est pas vu comme USB par sysfs.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PORT_VERSION="$(cat "$REPO_ROOT/VERSION" 2>/dev/null || echo inconnu)"

DEV=""
ROOTFS_SOURCE="${ASTRA_ROOTFS_FILE:-}"
DRY_RUN=0
RESUME=0
WORK="${AC_WORK:-/var/tmp}"
STATE_DIR="${AC_STATE_DIR:-/var/tmp/astra-cm1406-install}"
STATE="$STATE_DIR/state"
DL_DIR="$STATE_DIR/download"
LOG="$WORK/astra-cm1406-install.log"
MNT="${AC_MOUNT:-/usr/local/astra-cm1406-root}"
KERNEL_TMP_DIR=""
RESUMABLE=0
ROOTFS_SHA256=""

. "$REPO_ROOT/scripts/lib-chromeos.sh"

die() { echo "[-] $*" >&2; exit 1; }

# Ligne de commande prouvee sur CM1406 (meme appareil, port Arch) :
#  - root=PARTUUID=%U/PARTNROFF=1 : la racine est la partition suivant le
#    noyau sur la cle GPT, quel que soit le nom du peripherique ;
#  - lsm=capability,landlock,yama,bpf : retire "loadpin" (et les LSM
#    ChromeOS) qui refuseraient les modules charges depuis la cle USB ;
#  - pas d'initrd : astra-init (PID 1) monte lui-meme proc/sys/dev/run.
CMDLINE_BASE='console= loglevel=7 init=/sbin/init root=PARTUUID=%U/PARTNROFF=1 rootwait rw noinitrd net.ifnames=0 lsm=capability,landlock,yama,bpf cpuidle.governor=teo irqchip.gicv3_pseudo_nmi=1 cfg80211.ieee80211_regdom=FR'

usage() {
  cat <<'USAGE'
Usage : sudo bash install.sh [options]        (recommande, depuis VT2)
        sudo env CONFIRM_ERASE=/dev/sdX bash install/install-usb.sh [options] /dev/sdX

Options :
  --rootfs <fichier|url>  Archive tar.gz du rootfs astra-cm1406 (defaut :
                          la release rootfs-v<VERSION> de ce depot, telechargee
                          dans /var/tmp/astra-cm1406-install/download).
                          Un fichier local doit avoir son .sha256 a cote.
  --resume                Reprendre une installation interrompue sur la meme cle.
  --dry-run               Verifications et programme seulement : rien n'est
                          telecharge, ecrit ni modifie. Aucun root exige.
  -h, --help              Cette aide.

Variables d'environnement :
  CONFIRM_ERASE=/dev/sdX     Confirmation non interactive (doit etre egal au mem device)
  FORCE_BOARD=1              Passer la verification "carte google,tarkin"
  ASTRA_CM1406_ROOTFS_URL=U  URL alternative du tarball rootfs
  AC_STATE_DIR=D             Dossier d'etat (defaut /var/tmp/astra-cm1406-install)

Hooks de test (ne pas utiliser sur l'appareil) :
  AC_KVER, AC_MODULES_DIR, AC_FIRMWARE_DIR, AC_SYSFS, AC_PROCFS, AC_MOUNT, AC_WORK
USAGE
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --rootfs) ROOTFS_SOURCE="${2:?valeur manquante pour --rootfs}"; shift 2 ;;
    --resume) RESUME=1; shift ;;
    --dry-run) DRY_RUN=1; shift ;;
    -h|--help) usage; exit 0 ;;
    -*) die "Option inconnue : $1 (voir --help)" ;;
    *) [[ -z "$DEV" ]] || die "Argument en trop : $1"; DEV="$1"; shift ;;
  esac
done
[[ -n "$DEV" ]] || die "Usage : sudo $0 [options] /dev/sdX (ou lancez sudo bash install.sh)"
[[ -n "$DEV" ]] || true
case "$DEV" in /dev/*) ;; *) DEV="/dev/$DEV" ;; esac

if (( ! DRY_RUN )) && [[ $EUID -ne 0 ]]; then
  die "Lancez en root, dans VT2 : sudo bash install.sh"
fi

state_get() {
  [[ -f "$STATE" ]] || return 0
  awk -v k="$1" 'index($0, k "=") == 1 { v = substr($0, length(k) + 2) } END { if (v != "") print v }' "$STATE"
}
state_set() {
  mkdir -p "$STATE_DIR"
  local tmp="$STATE.tmp"
  if [[ -f "$STATE" ]]; then
    awk -v k="$1" 'index($0, k "=") != 1' "$STATE" > "$tmp"
  else
    : > "$tmp"
  fi
  printf '%s=%s\n' "$1" "$2" >> "$tmp"
  mv -f "$tmp" "$STATE"
}
state_del() {
  local tmp k
  [[ -f "$STATE" ]] || return 0
  tmp="$STATE.tmp"
  cp "$STATE" "$tmp"
  for k in "$@"; do
    awk -v k="$k" 'index($0, k "=") != 1' "$tmp" > "$tmp.2" && mv -f "$tmp.2" "$tmp"
  done
  mv -f "$tmp" "$STATE"
}
step_done() { [[ "$(state_get "STEP_$1")" == "done" ]]; }
mark_done() { state_set "STEP_$1" "done"; echo "   [etape '$1' terminee]"; }

cleanup() {
  local rc=$?
  for d in proc sys dev tmp; do
    mountpoint -q "$MNT/$d" 2>/dev/null && umount "$MNT/$d" 2>/dev/null || true
  done
  if mountpoint -q "$MNT" 2>/dev/null; then umount "$MNT" 2>/dev/null || true; fi
  rmdir "$MNT" 2>/dev/null || true
  [[ -z "$KERNEL_TMP_DIR" ]] || rm -rf "$KERNEL_TMP_DIR"
  if (( rc != 0 && RESUMABLE )); then
    cat >&2 <<EOF

[-] L'installation s'est arretee avant la fin (code $rc). Ce qui est fait est garde.
    Corrigez le probleme ci-dessus, laissez la meme cle branchee, puis relancez :
        sudo bash install.sh
    Journal complet : $LOG
EOF
  fi
  exit "$rc"
}
trap cleanup EXIT

echo "=== astra-cm1406 v$PORT_VERSION — ASUS Chromebook CM1406 (google,tarkin, MT8189) ==="
(( DRY_RUN )) && echo "=== DRY RUN : rien n'est telecharge, ecrit ni modifie ==="

# --- Outils -------------------------------------------------------------
CORE_TOOLS=(cgpt futility crossystem rootdev sha256sum awk)
for c in "${CORE_TOOLS[@]}"; do
  command -v "$c" >/dev/null 2>&1 || die "Commande requise absente : $c (lancer depuis ChromeOS mode Developpeur, VT2)"
done
if (( ! DRY_RUN )); then
  for c in blockdev mkfs.ext4 bsdtar blkid dd findmnt mountpoint curl; do
    command -v "$c" >/dev/null 2>&1 || die "Commande requise absente : $c"
  done
fi

# --- Carte et noyau ChromeOS ---------------------------------------------
KVER="${AC_KVER:-$(uname -r)}"
MODULES_DIR="${AC_MODULES_DIR:-/lib/modules/$KVER}"
FIRMWARE_DIR="${AC_FIRMWARE_DIR:-/lib/firmware}"

if [[ "${FORCE_BOARD:-0}" != 1 ]]; then
  compat="$(tr '\0' ' ' 2>/dev/null < /proc/device-tree/compatible || true)"
  [[ "$compat" == *google,tarkin* ]] \
    || die "Ce n'est pas une carte google,tarkin (compatible : ${compat:-illisible}). FORCE_BOARD=1 pour passer outre."
fi

command -v rootdev >/dev/null 2>&1 || die "rootdev absent : lancez depuis le Chromebook, ChromeOS mode Developpeur."
running_disk="$(rootdev -s -d)"
running_root="$(rootdev -s)"
root_num="${running_root##*[!0-9]}"
[[ "$root_num" == 3 || "$root_num" == 5 ]] || die "Partition racine ChromeOS inattendue : $running_root (p3 ou p5 attendu)."
kern_num=$((root_num - 1))
part_kern="$(ac_part "$running_disk" "$kern_num")"
if [[ ! -b "$part_kern" && -z "${AC_KVER:-}" ]]; then
  die "Partition noyau ChromeOS introuvable : $part_kern"
fi
[[ -d "$MODULES_DIR" ]] || die "Modules du noyau ChromeOS absents : $MODULES_DIR"
[[ -d "$FIRMWARE_DIR" ]] || die "Repertoire firmware ChromeOS absent : $FIRMWARE_DIR"

KB=/usr/share/vboot/devkeys/kernel.keyblock
SK=/usr/share/vboot/devkeys/kernel_data_key.vbprivk
if [[ ! -f "$KB" || ! -f "$SK" ]]; then
  [[ -n "${AC_DEVKEYS_DIR:-}" ]] && KB="$AC_DEVKEYS_DIR/kernel.keyblock" && SK="$AC_DEVKEYS_DIR/kernel_data_key.vbprivk"
  [[ -f "$KB" && -f "$SK" ]] || die "Cles de signature Developpeur absentes ($KB, $SK)."
fi

# --- Peripherique cible ----------------------------------------------------
name="$(basename "$DEV")"
[[ "$DEV" != *mmcblk* ]] || die "$DEV ressemble au stockage interne eMMC. Cet installeur ne vise que l'USB."
if (( DRY_RUN )); then
  export AC_ALLOW_REGULAR_FILE=1
fi
ac_is_safe_usb_disk "$DEV" || die "Refus : $DEV (voir ci-dessus). Rien n'a ete ecrit."
if (( ! DRY_RUN )); then
  [[ -b "$DEV" ]] || die "Peripherique bloc introuvable : $DEV (rebranchez la cle, sans le Files app ouvert)."
fi
part1="$(ac_part "$DEV" 1)"; part2="$(ac_part "$DEV" 2)"

RESUMING=0
if (( RESUME )); then
  saved_uuid="$(state_get STICK_PARTUUID | tr '[:upper:]' '[:lower:]')"
  cur_uuid="$(cgpt show -i 2 -u "$DEV" 2>/dev/null | tr '[:upper:]' '[:lower:]' || true)"
  [[ -n "$saved_uuid" && "$cur_uuid" == "$saved_uuid" ]] && ac_is_astra_stick "$DEV" \
    || die "--resume : $DEV n'est pas la cle de l'installation interrompue. Rebranchez-la, ou relancez sans --resume."
  [[ "$(state_get STEP_complete)" != "done" ]] || die "--resume : la derniere installation etait terminee. Relancez sans --resume pour refaire une cle."
  RESUMING=1
  echo "== Reprise de l'installation interrompue sur $DEV"
fi

if [[ "${CONFIRM_ERASE:-}" != "$DEV" && $DRY_RUN -eq 0 ]]; then
  [[ -t 0 ]] || die "Run non interactif refuse. Definissez CONFIRM_ERASE='$DEV'."
  read -r -p "Tapez '$DEV' pour effacer cette cle et y installer astraOS : " confirmation
  [[ "$confirmation" == "$DEV" ]] || die "Confirmation differente. Abandon."
fi

if (( ! DRY_RUN )); then
  exec > >(tee -a "$LOG") 2>&1
  echo "[i] $(date -u +%FT%TZ) v$PORT_VERSION $( (( RESUMING )) && echo reprise || echo neuve) sur $DEV — journal : $LOG"
  echo "[i] Logs en temps reel ci-dessous et dans $LOG (autre terminal : tail -f $LOG) ; barre de progression sur chaque telechargement."
fi
RESUMABLE=1
(( RESUMING )) || state_del STEP_partition STEP_extract STEP_inject STEP_complete STICK_PARTUUID

# --- Rootfs astra-cm1406 ----------------------------------------------------
ROOTFS_NAME="astra-cm1406-rootfs-${PORT_VERSION}.tar.gz"
ROOTFS_URL="${ASTRA_CM1406_ROOTFS_URL:-https://github.com/lino739815-ai/astra-cm1406/releases/download/rootfs-v${PORT_VERSION}/${ROOTFS_NAME}}"
ROOTFS_FILE=""

sha256_of() { sha256sum "$1" | awk '{ print $1 }'; }

# Terrain 17 : comparaison robuste fichier/somme (le .sha256 ne contient
# que le nom de base : `sha256sum -c` echouerait hors du dossier du fichier).
sha_matches_sumfile() { # fichier
  local f="$1" want
  [[ -s "$f" && -s "${f}.sha256" ]] || return 1
  want="$(awk 'NR == 1 { print tolower($1) }' "${f}.sha256")"
  [[ -n "$want" && "$want" == "$(sha256_of "$f")" ]]
}

verify_rootfs_file() {
  local f="$1" sumfile="${1}.sha256" want got
  ROOTFS_SHA256="$(sha256_of "$f")"
  if [[ -f "$sumfile" ]]; then
    want="$(awk 'NR == 1 { print tolower($1) }' "$sumfile")"
    got="$ROOTFS_SHA256"
    [[ "$want" == "$got" ]] || die "SHA256 different pour $f (attendu $want, obtenu $got). Re-telechargez le fichier."
    echo "== SHA256 verifie pour $ROOTFS_NAME"
  elif [[ "$f" == "$DL_DIR/$ROOTFS_NAME" ]]; then
    want="$(state_get ROOTFS_SHA256)"
    if [[ -n "$want" && "$want" != "$ROOTFS_SHA256" ]]; then
      die "SHA256 du telechargement en cache different de celui enregistre. Supprimez $DL_DIR et relancez."
    fi
  else
    echo "[!] Aucun fichier .sha256 a cote de $f : integrite non verifiee." >&2
  fi
}

get_rootfs() {
  local attempt stalled before after rc want cand
  if [[ -n "$ROOTFS_SOURCE" && "$ROOTFS_SOURCE" != http* ]]; then
    [[ -f "$ROOTFS_SOURCE" ]] || die "Archive rootfs introuvable : $ROOTFS_SOURCE"
    ROOTFS_FILE="$ROOTFS_SOURCE"; ROOTFS_NAME="$(basename "$ROOTFS_SOURCE")"
    verify_rootfs_file "$ROOTFS_FILE"
    return 0
  fi
  if [[ -n "$ROOTFS_SOURCE" ]]; then ROOTFS_URL="$ROOTFS_SOURCE"; fi
  ROOTFS_FILE="$DL_DIR/$ROOTFS_NAME"
  if (( DRY_RUN )); then
    if [[ -s "$ROOTFS_FILE" ]]; then
      echo "   [dry-run] rootfs deja telecharge : $ROOTFS_FILE ($(stat -c %s "$ROOTFS_FILE") octets)"
    else
      echo "   [dry-run] telechargerait $ROOTFS_URL puis verifierait son .sha256"
    fi
    return 0
  fi
  mkdir -p "$DL_DIR"
  if [[ -s "$ROOTFS_FILE" ]] && sha_matches_sumfile "$ROOTFS_FILE"; then
    echo "== Rootfs deja telecharge et verifie : $ROOTFS_FILE"
    ROOTFS_SHA256="$(sha256_of "$ROOTFS_FILE")"
    return 0
  fi
  # Terrain 17 : tarball deja present sur la machine (depot, dossier
  # courant, Telechargements ChromeOS) => ZERO telechargement.
  for cand in "$REPO_ROOT/$ROOTFS_NAME" "$PWD/$ROOTFS_NAME" \
              "/home/chronos/user/Downloads/$ROOTFS_NAME" "$HOME/Downloads/$ROOTFS_NAME"; do
    if [[ -s "$cand" ]] && sha_matches_sumfile "$cand"; then
      echo "== Rootfs local trouve et verifie (aucun telechargement) : $cand"
      ROOTFS_FILE="$cand"
      ROOTFS_SHA256="$(sha256_of "$cand")"
      state_set ROOTFS_SHA256 "$ROOTFS_SHA256"
      return 0
    fi
  done
  # Terrain 18 : telecharger DIRECTEMENT dans le dossier du depot quand
  # il est accessible en ecriture : le tarball fait alors partie des
  # files locaux (retrouve tel quel aux installations suivantes, zero
  # reseau). GitHub refuse les fichiers > 100 Mio dans l'historique git :
  # le tarball ne peut pas etre committe, mais il vit dans le clone.
  if [[ -w "$REPO_ROOT" ]]; then
    ROOTFS_FILE="$REPO_ROOT/$ROOTFS_NAME"
    echo "== Le tarball sera telecharge dans le dossier des files : $ROOTFS_FILE"
  fi
  mkdir -p "$(dirname "$ROOTFS_FILE")"
  echo "== Telechargement du rootfs astra-cm1406 ($(basename "$ROOTFS_URL")) — une coupure reprend au meme octet..."
  rc=0
  curl --fail --location --show-error --progress-bar --proto-redir =https --retry 3 --retry-delay 3 "${ROOTFS_URL}.sha256" -o "$ROOTFS_FILE.sha256" || rc=$?
  if (( rc == 22 )); then
    die "Le serveur repond 404 pour $ROOTFS_URL : la release rootfs-v${PORT_VERSION} n'existe pas encore (le workflow build-rootfs n'a pas publie de rootfs pour cette version), ou l'URL est fausse. Solutions : lancer le workflow build-rootfs du depot (tag rootfs-v${PORT_VERSION}), ou telecharger le .tar.gz + .sha256 et relancer avec : sudo bash install.sh --rootfs ~/MyFiles/Downloads/<archive>.tar.gz"
  fi
  (( rc == 0 )) || die "Impossible de recuperer ${ROOTFS_URL}.sha256 (curl $rc, reseau ?). Relancez la meme commande : la reprise est automatique."
  # Terrain 17 : boucle de reprise AUTOMATIQUE jusqu'a completion (une
  # mauvaise connexion ne demande plus de relances manuelles ; le
  # fichier partiel est conserve dans $DL_DIR entre les tentatives et
  # entre les executions). Abandon seulement si plus aucun progres.
  want="$(awk 'NR == 1 { print tolower($1) }' "$ROOTFS_FILE.sha256")"
  attempt=0; stalled=0
  while true; do
    attempt=$((attempt + 1))
    before="$(stat -c %s "$ROOTFS_FILE" 2>/dev/null || echo 0)"
    rc=0
    if (( before > 0 )); then
      curl --fail --location --show-error --progress-bar --proto-redir =https -C - "$ROOTFS_URL" -o "$ROOTFS_FILE" || rc=$?
    else
      curl --fail --location --show-error --progress-bar --proto-redir =https "$ROOTFS_URL" -o "$ROOTFS_FILE" || rc=$?
    fi
    if [[ "$(sha256_of "$ROOTFS_FILE" 2>/dev/null)" == "$want" ]]; then
      echo "== Telechargement termine et verifie (tentative $attempt) : $ROOTFS_FILE"
      break
    fi
    after="$(stat -c %s "$ROOTFS_FILE" 2>/dev/null || echo 0)"
    if (( after > before )); then
      stalled=0
      echo "   progression conservee : $after octets — reprise automatique (tentative $attempt)..."
    else
      stalled=$((stalled + 1))
      echo "   tentative $attempt sans progres (curl $rc) — nouvel essai..." >&2
    fi
    (( stalled >= 5 )) && die "Telechargement bloque apres $attempt tentatives ($after octets conserves dans $ROOTFS_FILE). Verifiez la connexion puis relancez la meme commande : la reprise repartira du meme octet."
    (( attempt >= 60 )) && die "Telechargement incomplet apres 60 tentatives ($after octets conserves dans $ROOTFS_FILE). Relancez la meme commande pour continuer la reprise."
    sleep 3
  done
  ROOTFS_SHA256="$want"
  state_set ROOTFS_SHA256 "$ROOTFS_SHA256"
}
get_rootfs

# --- Programme (dry-run) ----------------------------------------------------
if (( DRY_RUN )); then
  cat <<EOF
programme :
  1. re-signer le noyau ChromeOS de $part_kern (cmdline root=PARTUUID=%U/PARTNROFF=1 ...)
  2. activer le demarrage USB (crossystem dev_boot_external/dev_boot_usb=1, dev_boot_signed_only=0)
  3. partitionner $DEV : p1 noyau 64 Mio (KERN-A), p2 racine (ASTRA) — EFFACE la cle
  4. formater p2 en ext4 et y extraire le rootfs astra-cm1406
  5. copier modules ($KVER) et firmwares ChromeOS dans le rootfs, ecrire fstab
  6. ecrire et verifier le noyau signe sur p1
rootfs : ${ROOTFS_FILE:-$ROOTFS_URL}
noyau ChromeOS : $KVER ($MODULES_DIR)
EOF
  exit 0
fi

# --- Noyau signe ------------------------------------------------------------
echo "== Re-signature du noyau ChromeOS stock..."
KERNEL_TMP_DIR="$(mktemp -d "$WORK/astra-cm1406-kernel.XXXXXX")"
dd if="$part_kern" of="$KERNEL_TMP_DIR/stock.bin" bs=1M status=none
printf '%s\n' "$CMDLINE_BASE" > "$KERNEL_TMP_DIR/cmdline"
futility vbutil_kernel --repack "$KERNEL_TMP_DIR/kernel.bin" --oldblob "$KERNEL_TMP_DIR/stock.bin" \
  --keyblock "$KB" --signprivate "$SK" --config "$KERNEL_TMP_DIR/cmdline" --flags 0
futility vbutil_kernel --verify "$KERNEL_TMP_DIR/kernel.bin" >/dev/null \
  || die "Le noyau re-signe ne verifie pas. Cle non touchee."
(( $(stat -c %s "$KERNEL_TMP_DIR/kernel.bin") <= 64 * 1024 * 1024 )) \
  || die "Noyau signe trop grand pour la partition p1 de 64 Mio."

echo "== Activation du demarrage USB en mode Developpeur..."
ac_enable_usb_boot || die "crossystem n'a pas active le demarrage USB (voir ci-dessus)."
echo "   actifs : $(ac_usb_boot_flags | tr '\n' ' ') dev_boot_signed_only=$(crossystem dev_boot_signed_only)"

unmount_all() {
  local p _ ok
  for p in "$DEV"?*; do
    [[ -b "$p" ]] || continue
    for _ in 1 2 3; do
      findmnt -rn -S "$p" >/dev/null 2>&1 || break
      umount "$p" 2>/dev/null || { command -v udisksctl >/dev/null 2>&1 && udisksctl unmount -b "$p" >/dev/null 2>&1; } || sleep 1
    done
  done
  ok=1
  for p in "$DEV"?*; do
    [[ -b "$p" ]] || continue
    findmnt -rn -S "$p" >/dev/null 2>&1 && ok=0
  done
  return $((1 - ok))
}
release_stick() {
  local i
  for i in 1 2 3 4 5; do
    unmount_all && return 0
    sleep 2
  done
  die "La cle $DEV est encore utilisee (montee ou ouverte). Fermez le Files app, demontez-la, puis relancez. Rien n'a ete ecrit sur la cle."
}

# --- Partitionnement ---------------------------------------------------------
if (( RESUMING )) && step_done partition; then
  echo "== [reprise] Table de partitions de $DEV conservee."
else
  echo "== Partitionnement de $DEV (GPT ChromeOS : p1 noyau, p2 racine)..."
  release_stick
  state_del STEP_extract STEP_inject STEP_complete
  total_sectors="$(blockdev --getsz "$DEV")"
  (( total_sectors > 139264 + 4 * 2097152 )) \
    || die "Cle trop petite (il faut environ 4 Gio pour le systeme ; 16 Gio recommande)."
  wipe_from=139264
  dd if=/dev/zero of="$DEV" bs=512 seek="$wipe_from" count=8192 conv=notrunc,fsync status=none 2>/dev/null || true
  cgpt create "$DEV"
  cgpt boot -p "$DEV"
  cgpt add -i 1 -t kernel -b 8192 -s 131072 -l KERN-A -S 1 -T 1 -P 15 "$DEV"
  cgpt add -i 2 -t data -b 139264 -s $((total_sectors - 139264 - 2048)) -l ASTRA "$DEV"
  expected2=$((total_sectors - 139264 - 2048))
  size2=0
  for _ in 1 2 3 4 5; do
    sync
    if command -v partx >/dev/null 2>&1; then partx -u "$DEV" 2>/dev/null || true
    elif command -v partprobe >/dev/null 2>&1; then partprobe "$DEV" 2>/dev/null || true
    else blockdev --rereadpt "$DEV" 2>/dev/null || true; fi
    sleep 1
    size2="$(blockdev --getsz "$part2" 2>/dev/null || echo 0)"
    (( size2 >= expected2 - 4096 )) && break
    unmount_all || true
    sleep 2
  done
  cgpt show "$DEV"
  (( size2 >= expected2 - 4096 )) \
    || die "Le noyau voit encore l'ancienne table ($part2 = $size2 secteurs au lieu de ~$expected2). Debranchez/rebranchez la cle sans ouvrir le Files app, puis relancez."
  state_set STICK_PARTUUID "$(cgpt show -i 2 -u "$DEV" | tr '[:upper:]' '[:lower:]')"
  mark_done partition
fi
[[ -b "$part1" && -b "$part2" ]] || die "Partitions $part1 / $part2 absentes. Debranchez/rebranchez la cle puis relancez."

STICK_MARK_REL="var/lib/astra-cm1406/install-extracted"
if (( RESUMING )) && step_done extract; then
  echo "== [reprise] Rootfs deja extrait ; montage de $part2."
  release_stick
  mkdir -p "$MNT"
  mount "$part2" "$MNT"
  [[ -f "$MNT/$STICK_MARK_REL" ]] \
    || die "L'etat dit que le rootfs est extrait, mais la cle ne porte pas la marque. Recommencez sans reprise (repondre non a la reprise)."
else
  echo "== Formatage de $part2 en ext4 (etiquette ASTRA)..."
  state_del STEP_extract STEP_inject STEP_complete
  release_stick
  mkfs.ext4 -F -L ASTRA "$part2"
  mkdir -p "$MNT"
  mount "$part2" "$MNT"
  echo "== Extraction du rootfs astra-cm1406..."
  bsdtar -xpf "$ROOTFS_FILE" -C "$MNT"
  sync
  mkdir -p "$MNT/$(dirname "$STICK_MARK_REL")"
  date -u +%FT%TZ > "$MNT/$STICK_MARK_REL"
  sync
  mark_done extract
fi

# --- Modules et firmwares ChromeOS, fstab, marqueurs -------------------------
# Firmware MT7925 : ChromeOS ne fournit pas toujours les 3 blobs que le
# pilote mt7925e demande sous leurs noms linux-firmware (constat du port
# Arch sur ce meme appareil : sans eux, pas d'interface Wi-Fi). On les
# telecharge depuis linux-firmware quand ils manquent — aussi en reprise
# d'une installation interrompue (verification rapide, aucun re-telechargement
# si deja presents).
MT7925_FW_URL="https://git.kernel.org/pub/scm/linux/kernel/git/firmware/linux-firmware.git/plain/mediatek/mt7925"
MT7925_FW_BLOBS=(WIFI_MT7925_PATCH_MCU_1_1_hdr.bin WIFI_RAM_CODE_MT7925_1_1.bin BT_RAM_CODE_MT7925_1_1_hdr.bin)
ensure_mt7925_firmware() {
  local mnt="$1" fw_dir="$1/usr/lib/firmware/updates/mediatek/mt7925" blob missing=""
  mkdir -p "$fw_dir"
  for blob in "${MT7925_FW_BLOBS[@]}"; do
    [[ -s "$fw_dir/$blob" || -s "$mnt/usr/lib/firmware/mediatek/mt7925/$blob" ]] && continue
    echo "   [!] Firmware MT7925 $blob absent du rootfs, telechargement depuis linux-firmware..."
    if curl --fail --location --show-error --progress-bar --proto-redir =https --max-time 120 \
         "$MT7925_FW_URL/$blob" -o "$fw_dir/$blob.tmp" && [[ -s "$fw_dir/$blob.tmp" ]]; then
      mv -f "$fw_dir/$blob.tmp" "$fw_dir/$blob"
    else
      rm -f "$fw_dir/$blob.tmp"
      echo "   [!] $blob indisponible en telechargement : le Wi-Fi MT7925 risque de ne pas demarrer." >&2
    fi
  done
  for blob in "${MT7925_FW_BLOBS[@]}"; do
    [[ -s "$fw_dir/$blob" || -s "$mnt/usr/lib/firmware/mediatek/mt7925/$blob" ]] || missing+=" $blob"
  done
  [[ -z "$missing" ]] || echo "[!] Firmwares MT7925 toujours absents du rootfs:$missing (Wi-Fi muet probable)" >&2
  return 0
}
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
if (( RESUMING )) && step_done inject && [[ -d "$MNT/usr/lib/modules/$KVER" ]]; then
  echo "== [reprise] Modules ChromeOS ($KVER) deja en place."
else
  echo "== Copie des modules du noyau ChromeOS ($KVER) et des firmwares..."
  mkdir -p "$MNT/usr/lib/modules" "$MNT/usr/lib/firmware/updates"
  find "$MNT/usr/lib/modules" -mindepth 1 -maxdepth 1 -exec rm -rf {} +
  cp -a "$MODULES_DIR" "$MNT/usr/lib/modules/"
  cp -a "$FIRMWARE_DIR"/. "$MNT/usr/lib/firmware/updates/"
  # Determinisme firmware MT7925 : les copies ChromeOS ecrasent aussi
  # celles fournies par l'ISO (priorite de recherche non garantie).
  if [[ -d "$FIRMWARE_DIR/mediatek/mt7925" ]]; then
    mkdir -p "$MNT/usr/lib/firmware/mediatek/mt7925"
    cp -a "$FIRMWARE_DIR/mediatek/mt7925/." "$MNT/usr/lib/firmware/mediatek/mt7925/"
  fi
  sync
  mark_done inject
fi
[[ -d "$MNT/usr/lib/modules/$KVER" ]] \
  || die "Modules du noyau $KVER absents du rootfs installe : le Wi-Fi MT7925 et le GPU Mali ne demarreraient pas."
# Toujours (fresh comme reprise) : complete les firmwares MT7925 manquants.
ensure_mt7925_firmware "$MNT"

# Overlay materiel du depot (version courante du clone) : les correctifs
# publies apres le tarball rootfs (Wi-Fi : country FR, dispatcher rfkill,
# modules mt7925e...) doivent atteindre les installations neuves sans
# attendre un rebuild du rootfs. Idempotent ; rejoue aussi en reprise.
if (( DRY_RUN )); then
  echo "== [dry-run] overlay materiel CM1406 serait applique sur le rootfs."
elif [[ -d "$REPO_ROOT/hardware/overlay" ]]; then
  echo "== Application de l'overlay materiel CM1406 (version du depot)..."
  cp -a "$REPO_ROOT/hardware/overlay/." "$MNT/"
  if [[ -f "$MNT/etc/astra-cm1406/port-version" ]]; then
    sed -i "s/__ASTRA_CM1406_VERSION__/$PORT_VERSION/g" "$MNT/etc/astra-cm1406/port-version"
  fi
  sync
else
  echo "[!] hardware/overlay absent du clone : overlay du tarball rootfs conserve tel quel." >&2
fi

# Terrain 16 (demande utilisateur) : l'installation DE 0 masque la carte
# Wi-Fi par defaut (meme traitement que scripts/terminal-mode.sh) :
# l'assistant ne voit aucune carte, ne bloque plus sur la connexion,
# et le terminal est accessible des le 1er demarrage. Annulation :
# scripts/fix-wifi.sh. Opt-out pour retrouver l'installation classique :
# CM1406_UNMASK_WIFI=1 avant de lancer install.sh.
MASK_WIFI=0
if (( DRY_RUN )); then
  echo "== [dry-run] carte Wi-Fi serait masquee (blacklist mt7925e, pas de supplicant)."
elif [[ "${CM1406_UNMASK_WIFI:-0}" == "1" ]]; then
  echo "== CM1406_UNMASK_WIFI=1 : carte Wi-Fi NON masquee (installation classique)."
else
  MASK_WIFI=1
  rm -f "$MNT/System/Library/Astra/services/wpa-supplicant.service"
  mkdir -p "$MNT/etc/modprobe.d" "$MNT/etc/NetworkManager/conf.d"
  printf '%s\n' "# Mode terminal (terrain 16) : carte Wi-Fi masquee des l'installation de 0." \
    "# Supprimee automatiquement par fix-wifi.sh." "blacklist mt7925e" \
    > "$MNT/etc/modprobe.d/blacklist-cm1406.conf"
  [[ -f "$MNT/etc/modules-load.d/astra-cm1406.conf" ]] \
    && sed -i '/^mt7925e$/d' "$MNT/etc/modules-load.d/astra-cm1406.conf" || true
  printf '%s\n' "# Mode terminal (terrain 16) : Wi-Fi non gere par NetworkManager." \
    "[keyfile]" "unmanaged-devices=interface-name:wlan*,interface-name:wl*" \
    > "$MNT/etc/NetworkManager/conf.d/zz-cm1406-terminal.conf"
  echo "== Carte Wi-Fi MASQUEE pour le 1er demarrage (terminal accessible ; fix-wifi.sh pour demasquer)."
  echo "== Apres le 1er demarrage, activer le Wi-Fi depuis un terminal Astra : sudo /usr/local/libexec/cm1406/cm1406-wifi-unmask"
fi

if (( DRY_RUN )); then
  echo "== [dry-run] iw serait recupere si absent du rootfs."
elif (( MASK_WIFI )); then
  echo "== iw non provisionne (carte masquee au 1er demarrage)."
else
  provision_iw "$MNT"
fi

provision_gpu() { # racine du rootfs assemblee $1 — pilotes GPU permux (terrain 37)
  # Mesa 26.3 (panfrost OpenGL ameliore + panvk Vulkan experimental +
  # VAAPI MT8189) depuis le depot APT permux, comme au build CI
  # (embed_gpu). Non bloquant : en cas d'echec, le Mesa Debian du
  # rootfs reste en place et le bureau demarre quand meme.
  echo "== Telechargement des pilotes GPU permux (Mesa 26.3 pour Mali-G57)..."
  python3 "$REPO_ROOT/tools/permux_gpu.py" install "$1" \
    || echo "[!] GPU permux non installee : Mesa Debian conserve." >&2
}

if (( DRY_RUN )); then
  echo "== [dry-run] pilotes GPU permux provisionnes si absents du rootfs."
elif [[ ! -f "$MNT/usr/lib/permux/gl/lib/libEGL_mesa.so.0" ]]; then
  provision_gpu "$MNT"
else
  echo "== Pilotes GPU permux deja presents dans le rootfs (tarball a jour)."
fi

ROOT_PARTUUID="$(blkid -s PARTUUID -o value "$part2" 2>/dev/null || true)"
[[ -n "$ROOT_PARTUUID" ]] || ROOT_PARTUUID="$(cgpt show -i 2 -u "$DEV")"
printf 'PARTUUID=%s / ext4 defaults,noatime 0 1\n' "$ROOT_PARTUUID" > "$MNT/etc/fstab"

mkdir -p "$MNT/var/lib/astra-cm1406" "$MNT/etc/astra-cm1406"
{
  echo "port_version=$PORT_VERSION"
  echo "date=$(date -u +%FT%TZ)"
  echo "kernel_chromeos=$KVER"
  echo "rootfs=$ROOTFS_NAME"
  echo "rootfs_sha256=${ROOTFS_SHA256:-inconnu}"
  echo "partuuid=$ROOT_PARTUUID"
} > "$MNT/var/lib/astra-cm1406/installed.txt"
echo "$KVER" > "$MNT/etc/astra-cm1406/install-kernel.txt"
sync

# Controles de coherance avant d'ecrire le noyau.
# PIEGE : /sbin/init du rootfs Astra est un lien symbolique ABSOLU vers
# /System/Core/astra-init. Teste depuis ChromeOS avec -e, il se resout
# contre la racine de ChromeOS (ou /System/... n'existe pas) et parait
# "manquant" alors qu'il est parfait une fois le rootfs monte en racine.
# On verifie donc l'existence du lien lui-meme (-L), pas sa cible cote hote ;
# la cible, elle, est controlee juste ci-dessous par son vrai chemin.
rootfs_init_present() {
  local mnt="$1"
  [[ -e "$mnt/sbin/init" || -L "$mnt/sbin/init" \
     || -e "$mnt/usr/sbin/init" || -L "$mnt/usr/sbin/init" ]]
}
rootfs_init_present "$MNT" || die "Rootfs anormal : /sbin/init manquant."
[[ -x "$MNT/System/Core/astra-init" ]] || die "Rootfs anormal : /System/Core/astra-init manquant ou non executable."
[[ -x "$MNT/System/Core/sysboard" ]] || die "Rootfs anormal : /System/Core/sysboard manquant ou non executable."
[[ -f "$MNT/System/Library/Astra/services/astrad.service" ]] || die "Rootfs anormal : service astrad manquant."
echo "== Rootfs verifie : astra-init, bureau et services presents ; noyau $KVER en place."

# --- Noyau sur p1 -------------------------------------------------------------
echo "== Ecriture du noyau signe sur $part1..."
dd if="$KERNEL_TMP_DIR/kernel.bin" of="$part1" bs=1M conv=fsync status=progress
sync
echo "== Relecture et verification..."
ksize="$(stat -c %s "$KERNEL_TMP_DIR/kernel.bin")"
dd if="$part1" of="$KERNEL_TMP_DIR/readback.bin" bs=1M count=$(( (ksize + 1048575) / 1048576 )) status=none
head -c "$ksize" "$KERNEL_TMP_DIR/readback.bin" > "$KERNEL_TMP_DIR/readback.trim"
[[ "$(md5sum < "$KERNEL_TMP_DIR/readback.trim" | awk '{print $1}')" == "$(md5sum < "$KERNEL_TMP_DIR/kernel.bin" | awk '{print $1}')" ]] \
  || die "La relecture du noyau differe de ce qui a ete ecrit. Essayez un autre port USB ou une autre cle."
futility vbutil_kernel --verify "$KERNEL_TMP_DIR/readback.trim" >/dev/null || die "Le noyau sur $part1 ne verifie pas."
cgpt add -i 1 -S 1 -T 1 -P 15 "$DEV"
cgpt show "$DEV"
sync
mark_done complete
RESUMABLE=0

umount "$MNT" || true
rmdir "$MNT" 2>/dev/null || true

cat <<EOF
==========================================================
[+] Cle USB prete : $DEV   (astra-cm1406 v$PORT_VERSION)

Demarrer dessus :
 1. Laissez la cle branchee, eteignez puis rallumez le Chromebook.
 2. A l'ecran "verification OS desactivee", Ctrl+U (ou "Boot from external disk").
 3. Attendez 1-2 minutes : l'ecran de demarrage Astra puis l'assistant
    de configuration AstraOS apparaissent (c'est le premier demarrage
    normal d'astraOS : langue, reseau, compte...).

Notes :
 - ChromeOS reste intact sur le stockage interne. Cle retiree = ChromeOS.
 - Le Wi-Fi peut etre a choisir dans l'assistant Astra (aucun mot de passe
   n'a ete demande par l'installeur : le compte se cree dans l'assistant).
 - Ecran noir ou bloque apres 3 minutes : eteignez, revenez dans ChromeOS
   (Ctrl+D) et lancez  sudo bash scripts/check-usb.sh
   Pour forcer le rendu logiciel :  sudo bash scripts/set-cmdline.sh $DEV --basic
 - Apres une mise a jour ChromeOS si la cle ne demarre plus :
   sudo bash scripts/repair-boot.sh
 - Ne lancez PAS la "mise a jour systeme" d'astraOS sur cette cle :
   elle ecritrait une partition EFI/Limine que ce materiel ne peut pas
   demarrer. Regenerez la cle avec cet installeur (voir README).
==========================================================
EOF
