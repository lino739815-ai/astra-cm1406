#!/bin/bash
# Reecrit le noyau signe de la cle astra-cm1406 avec une autre ligne de
# commande (ou la meme, pour diagnostic). A lancer depuis ChromeOS VT2.
#
#   sudo bash scripts/set-cmdline.sh /dev/sdX --normal   demarrage normal
#   sudo bash scripts/set-cmdline.sh /dev/sdX --basic    GPU desactive :
#                                                        rendu logiciel force
#                                                        (astra.graphics=basic)
#   sudo bash scripts/set-cmdline.sh /dev/sdX --debug    + delai racine, panic
#   sudo bash scripts/set-cmdline.sh /dev/sdX --same     noyau stock tel quel
#                                                        (le demarrage echoue
#                                                        apres quelques sec. —
#                                                        diagnostic uniquement)
set -euo pipefail

die() { echo "[-] $*" >&2; exit 1; }

DEV="${1:-}"; MODE="${2:-}"
[[ -b "$DEV" && "$MODE" =~ ^--(normal|basic|debug|same)$ ]] \
  || die "Usage : sudo bash $0 /dev/sdX --normal|--basic|--debug|--same"
[[ $EUID -eq 0 ]] || die "Lancez en root (sudo, depuis VT2)."

for c in futility dd cgpt rootdev lsblk; do
  command -v "$c" >/dev/null 2>&1 || die "Commande manquante : $c"
done
[[ "$DEV" != "$(rootdev -s -d)" ]] || die "$DEV est le disque ChromeOS en cours."
case "$DEV" in *mmcblk*) die "$DEV ressemble au stockage interne." ;; esac
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
. "$ROOT_DIR/scripts/lib-chromeos.sh"
ac_is_safe_usb_disk "$DEV" || die "Refus : $DEV n'est pas une cle USB sure (voir ci-dessus)."
ac_is_astra_stick "$DEV" \
  || die "$DEV n'est pas une cle installee par astra-cm1406 (p1 noyau + racine etiquettee ASTRA)."

# Terrain 55 : en double slot, p1/p2 sont les noyaux et la racine est
# p3 ; PARTNROFF vaut alors 2 pour le slot 1 (ici toujours la cible,
# priorite maximale). En mode historique (racine p2), PARTNROFF=1.
ROOT_IDX="$(ac_astra_root_index "$DEV")"
PARTNROFF=$((ROOT_IDX - 1))
P1="$(ac_part "$DEV" 1)"; P2="$(ac_part "$DEV" "$ROOT_IDX")"
[[ -b "$P1" && -b "$P2" ]] || die "Partitions $P1 / $P2 absentes."

BASE="console= loglevel=7 init=/sbin/init root=PARTUUID=%U/PARTNROFF=$PARTNROFF rootwait rw noinitrd net.ifnames=0 lsm=capability,landlock,yama,bpf cpuidle.governor=teo irqchip.gicv3_pseudo_nmi=1 cfg80211.ieee80211_regdom=FR"
case "$MODE" in
  --debug) CMDLINE="${BASE/rootwait/rootdelay=20} panic=5 ignore_loglevel" ;;
  --basic) CMDLINE="$BASE astra.graphics=basic" ;;
  --same)  CMDLINE='(inchangee : ligne de commande du noyau stock)' ;;
  *)       CMDLINE="$BASE" ;;
esac

KB=/usr/share/vboot/devkeys/kernel.keyblock
SK=/usr/share/vboot/devkeys/kernel_data_key.vbprivk
[[ -f "$KB" && -f "$SK" ]] || die "Cles de signature Developpeur absentes."

running_disk="$(rootdev -s -d)"; running_root="$(rootdev -s)"
root_num="${running_root##*[!0-9]}"
[[ "$root_num" == 3 || "$root_num" == 5 ]] || die "Partition racine ChromeOS inattendue : $running_root."
kern_num=$((root_num - 1))
part_kern="$(ac_part "$running_disk" "$kern_num")"
[[ -b "$part_kern" ]] || die "Partition noyau ChromeOS active introuvable : $part_kern"

T="$(mktemp -d /var/tmp/astra-cm1406-cmdline.XXXXXX)"
cleanup_tmp() {
  mountpoint -q "$T/root" 2>/dev/null && umount "$T/root" 2>/dev/null || true
  rm -rf "$T"
}
trap cleanup_tmp EXIT

# Garde-fou : sans les modules du noyau courant, la cle demarrerait sans
# Wi-Fi ni GPU. Les modules recopies datent de l'installation ; une mise a
# jour ChromeOS peut avoir change le noyau depuis.
if [[ "$MODE" != --same && "${ALLOW_MODULE_MISMATCH:-0}" != 1 ]]; then
  kv="$(uname -r)"
  mnt="$(findmnt -rno TARGET -S "$P2" 2>/dev/null | head -n 1 || true)"
  if [[ -z "$mnt" ]]; then
    mkdir -p "$T/root"
    mount -o ro "$P2" "$T/root" 2>/dev/null && mnt="$T/root"
  fi
  if [[ -n "$mnt" && ! -d "$mnt/usr/lib/modules/$kv" ]]; then
    have="$(ls "$mnt/usr/lib/modules" 2>/dev/null | tr '\n' ' ' || true)"
    die "ChromeOS tourne sur le noyau $kv, mais la cle ne contient que : ${have:-rien}. Ecrire ce noyau donnerait une cle sans Wi-Fi ni son. Refaites la cle (sudo bash install.sh), ou ALLOW_MODULE_MISMATCH=1 si vous savez ce que vous faites. Pour retablir les flags USB seulement : sudo bash scripts/repair-boot.sh"
  fi
  [[ -n "$mnt" ]] || die "Impossible de monter $P2 pour verifier les modules. ALLOW_MODULE_MISMATCH=1 pour passer outre."
  if [[ "$mnt" == "$T/root" ]]; then umount "$T/root"; fi
fi

dd if="$part_kern" of="$T/stock.bin" bs=1M status=none
printf '%s\n' "$CMDLINE" > "$T/cmdline"
CFG=(--config "$T/cmdline")
[[ "$MODE" == --same ]] && CFG=()
futility vbutil_kernel --repack "$T/kernel.bin" --oldblob "$T/stock.bin" \
  --keyblock "$KB" --signprivate "$SK" ${CFG[@]+"${CFG[@]}"} --flags 0
futility vbutil_kernel --verify "$T/kernel.bin" >/dev/null || die "Nouveau noyau invalide ; cle non touchee."

for p in "$DEV"?*; do
  [[ -b "$p" ]] || continue
  findmnt -rn -S "$p" >/dev/null 2>&1 || continue
  umount "$p" 2>/dev/null || echo "[!] $p est en cours d'utilisation et n'a pas ete demonte ; seule $P1 sera ecrite." >&2
done

echo "== Ecriture du noyau sur $P1 avec : $CMDLINE"
dd if="$T/kernel.bin" of="$P1" bs=1M conv=fsync status=none
sync
ksize="$(stat -c %s "$T/kernel.bin")"
dd if="$P1" of="$T/rb.bin" bs=1M count=$(( (ksize + 1048575) / 1048576 )) status=none
head -c "$ksize" "$T/rb.bin" > "$T/rb.trim"
[[ "$(md5sum < "$T/rb.trim" | awk '{print $1}')" == "$(md5sum < "$T/kernel.bin" | awk '{print $1}')" ]] \
  || die "Relecture differente de ce qui a ete ecrit. Essayez un autre port USB."
futility vbutil_kernel --verify "$T/rb.trim" >/dev/null || die "Le noyau sur $P1 ne verifie pas apres ecriture."
cgpt add -i 1 -S 1 -T 1 -P 15 "$DEV" >/dev/null 2>&1 || true
echo "[+] Noyau sur $P1 reecrit et verifie ($MODE)."
if [[ "$MODE" != --normal ]]; then
  cat <<'EOF'

Suite :
 1. Eteindre, rallumer, ecran de verification : "Boot from external disk".
 2. --debug : ne touchez a rien 4 minutes ; si la racine est introuvable,
    le noyau panique et la machine redemarre seule.
    --same : la machine redemarre seule apres ~10 s. Ne maintenez pas Power.
 3. De retour dans ChromeOS (VT2) :
       ls -la /sys/fs/pstore
       sudo tail -n 80 /sys/fs/pstore/console-ramoops-0
 4. Termine : sudo bash scripts/set-cmdline.sh /dev/sdX --normal
EOF
fi
