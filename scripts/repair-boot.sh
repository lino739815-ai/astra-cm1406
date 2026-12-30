#!/bin/bash
# Reparation du demarrage USB d'une cle astra-cm1406 : reactive les flags
# crossystem de demarrage externe et reecrit le noyau signe (ligne normale
# par defaut ; --basic / --debug sont transmis a set-cmdline.sh).
# Cas d'usage : apres une mise a jour ChromeOS, la cle ne demarre plus.
#   sudo bash scripts/repair-boot.sh [/dev/sdX] [--basic|--debug]
set -euo pipefail
die() { echo "[-] $*" >&2; exit 1; }

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
. "$ROOT_DIR/scripts/lib-chromeos.sh"

DEV="${1:-}"
MODE="--normal"
if [[ "${2:-}" == --basic || "${2:-}" == --debug ]]; then MODE="$2"; fi
[[ $EUID -eq 0 ]] || die "Lancez en root (sudo, depuis VT2)."

if [[ -z "$DEV" ]]; then
  candidates=()
  while IFS= read -r d; do
    ac_is_astra_stick "$d" && candidates+=("$d")
  done < <(ac_usb_disks)
  [[ ${#candidates[@]} -ge 1 ]] || die "Aucune cle astra-cm1406 trouvee. Donnez le peripherique : sudo bash $0 /dev/sdX"
  [[ ${#candidates[@]} -eq 1 ]] || die "Plusieurs cles trouvees (${candidates[*]}) : precisez laquelle."
  DEV="${candidates[0]}"
fi
echo "== Cle : $DEV"
ac_enable_usb_boot || die "Activation du demarrage USB impossible (voir ci-dessus). Demarrage non repare."
exec bash "$ROOT_DIR/scripts/set-cmdline.sh" "$DEV" "$MODE"
