#!/bin/bash
# Bibliotheque commune astra-cm1406 : securite des peripheriques USB,
# demarrage USB en mode Developpeur, reconnaissance de la cle installee.
#
# Les chemins sysfs/proc peuvent etre rediriges (tests uniquement) :
#   AC_SYSFS=/tmp/faux-sys   AC_PROCFS=/tmp/faux-proc
# Rien ici n'ecrit sur un disque.

AC_SYSFS="${AC_SYSFS:-/sys}"
AC_PROCFS="${AC_PROCFS:-/proc}"
CM1406_KERNEL_TYPE_GUID="fe3a2a5d-4f32-41a7-b725-accc3285a309"
CM1406_STICK_LABEL="ASTRA"

ac_part() {
  # ac_part /dev/sdb 2 -> /dev/sdb2 ; ac_part /dev/mmcblk0 2 -> /dev/mmcblk0p2
  if [[ "$1" =~ [0-9]$ ]]; then printf '%sp%s\n' "$1" "$2"; else printf '%s%s\n' "$1" "$2"; fi
}

ac_usb_disks() {
  # Liste les disques USB entiers (/dev/sdX) vus dans sysfs.
  local d
  for d in "$AC_SYSFS"/block/sd*; do
    [[ -e "$d" ]] || continue
    [[ "$(readlink -f "$d")" == *"/usb"* ]] || continue
    printf '/dev/%s\n' "$(basename "$d")"
  done
  return 0
}

ac_disk_devnums() {
  # "<nom> <major:minor>" pour le disque et ses partitions, lus dans sysfs.
  local name dir p
  name="$(basename "$1")"
  dir="$AC_SYSFS/block/$name"
  [[ -r "$dir/dev" ]] || return 1
  printf '%s %s\n' "$name" "$(cat "$dir/dev")"
  for p in "$dir/$name"*; do
    [[ -r "$p/dev" ]] || continue
    printf '%s %s\n' "$(basename "$p")" "$(cat "$p/dev")"
  done
  return 0
}

ac_disk_hosts_system() {
  # Vrai si le disque porte /, /usr/local, /home, /var ou la partition
  # stateful de ChromeOS (lus dans /proc/1/mountinfo).
  local nodes ids
  nodes="$(ac_disk_devnums "$1")" || return 1
  ids=" $(awk '{ print $2 }' <<<"$nodes" | tr '\n' ' ')"
  [[ -r "$AC_PROCFS/1/mountinfo" ]] || return 1
  awk -v ids="$ids" '
    index(ids, " " $3 " ") && ($5 == "/" || $5 == "/usr/local" || $5 == "/home" || $5 == "/var" || $5 == "/mnt/stateful_partition") { found = 1 }
    END { exit !found }
  ' "$AC_PROCFS/1/mountinfo"
}

ac_is_safe_usb_disk() {
  # 0 si $1 peut etre efface sans toucher au systeme ChromeOS interne.
  local dev="$1" name
  name="$(basename "$dev")"
  case "$dev" in
    *mmcblk*) echo "$dev ressemble au stockage interne eMMC." >&2; return 1 ;;
  esac
  if [[ "${AC_ALLOW_REGULAR_FILE:-0}" != 1 ]]; then
    [[ -b "$dev" && -d "$AC_SYSFS/block/$name" ]] || { echo "$dev n'est pas un disque entier." >&2; return 1; }
  fi
  [[ "$(readlink -f "$AC_SYSFS/block/$name" 2>/dev/null)" == *"/usb"* ]] \
    || { echo "$dev n'est pas vu comme un peripherique USB dans sysfs." >&2; return 1; }
  if command -v rootdev >/dev/null 2>&1 && [[ "$(rootdev -s -d 2>/dev/null || true)" == "$dev" ]]; then
    echo "$dev est le disque depuis lequel ChromeOS a demarre." >&2
    return 1
  fi
  if ac_disk_hosts_system "$dev"; then
    echo "$dev heberge le systeme ChromeOS (/, /usr/local, /home, /var ou stateful)." >&2
    return 1
  fi
  return 0
}

ac_usb_boot_flags() {
  local n
  for n in dev_boot_external dev_boot_usb; do
    if crossystem "$n" >/dev/null 2>&1; then
      printf '%s\n' "$n"
    fi
  done
  return 0
}

ac_enable_usb_boot() {
  # Autorise le demarrage sur cle signee avec les cles Developpeur.
  local flags=() n v
  mapfile -t flags < <(ac_usb_boot_flags)
  if (( ${#flags[@]} == 0 )); then
    echo "crossystem ne connait ni dev_boot_external ni dev_boot_usb." >&2
    return 1
  fi
  for n in "${flags[@]}"; do
    crossystem "$n=1" >/dev/null 2>&1 || true
  done
  crossystem dev_boot_signed_only=0 >/dev/null 2>&1 || true
  v="$(crossystem "${flags[0]}" 2>/dev/null || true)"
  if [[ "$v" != 1 ]]; then
    echo "${flags[0]} vaut '$v' apres mise a 1." >&2
    return 1
  fi
  v="$(crossystem dev_boot_signed_only 2>/dev/null || true)"
  if [[ "$v" != 0 ]]; then
    echo "dev_boot_signed_only vaut '$v' apres mise a 0." >&2
    return 1
  fi
  return 0
}

ac_astra_root_index() {
  # Index de la partition racine ASTRA (2 en mode mono-noyau historique,
  # 3 en mode double slot terrain 55 : p1/p2 noyaux, p3 racine).
  # Repli 2 si cgpt/etiquette illisibles (comportement historique).
  local dev="$1" i lbl
  command -v cgpt >/dev/null 2>&1 || { echo 2; return 0; }
  for i in 1 2 3 4 5 6; do
    lbl="$(cgpt show -i "$i" -l "$dev" 2>/dev/null || true)"
    if [[ "$lbl" == "$CM1406_STICK_LABEL" ]]; then
      echo "$i"
      return 0
    fi
  done
  echo 2
}

ac_is_astra_stick() {
  # Vrai si le disque ressemble a une cle installee par install-usb.sh :
  # p1 = partition noyau (GUID type), racine etiquettee ASTRA (p2 en
  # mode historique, p3 en double slot terrain 55).
  local dev="$1" ri
  command -v cgpt >/dev/null 2>&1 || return 1
  cgpt show -i 1 -t "$dev" 2>/dev/null | grep -qi "$CM1406_KERNEL_TYPE_GUID" || return 1
  ri="$(ac_astra_root_index "$dev")"
  [[ "$(cgpt show -i "$ri" -l "$dev" 2>/dev/null)" == "$CM1406_STICK_LABEL" ]] || return 1
  return 0
}
