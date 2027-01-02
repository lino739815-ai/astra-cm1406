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
                          Un fichier local est utilise tel quel.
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
CORE_TOOLS=(cgpt futility crossystem rootdev awk)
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

# Terrain 38 : aucune verification SHA256 dans l'installateur (demande
# utilisateur : les controles bloquants etaient penibles sur mauvaise
# connexion). Un tarball local present est utilise tel quel ; en
# telechargement, curl --fail + la reprise a l'octet pres suffisent.

get_rootfs() {
  local attempt stalled before after rc cand
  if [[ -n "$ROOTFS_SOURCE" && "$ROOTFS_SOURCE" != http* ]]; then
    [[ -f "$ROOTFS_SOURCE" ]] || die "Archive rootfs introuvable : $ROOTFS_SOURCE"
    ROOTFS_FILE="$ROOTFS_SOURCE"; ROOTFS_NAME="$(basename "$ROOTFS_SOURCE")"
    return 0
  fi
  if [[ -n "$ROOTFS_SOURCE" ]]; then ROOTFS_URL="$ROOTFS_SOURCE"; fi
  ROOTFS_FILE="$DL_DIR/$ROOTFS_NAME"
  if (( DRY_RUN )); then
    if [[ -s "$ROOTFS_FILE" ]]; then
      echo "   [dry-run] rootfs deja telecharge : $ROOTFS_FILE ($(stat -c %s "$ROOTFS_FILE") octets)"
    else
      echo "   [dry-run] telechargerait $ROOTFS_URL"
    fi
    return 0
  fi
  mkdir -p "$DL_DIR"
  if [[ -s "$ROOTFS_FILE" ]]; then
    echo "== Rootfs deja telecharge : $ROOTFS_FILE"
    return 0
  fi
  # Terrain 17 : tarball deja present sur la machine (depot, dossier
  # courant, Telechargements ChromeOS) => ZERO telechargement.
  for cand in "$REPO_ROOT/$ROOTFS_NAME" "$PWD/$ROOTFS_NAME" \
              "/home/chronos/user/Downloads/$ROOTFS_NAME" "$HOME/Downloads/$ROOTFS_NAME"; do
    if [[ -s "$cand" ]]; then
      echo "== Rootfs local trouve (aucun telechargement) : $cand"
      ROOTFS_FILE="$cand"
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
  # Terrain 17 : boucle de reprise AUTOMATIQUE jusqu'a completion (une
  # mauvaise connexion ne demande plus de relances manuelles ; le
  # fichier partiel est conserve entre les tentatives et entre les
  # executions). Abandon seulement si plus aucun progres.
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
    # curl --fail : rc==0 = transfert complet ; 404 = rc 22, immediat.
    if (( rc == 0 )); then
      echo "== Telechargement termine (tentative $attempt) : $ROOTFS_FILE"
      break
    fi
    if (( rc == 22 )); then
      die "Le serveur repond 404 pour $ROOTFS_URL : la release rootfs-v${PORT_VERSION} n'existe pas encore (le workflow build-rootfs n'a pas publie de rootfs pour cette version), ou l'URL est fausse. Solutions : lancer le workflow build-rootfs du depot (tag rootfs-v${PORT_VERSION}), ou telecharger le .tar.gz et relancer avec : sudo bash install.sh --rootfs ~/MyFiles/Downloads/<archive>.tar.gz"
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
}
get_rootfs

# --- Terrain 55 : mode double slot (acceleration graphique) -----------------
# Le noyau ChromeOS signe tient le Mali-G57 via le DDK ARM proprio
# (terrain 54) : Mesa panfrost ne peut pas accelerer dessus. Si le
# tarball embarque le noyau mainline permux (panfrost, prouve sur
# CM1406 par permuxlinux), l'installateur partitionne en DEUX slots
# noyau de 128 Mio : p1 = permux en slot d'essai (priorite 15, essais
# limites), p2 = noyau ChromeOS signe en repli garanti, p3 = racine.
# Toute preparation permux qui echoue degrade en install ChromeOS
# seule sur ce layout : jamais de cle brickee. La detection se fait
# AVANT le partitionnement (le layout en depend) et est memorisee
# dans l'etat pour la reprise.
PERMUX_MODE=0
if (( RESUMING )) && [[ -n "$(state_get PERMUX_MODE)" ]]; then
  PERMUX_MODE="$(state_get PERMUX_MODE)"
else
  if [[ -f "$ROOTFS_FILE" ]] && bsdtar -tf "$ROOTFS_FILE" 2>/dev/null \
       | grep -q 'boot/permux-kernel/Image$'; then
    PERMUX_MODE=1
  fi
  state_set PERMUX_MODE "$PERMUX_MODE"
fi
if (( PERMUX_MODE )); then
  ROOT_IDX=3
  ROOT_START_SECTORS=532480
  PART_PROGRAMME="p1 noyau permux 128 Mio (KERN-A, essai), p2 noyau ChromeOS 128 Mio (KERN-B, repli), p3 racine (ASTRA) — EFFACE la cle"
else
  ROOT_IDX=2
  ROOT_START_SECTORS=139264
  PART_PROGRAMME="p1 noyau 64 Mio (KERN-A), p2 racine (ASTRA) — EFFACE la cle"
fi
part_root="$(ac_part "$DEV" "$ROOT_IDX")"
echo "== Mode d'installation : $( (( PERMUX_MODE )) && echo 'double slot (terrain 55, GPU panfrost)' || echo 'mono-noyau ChromeOS (historique)' )"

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
if (( PERMUX_MODE )); then
  (( $(stat -c %s "$KERNEL_TMP_DIR/kernel.bin") <= 128 * 1024 * 1024 )) \
    || die "Noyau ChromeOS signe trop grand pour un slot de 128 Mio."
else
  (( $(stat -c %s "$KERNEL_TMP_DIR/kernel.bin") <= 64 * 1024 * 1024 )) \
    || die "Noyau signe trop grand pour la partition p1 de 64 Mio."
fi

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
  echo "== Partitionnement de $DEV (GPT ChromeOS)..."
  release_stick
  state_del STEP_extract STEP_inject STEP_complete
  total_sectors="$(blockdev --getsz "$DEV")"
  (( total_sectors > ROOT_START_SECTORS + 4 * 2097152 )) \
    || die "Cle trop petite (il faut environ 4 Gio pour le systeme ; 16 Gio recommande)."
  wipe_from="$ROOT_START_SECTORS"
  dd if=/dev/zero of="$DEV" bs=512 seek="$wipe_from" count=8192 conv=notrunc,fsync status=none 2>/dev/null || true
  cgpt create "$DEV"
  cgpt boot -p "$DEV"
  if (( PERMUX_MODE )); then
    # Terrain 55 : deux slots noyau de 128 Mio (262144 secteurs).
    # p1 = permux (essai), p2 = ChromeOS (repli garanti), p3 = racine.
    cgpt add -i 1 -t kernel -b 8192 -s 262144 -l KERN-A -S 1 -T 1 -P 15 "$DEV"
    cgpt add -i 2 -t kernel -b 270336 -s 262144 -l KERN-B -S 1 -T 0 -P 10 "$DEV"
    cgpt add -i 3 -t data -b 532480 -s $((total_sectors - 532480 - 2048)) -l ASTRA "$DEV"
  else
    cgpt add -i 1 -t kernel -b 8192 -s 131072 -l KERN-A -S 1 -T 1 -P 15 "$DEV"
    cgpt add -i 2 -t data -b 139264 -s $((total_sectors - 139264 - 2048)) -l ASTRA "$DEV"
  fi
  expected2=$((total_sectors - ROOT_START_SECTORS - 2048))
  size2=0
  for _ in 1 2 3 4 5; do
    sync
    if command -v partx >/dev/null 2>&1; then partx -u "$DEV" 2>/dev/null || true
    elif command -v partprobe >/dev/null 2>&1; then partprobe "$DEV" 2>/dev/null || true
    else blockdev --rereadpt "$DEV" 2>/dev/null || true; fi
    sleep 1
    size2="$(blockdev --getsz "$part_root" 2>/dev/null || echo 0)"
    (( size2 >= expected2 - 4096 )) && break
    unmount_all || true
    sleep 2
  done
  cgpt show "$DEV"
  (( size2 >= expected2 - 4096 )) \
    || die "Le noyau voit encore l'ancienne table ($part_root = $size2 secteurs au lieu de ~$expected2). Debranchez/rebranchez la cle sans ouvrir le Files app, puis relancez."
  state_set STICK_PARTUUID "$(cgpt show -i "$ROOT_IDX" -u "$DEV" | tr '[:upper:]' '[:lower:]')"
  mark_done partition
fi
[[ -b "$part1" && -b "$part_root" ]] || die "Partitions $part1 / $part_root absentes. Debranchez/rebranchez la cle puis relancez."

STICK_MARK_REL="var/lib/astra-cm1406/install-extracted"
if (( RESUMING )) && step_done extract; then
  echo "== [reprise] Rootfs deja extrait ; montage de $part_root."
  release_stick
  mkdir -p "$MNT"
  mount "$part_root" "$MNT"
  [[ -f "$MNT/$STICK_MARK_REL" ]] \
    || die "L'etat dit que le rootfs est extrait, mais la cle ne porte pas la marque. Recommencez sans reprise (repondre non a la reprise)."
else
  echo "== Formatage de $part_root en ext4 (etiquette ASTRA)..."
  state_del STEP_extract STEP_inject STEP_complete
  release_stick
  mkfs.ext4 -F -L ASTRA "$part_root"
  mkdir -p "$MNT"
  mount "$part_root" "$MNT"
  echo "== Extraction du rootfs astra-cm1406..."
  bsdtar -xpf "$ROOTFS_FILE" -C "$MNT"
  sync
  mkdir -p "$MNT/$(dirname "$STICK_MARK_REL")"
  date -u +%FT%TZ > "$MNT/$STICK_MARK_REL"
  sync
  mark_done extract
fi

# Terrain 46 : les tarballs anciens (empaquetes avant --owner=0) et
# l'extraction peuvent livrer des repertoires de premier niveau
# appartenant a l'utilisateur du builder (constat appareil : /etc
# owned by 1000 -> polkitd refuse de charger ses regles,
# canonicalisation 'unsafe path transition', et le join Wi-Fi des
# Reglages est refuse). On impose root:root sur l'inode des
# repertoires standard de l'image (non recursif : les fichiers
# conservent leurs proprietaires de paquet).
for d in etc usr var boot root home srv opt mnt media tmp System; do
  [[ -d "$MNT/$d" && ! -L "$MNT/$d" ]] && chown root:root "$MNT/$d" 2>/dev/null || true
done

# Terrain 47 : /etc/polkit-1/rules.d doit etre lisible par le daemon
# polkitd (utilisateur polkitd apres chute de privileges) : un
# repertoire en 750 root:root (constat appareil, mkdir sous umask
# 027) rend les regles illisibles -> aucune autorisation pour la
# session (join Wi-Fi GUI refuse, pkcheck rc=2 malgre polkitd et
# /etc corriges).
mkdir -p "$MNT/etc/polkit-1/rules.d"
chown root:root "$MNT/etc/polkit-1" "$MNT/etc/polkit-1/rules.d"
chmod 0755 "$MNT/etc/polkit-1" "$MNT/etc/polkit-1/rules.d"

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

# Terrain 40 (demande utilisateur : tout par les Reglages, rien par le
# terminal) : l'installation de 0 ne masque PLUS la carte Wi-Fi par
# defaut. L'assistant amont ne piege plus personne : sans reseau, le
# bouton "Plus tard" apparait apres 30 s sur la page Wi-Fi (setup.rs,
# ALONE=30) et la connexion se fait ensuite dans les Reglages.
# L'ancien masquage mode terminal (terrain 16) reste disponible via
# CM1406_MASK_WIFI=1 ; CM1406_UNMASK_WIFI=1 est toujours accepte
# (compat, c'est le defaut).
MASK_WIFI=0
if [[ "${CM1406_MASK_WIFI:-0}" == "1" ]]; then
  MASK_WIFI=1
fi
if (( DRY_RUN )); then
  if (( MASK_WIFI )); then
    echo "== [dry-run] carte Wi-Fi serait masquee (CM1406_MASK_WIFI=1 : blacklist mt7925e, pas de supplicant)."
  else
    echo "== [dry-run] carte Wi-Fi presente des l'installation (assistant + Reglages GUI, terrain 40)."
  fi
elif (( MASK_WIFI )); then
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
  echo "== Carte Wi-Fi MASQUEE (CM1406_MASK_WIFI=1) pour le 1er demarrage (terminal accessible ; fix-wifi.sh pour demasquer)."
  echo "== Apres le 1er demarrage, activer le Wi-Fi depuis un terminal Astra : sudo /usr/local/libexec/cm1406/cm1406-wifi-unmask"
else
  echo "== Carte Wi-Fi presente des l'installation : association via l'assistant ou les Reglages, aucun terminal requis."
fi

if (( DRY_RUN )); then
  echo "== [dry-run] iw serait recupere si absent du rootfs."
elif (( MASK_WIFI )); then
  echo "== iw non provisionne (carte masquee au 1er demarrage)."
else
  provision_iw "$MNT"
fi

provision_mesa() { # racine du rootfs assemblee $1 — Mesa maison (terrain 56)
  # Notre Mesa compile en CI depuis les sources upstream/Debian
  # (release mesa-v0.1.0) — JAMAIS les binaires permux (retires au
  # terrain 56, demande utilisateur). Non bloquant : en cas d'echec,
  # le Mesa Debian du rootfs reste en place (panfrost y est deja
  # present ; il accelere sous le noyau d'essai terrain 55).
  local mesa_url="https://github.com/lino739815-ai/astra-cm1406/releases/download/mesa-v0.1.0/astra-mesa-v0.1.0.tar.gz"
  echo "== Telechargement du Mesa maison (release mesa-v0.1.0)..."
  local tmp="$1/var/tmp/astra-mesa.tar.gz"
  mkdir -p "$(dirname "$tmp")"
  if curl -fsSL --retry 3 -o "$tmp" "$mesa_url" && bsdtar -xpf "$tmp" -C "$1"; then
    echo "   Mesa maison installe : $(cat "$1/usr/share/astra-cm1406/mesa-ours.version" 2>/dev/null || echo '?')"
  else
    echo "[!] Mesa maison non telecharge : Mesa Debian conserve (panfrost present)." >&2
  fi
  rm -f "$tmp"
}

if (( DRY_RUN )); then
  echo "== [dry-run] Mesa maison provisionne si absent du rootfs."
elif [[ ! -f "$MNT/usr/share/astra-cm1406/mesa-ours.version" ]]; then
  provision_mesa "$MNT"
else
  echo "== Mesa maison deja present dans le rootfs ($(cat "$MNT/usr/share/astra-cm1406/mesa-ours.version" 2>/dev/null))."
fi

ROOT_PARTUUID="$(blkid -s PARTUUID -o value "$part_root" 2>/dev/null || true)"
[[ -n "$ROOT_PARTUUID" ]] || ROOT_PARTUUID="$(cgpt show -i "$ROOT_IDX" -u "$DEV")"
printf 'PARTUUID=%s / ext4 defaults,noatime 0 1\n' "$ROOT_PARTUUID" > "$MNT/etc/fstab"

mkdir -p "$MNT/var/lib/astra-cm1406" "$MNT/etc/astra-cm1406"
{
  echo "port_version=$PORT_VERSION"
  echo "date=$(date -u +%FT%TZ)"
  echo "kernel_chromeos=$KVER"
  echo "rootfs=$ROOTFS_NAME"
  echo "rootfs_bytes=$(stat -c %s "$ROOTFS_FILE" 2>/dev/null || echo inconnu)"
  echo "partuuid=$ROOT_PARTUUID"
  if [[ -f "$MNT/boot/permux-kernel/kver" ]]; then
    echo "kernel_permux=$(cat "$MNT/boot/permux-kernel/kver")"
    echo "kernel_slots=permux:p1(trial) chromeos:p2(fallback)"
  fi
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

# --- Terrain 55 : slot d'essai noyau permux (panfrost) ----------------------
# Toute erreur ici degrade en noyau ChromeOS seul (appelee en contexte
# conditionnel : set -e est suspendu dans le corps de la fonction).
prepare_permux_kernel() { # $1 = racine du rootfs montee ; produit $KERNEL_TMP_DIR/permux.bin
  local mnt="$1" pk="$mnt/boot/permux-kernel"
  [[ -f "$pk/Image" && -f "$pk/kver" ]] || return 1
  local kver
  kver="$(cat "$pk/kver")"
  [[ -d "$mnt/usr/lib/modules/$kver" ]] \
    || { echo "   [permux] modules $kver absents du rootfs" >&2; return 1; }
  [[ -x "$mnt/usr/sbin/update-initramfs" ]] \
    || { echo "   [permux] update-initramfs absent du rootfs (outils Debian non integres au build)" >&2; return 1; }
  [[ -x "$mnt/usr/bin/mkimage" ]] \
    || { echo "   [permux] mkimage absent du rootfs (u-boot-tools non integre au build)" >&2; return 1; }
  local dtbname=""
  dtbname="$(python3 "$REPO_ROOT/tools/permux_kernel.py" select-dtb "$pk/dtb" /proc/device-tree 2>/dev/null)" || dtbname=""
  [[ -n "$dtbname" && -f "$pk/dtb/$dtbname" ]] \
    || { echo "   [permux] aucun DTB compatible avec cet appareil" >&2; return 1; }
  echo "== Noyau permux $kver : DTB $dtbname ; generation de l'initrd en chroot arm64 natif..."

  local initrd_rel="boot/initrd-permux.img"
  rm -f "$mnt/$initrd_rel"
  mount --bind /dev "$mnt/dev" 2>/dev/null || return 1
  mount --bind /proc "$mnt/proc" 2>/dev/null || { umount "$mnt/dev" 2>/dev/null || true; return 1; }
  mount --bind /sys "$mnt/sys" 2>/dev/null || true
  local ok=1
  chroot "$mnt" /usr/sbin/update-initramfs -c -k "$kver" -o "/$initrd_rel" || ok=0
  if (( ok )) && [[ -f "$mnt/$initrd_rel" ]] \
       && (( $(stat -c %s "$mnt/$initrd_rel") > 70 * 1024 * 1024 )); then
    # MODULES=most du .deb : tous les modules, trop volumineux pour le
    # slot de 128 Mio avec le noyau (~33 Mio). Liste explicite stockage.
    echo "   [permux] initrd complet trop volumineux : regeneration en liste explicite..."
    mkdir -p "$mnt/etc/initramfs-tools/conf.d"
    printf 'MODULES=list\n' > "$mnt/etc/initramfs-tools/conf.d/astra-permux-modules.conf"
    local modfile="$mnt/etc/initramfs-tools/modules"
    touch "$modfile"
    if ! grep -q 'astra-permux-storage' "$modfile"; then
      {
        echo "# astra-permux-storage (terrain 55 : racine USB/eMMC)"
        for m in ext4 jbd2 mbcache crc32c_generic mmc_core mmc_block \
                 sdhci sdhci_mtk sdhci_pltfm sd_mod sr_mod scsi_mod \
                 xhci_hcd xhci_pci xhci_plat_hcd ehci_hcd ehci_pci \
                 uas usb_storage nvme nvme_core; do
          echo "$m"
        done
      } >> "$modfile"
    fi
    rm -f "$mnt/$initrd_rel"
    chroot "$mnt" /usr/sbin/update-initramfs -c -k "$kver" -o "/$initrd_rel" || ok=0
  fi

  # FIT (mono-DTB, cle de cet appareil) assemble en chroot pour les
  # bibliotheques Debian du rootfs, puis signe avec nos devkeys.
  local stage_rel="tmp/permux-stage"
  if (( ok )); then
    mkdir -p "$mnt/$stage_rel"
    cp "$pk/Image" "$mnt/$stage_rel/Image"
    cp "$mnt/$initrd_rel" "$mnt/$stage_rel/initrd.img"
    cp "$pk/dtb/$dtbname" "$mnt/$stage_rel/device.dtb"
    python3 "$REPO_ROOT/tools/permux_kernel.py" its \
      "/$stage_rel/Image" "/$stage_rel/initrd.img" "/$stage_rel/device.dtb" \
      "$mnt/$stage_rel/fit.its" || ok=0
    (( ok )) && chroot "$mnt" /usr/bin/mkimage -f "/$stage_rel/fit.its" \
      "/$stage_rel/fit.itb" >/dev/null || ok=0
  fi
  umount "$mnt/sys" 2>/dev/null || true
  umount "$mnt/proc" 2>/dev/null || true
  umount "$mnt/dev" 2>/dev/null || true
  (( ok )) || { echo "   [permux] generation initrd/FIT en echec" >&2; return 1; }
  [[ -f "$mnt/$stage_rel/fit.itb" ]] || { echo "   [permux] FIT non produit" >&2; return 1; }
  cp "$mnt/$stage_rel/fit.itb" "$KERNEL_TMP_DIR/permux-fit.itb"
  rm -rf "$mnt/$stage_rel"
  (( $(stat -c %s "$KERNEL_TMP_DIR/permux-fit.itb") <= 120 * 1024 * 1024 )) \
    || { echo "   [permux] FIT trop grand pour un slot de 128 Mio" >&2; return 1; }

  # Cmdline du slot 1 : la racine est ROOT_IDX-1 partitions plus loin.
  local upstream=""
  [[ -f "$pk/cmdline.upstream" ]] && upstream="$(cat "$pk/cmdline.upstream")"
  printf '%s\n' "console= loglevel=7 init=/sbin/init root=PARTUUID=%U/PARTNROFF=$((ROOT_IDX - 1)) rootwait rw net.ifnames=0 lsm=capability,landlock,yama,bpf cpuidle.governor=teo irqchip.gicv3_pseudo_nmi=1 cfg80211.ieee80211_regdom=FR $upstream" \
    > "$KERNEL_TMP_DIR/permux-cmdline"
  # Le FIT tient lieu de vmlinuz : depthcharge sait l'ouvrir (kernel +
  # ramdisk + fdt). vtbuild (permux) n'est pas disponible ici.
  futility vbutil_kernel --pack "$KERNEL_TMP_DIR/permux.bin" \
    --keyblock "$KB" --signprivate "$SK" --version 1 \
    --vmlinuz "$KERNEL_TMP_DIR/permux-fit.itb" \
    --config "$KERNEL_TMP_DIR/permux-cmdline" --flags 0 \
    || { echo "   [permux] signature du FIT impossible" >&2; return 1; }
  futility vbutil_kernel --verify "$KERNEL_TMP_DIR/permux.bin" >/dev/null \
    || { echo "   [permux] FIT signe qui ne se verifie pas" >&2; return 1; }
  (( $(stat -c %s "$KERNEL_TMP_DIR/permux.bin") <= 128 * 1024 * 1024 )) \
    || { echo "   [permux] blob signe trop grand pour un slot de 128 Mio" >&2; return 1; }
  printf 'permux_slot=1\nchromeos_slot=2\npermux_kver=%s\n' "$kver" \
    > "$mnt/etc/astra-cm1406/kernel-slots.txt"
  echo "== Slot d'essai permux pret : Image + $dtbname + initrd, signe devkeys."
  return 0
}

write_kernel_slot() { # $1 = index GPT, $2 = peripherique, $3 = blob signe
  local idx="$1" dev="$2" blob="$3"
  echo "== Ecriture du noyau signe sur $dev (slot $idx)..."
  dd if="$blob" of="$dev" bs=1M conv=fsync status=progress
  sync
  echo "== Relecture et verification..."
  local ksize
  ksize="$(stat -c %s "$blob")"
  dd if="$dev" of="$KERNEL_TMP_DIR/readback.bin" bs=1M count=$(( (ksize + 1048575) / 1048576 )) status=none
  head -c "$ksize" "$KERNEL_TMP_DIR/readback.bin" > "$KERNEL_TMP_DIR/readback.trim"
  [[ "$(md5sum < "$KERNEL_TMP_DIR/readback.trim" | awk '{print $1}')" == "$(md5sum < "$blob" | awk '{print $1}')" ]] \
    || die "La relecture du noyau sur $dev differe de ce qui a ete ecrit. Essayez un autre port USB ou une autre cle."
  futility vbutil_kernel --verify "$KERNEL_TMP_DIR/readback.trim" >/dev/null || die "Le noyau sur $dev ne verifie pas."
}

# --- Ecriture des noyaux sur les slots --------------------------------------
PERMUX_OK=0
if (( PERMUX_MODE )); then
  echo "== Preparation du slot d'essai permux (terrain 55)..."
  if prepare_permux_kernel "$MNT"; then
    PERMUX_OK=1
  else
    echo "[!] Preparation permux impossible : repli noyau ChromeOS seul (la cle demarre quand meme)." >&2
  fi
fi

if (( PERMUX_MODE && PERMUX_OK )); then
  # Repli garanti d'abord (p2, PARTNROFF=1 deja dans kernel.bin), puis
  # l'essai permux (p1). Le firmware tente p1 ; s'il echoue 3 fois, il
  # demarre p2 automatiquement. Promotion de p1 apres 1 minute de
  # session bureau sous le noyau permux (service cm1406-kernel-check).
  write_kernel_slot 2 "$part2" "$KERNEL_TMP_DIR/kernel.bin"
  write_kernel_slot 1 "$part1" "$KERNEL_TMP_DIR/permux.bin"
  cgpt add -i 1 -S 0 -T 3 -P 15 "$DEV"
  cgpt add -i 2 -S 1 -T 0 -P 10 "$DEV"
elif (( PERMUX_MODE )); then
  # Degrade sur layout double slot : ChromeOS sur p1, cmdline adaptee
  # a la racine p3 (PARTNROFF adapte), p2 desactive.
  printf '%s\n' "$(printf '%s' "$CMDLINE_BASE" | sed "s/PARTNROFF=1/PARTNROFF=$((ROOT_IDX - 1))/")" \
    > "$KERNEL_TMP_DIR/cmdline-dual"
  futility vbutil_kernel --repack "$KERNEL_TMP_DIR/kernel-dual.bin" \
    --oldblob "$KERNEL_TMP_DIR/stock.bin" --keyblock "$KB" --signprivate "$SK" \
    --config "$KERNEL_TMP_DIR/cmdline-dual" --flags 0 \
    || die "Re-signature degradee impossible."
  futility vbutil_kernel --verify "$KERNEL_TMP_DIR/kernel-dual.bin" >/dev/null \
    || die "Noyau degrade invalide."
  write_kernel_slot 1 "$part1" "$KERNEL_TMP_DIR/kernel-dual.bin"
  cgpt add -i 1 -S 1 -T 1 -P 15 "$DEV"
  cgpt add -i 2 -S 0 -T 0 -P 0 "$DEV"
else
  write_kernel_slot 1 "$part1" "$KERNEL_TMP_DIR/kernel.bin"
  cgpt add -i 1 -S 1 -T 1 -P 15 "$DEV"
fi
cgpt show "$DEV"
sync
mark_done complete
RESUMABLE=0

umount "$MNT" || true
rmdir "$MNT" 2>/dev/null || true

if (( PERMUX_MODE && PERMUX_OK )); then
  cat <<EOF
[Rappel terrain 55 : acceleration graphique]
 - Le slot p1 (noyau permux + panfrost) part en ESSAI : 3 demarrages
   pour se valider. Apres 1 minute de session bureau sous ce noyau,
   le service cm1406-kernel-check le promeut definitivement.
 - Si le firmware echoue 3 fois sur p1, il demarre automatiquement
   le noyau ChromeOS (p2) : la cle n'est jamais brickee.
 - Pour forcer ChromeOS tout de suite (depuis ChromeOS VT2) :
       sudo cgpt add -i 1 -P 0 $DEV
 - Panfrost OK ? Dans l'assistant Astra / un terminal :
       glxinfo 2>/dev/null | grep -i -m1 "renderer|panfrost"
       ls /dev/dri/
EOF
fi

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
