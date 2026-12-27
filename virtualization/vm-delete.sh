#!/usr/bin/env bash
set -euo pipefail
export LC_ALL=C   # stable virsh/qemu-img output for parsing

NAME=""
IMAGES_DIR="/var/lib/libvirt/images"
CONNECT_URI="qemu:///system"
ASSUME_YES=0
KEEP_DISK=0
DRY_RUN=0

usage() {
  cat <<'USAGE'
Usage: vm-delete --name NAME [OPTIONS]

Force off and undefine a VM (incl. UEFI NVRAM and snapshot metadata), then
delete NAME.qcow2 and NAME-seed.iso. Also cleans up leftovers if the VM is
already gone. Base images and other disks are never deleted.

  --name NAME        VM to delete
  --keep-disk        Keep NAME.qcow2
  -y, --yes          Don't ask for confirmation
  --dry-run          Show what would happen, change nothing
  --connect URI      Libvirt URI (default: qemu:///system)
  --images-dir DIR   Where VM disks live (default: /var/lib/libvirt/images)
  -h, --help         Show this help
USAGE
}

die() { echo "Error: $*" >&2; exit 1; }

while [[ $# -gt 0 ]]; do
  case "$1" in
    --name) NAME="${2:?Missing value for --name}"; shift 2 ;;
    --keep-disk) KEEP_DISK=1; shift ;;
    -y|--yes) ASSUME_YES=1; shift ;;
    --dry-run) DRY_RUN=1; shift ;;
    --connect) CONNECT_URI="${2:?Missing value for --connect}"; shift 2 ;;
    --images-dir) IMAGES_DIR="${2:?Missing value for --images-dir}"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) die "unknown option: $1 (try --help)" ;;
  esac
done

[[ -n "$NAME" ]] || die "--name is required."
[[ "$NAME" =~ ^[A-Za-z0-9][A-Za-z0-9_.-]*$ ]] || die "invalid --name"

v() { virsh --connect "$CONNECT_URI" "$@"; }
v uri >/dev/null || die "cannot connect to $CONNECT_URI"

# Source paths of all disks/cdroms attached to a domain
disks_of() {
  v domblklist "$1" --details |
    awk 'NR>2 && NF>=4 && $4!="-" {sub(/^[ \t]*[^ \t]+[ \t]+[^ \t]+[ \t]+[^ \t]+[ \t]+/, ""); print}'
}

IMAGES_DIR="$(realpath -m -- "$IMAGES_DIR")"
EXISTS=0
v dominfo "$NAME" >/dev/null 2>&1 && EXISTS=1

TARGETS=()
CANDIDATES=("$IMAGES_DIR/$NAME-seed.iso")
[[ "$KEEP_DISK" -eq 0 ]] && CANDIDATES+=("$IMAGES_DIR/$NAME.qcow2")
for f in "${CANDIDATES[@]}"; do
  [[ -e "$f" ]] && TARGETS+=("$f")
done
[[ $EXISTS -eq 1 || ${#TARGETS[@]} -gt 0 ]] || die "nothing to delete for '$NAME'."

is_target() {
  local t
  for t in ${TARGETS[@]+"${TARGETS[@]}"}; do
    [[ "$t" == "$1" ]] && return 0
  done
  return 1
}

# Refuse to delete a file that another VM or disk image depends on
if [[ ${#TARGETS[@]} -gt 0 ]]; then
  domains="$(v list --all --name)"
  while IFS= read -r dom; do
    [[ -z "$dom" || "$dom" == "$NAME" ]] && continue
    disks="$(disks_of "$dom")"
    while IFS= read -r d; do
      is_target "$d" && die "$d is also attached to VM '$dom'."
    done <<<"$disks"
  done <<<"$domains"

  shopt -s nullglob
  for img in "$IMAGES_DIR"/*.qcow2; do
    is_target "$img" && continue
    info="$(qemu-img info -U "$img")" || die "cannot inspect $img, not deleting anything."
    backing="$(sed -n 's/^backing file: //p' <<<"$info" | sed 's/ (actual path: .*)$//')"
    [[ -z "$backing" ]] && continue
    [[ "$backing" == /* ]] || backing="$IMAGES_DIR/$backing"
    is_target "$(realpath -m -- "$backing")" && die "$img uses $backing as its backing file."
  done
  shopt -u nullglob
fi

echo "VM: $NAME"
if [[ $EXISTS -eq 1 ]]; then
  echo "  State: $(v domstate "$NAME")"
  echo "  Will force off and undefine"
  attached="$(disks_of "$NAME")"
  while IFS= read -r d; do
    [[ -z "$d" ]] || is_target "$d" || echo "  Keep:   $d"
  done <<<"$attached"
else
  echo "  Not defined in libvirt; removing leftover files only"
fi
for f in ${TARGETS[@]+"${TARGETS[@]}"}; do
  echo "  Delete: $f"
done

if [[ "$DRY_RUN" -eq 1 ]]; then
  echo "Dry run: nothing changed."
  exit 0
fi

if [[ "$ASSUME_YES" -eq 0 ]]; then
  read -r -p "Type the VM name to confirm: " reply || reply=""
  [[ "$reply" == "$NAME" ]] || die "aborted."
fi

if [[ $EXISTS -eq 1 ]]; then
  if [[ "$(v domstate "$NAME")" != "shut off" ]]; then
    v destroy "$NAME"
  fi
  # A transient domain disappears on destroy and needs no undefine
  if v dominfo "$NAME" >/dev/null 2>&1; then
    v undefine "$NAME" --nvram --managed-save --snapshots-metadata --checkpoints-metadata
  fi
fi

for f in ${TARGETS[@]+"${TARGETS[@]}"}; do
  rm -f -- "$f"
done
echo "Deleted: $NAME"
