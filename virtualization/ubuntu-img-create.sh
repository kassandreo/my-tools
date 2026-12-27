#!/usr/bin/env bash
set -euo pipefail

NAME=""
BASE_IMG=""
DISK_SIZE="32G"
RAM_MB="4096"
VCPUS="2"
BRIDGE="bridge0"
OS_VARIANT="ubuntu26.04"
IMAGES_DIR="/var/lib/libvirt/images"

INSTANCE_ID=""
HOSTNAME_GUEST=""
USERNAME="ubuntu"
PASSWORD=""
SSH_KEY_FILE=""
NO_SUDO_PW=0
SSH_PW_MODE="auto"   # auto | on | off
ASK_PASSWORD=0

CONNECT_URI="qemu:///system"
ATTACH_CONSOLE=0
DRY_RUN=0

usage() {
  cat <<'EOF'
Usage: vm-create [OPTIONS]

Create and start a headless Linux VM from a cloud .img using:
  1. qemu-img overlay disk (qcow2)
  2. cloud-init seed ISO built by virt-install (removed after first boot)
  3. virt-install attached to a host bridge + serial console

Required:
  --name NAME               VM name (also used for disk/ISO filenames)
  --base-img PATH           Path to downloaded cloud .img backing file

Authentication (pick at least one):
  --password PASS           Password for the VM user (visible in history/ps)
  --ask-password            Prompt for the password instead (recommended)
  --ssh-key-file PATH       Path to public SSH key (e.g., ~/.ssh/id_ed25519.pub)

VM sizing & network:
  --disk-size SIZE          Overlay disk size (default: 32G)
  --ram MB                  Memory in MiB (default: 4096)
  --vcpus N                 Number of virtual CPUs (default: 2)
  --bridge NAME             Host bridge to attach to (default: bridge0)
  --os-variant ID           virt-install OS variant (default: ubuntu26.04)
  --images-dir DIR          Where VM disks live (default: /var/lib/libvirt/images)

Guest cloud-init settings:
  --instance-id ID          Cloud-init instance ID (default: <name>-01)
  --hostname NAME           Guest hostname (default: <name>)
  --user NAME               Admin user to create (default: ubuntu)
  --no-passwordless-sudo    Require password for sudo (default: NOPASSWD:ALL)
  --enable-ssh-pw           Allow SSH password login even when a key is given
  --disable-ssh-pw          Disable SSH password login
                            (default: off with a key, on without one)

Workflow flags:
  --connect URI             Libvirt URI (default: qemu:///system)
  --console                 Attach to virsh console after starting
  --dry-run                 Print commands without running them
  -h, --help                Show this help text and exit

Examples:
  # Typical homeserver VM using SSH key
  vm-create \
    --name homeserver \
    --base-img /var/lib/libvirt/images/ubuntu-26.04-server-cloudimg-amd64.img \
    --disk-size 32G \
    --ssh-key-file ~/.ssh/id_ed25519.pub \
    --console

  # Quick test VM with password login + dry-run check
  vm-create \
    --name test-vm \
    --base-img ~/vm-images/ubuntu-26.04-server-cloudimg-amd64.img \
    --password 'changeme' \
    --dry-run
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --name) NAME="${2:?Missing value for --name}"; shift 2 ;;
    --base-img) BASE_IMG="${2:?Missing value for --base-img}"; shift 2 ;;
    --disk-size) DISK_SIZE="${2:?Missing value for --disk-size}"; shift 2 ;;
    --ram) RAM_MB="${2:?Missing value for --ram}"; shift 2 ;;
    --vcpus) VCPUS="${2:?Missing value for --vcpus}"; shift 2 ;;
    --bridge) BRIDGE="${2:?Missing value for --bridge}"; shift 2 ;;
    --os-variant) OS_VARIANT="${2:?Missing value for --os-variant}"; shift 2 ;;
    --images-dir) IMAGES_DIR="${2:?Missing value for --images-dir}"; shift 2 ;;
    --instance-id) INSTANCE_ID="${2:?Missing value for --instance-id}"; shift 2 ;;
    --hostname) HOSTNAME_GUEST="${2:?Missing value for --hostname}"; shift 2 ;;
    --user) USERNAME="${2:?Missing value for --user}"; shift 2 ;;
    --password) PASSWORD="${2:?Missing value for --password}"; shift 2 ;;
    --ssh-key-file) SSH_KEY_FILE="${2:?Missing value for --ssh-key-file}"; shift 2 ;;
    --ask-password) ASK_PASSWORD=1; shift ;;
    --no-passwordless-sudo) NO_SUDO_PW=1; shift ;;
    --enable-ssh-pw) SSH_PW_MODE="on"; shift ;;
    --disable-ssh-pw) SSH_PW_MODE="off"; shift ;;
    --connect) CONNECT_URI="${2:?Missing value for --connect}"; shift 2 ;;
    --console) ATTACH_CONSOLE=1; shift ;;
    --dry-run) DRY_RUN=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *)
      echo "Unknown option: $1 (try --help)" >&2
      exit 1
      ;;
  esac
done

die() { echo "Error: $*" >&2; exit 1; }

# Single-quoted YAML scalar: the only character to escape is ' (doubled)
yaml_quote() {
  local s=${1//\'/\'\'}
  printf "'%s'" "$s"
}

# Validate required inputs
[[ -n "$NAME" && -n "$BASE_IMG" ]] || die "--name and --base-img are required."
[[ "$NAME" =~ ^[A-Za-z0-9][A-Za-z0-9_.-]*$ ]] || die "invalid --name (use letters, digits, . _ -)"

INSTANCE_ID="${INSTANCE_ID:-${NAME}-01}"
HOSTNAME_GUEST="${HOSTNAME_GUEST:-$NAME}"
[[ "$HOSTNAME_GUEST" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ ]] ||
  die "invalid hostname '$HOSTNAME_GUEST' (pass a valid one with --hostname)"
[[ "$USERNAME" =~ ^[a-z_][a-z0-9_-]{0,31}$ ]] || die "invalid --user '$USERNAME'"

if [[ "$ASK_PASSWORD" -eq 1 ]]; then
  IFS= read -rsp "Password for ${USERNAME}: " PASSWORD; echo
  IFS= read -rsp "Repeat password: " PASSWORD_AGAIN; echo
  [[ "$PASSWORD" == "$PASSWORD_AGAIN" ]] || die "passwords do not match."
fi
[[ -n "$PASSWORD" || -n "$SSH_KEY_FILE" ]] ||
  die "provide at least --password, --ask-password or --ssh-key-file."
[[ "$NO_SUDO_PW" -eq 0 || -n "$PASSWORD" ]] ||
  die "--no-passwordless-sudo needs a password, or sudo will be unusable."

[[ -f "$BASE_IMG" && -r "$BASE_IMG" ]] || die "base image not readable: $BASE_IMG"
# A relative backing path would be resolved against IMAGES_DIR, so make it absolute
BASE_IMG="$(realpath -- "$BASE_IMG")"

SSH_KEYS=()
if [[ -n "$SSH_KEY_FILE" ]]; then
  [[ -r "$SSH_KEY_FILE" ]] || die "SSH key file not readable: $SSH_KEY_FILE"
  while IFS= read -r line || [[ -n "$line" ]]; do
    line=${line%$'\r'}
    [[ -z "$line" || "$line" == \#* ]] && continue
    [[ "$line" =~ ^(ssh-|ecdsa-|sk-) ]] ||
      die "$SSH_KEY_FILE is not a public key file (did you pass the private key?)"
    SSH_KEYS+=("$line")
  done <"$SSH_KEY_FILE"
  [[ ${#SSH_KEYS[@]} -gt 0 ]] || die "no public keys found in $SSH_KEY_FILE"
fi

# Check required tools
for cmd in qemu-img virt-install virsh openssl; do
  command -v "$cmd" >/dev/null 2>&1 || die "missing required command: $cmd"
done

virsh --connect "$CONNECT_URI" uri >/dev/null || die "cannot connect to $CONNECT_URI"

# Prevent accidental overwrite
DISK_PATH="${IMAGES_DIR}/${NAME}.qcow2"
OLD_SEED_ISO="${IMAGES_DIR}/${NAME}-seed.iso"
if virsh --connect "$CONNECT_URI" dominfo "$NAME" >/dev/null 2>&1; then
  die "VM '$NAME' already exists in libvirt."
fi
[[ ! -e "$DISK_PATH" ]] || die "disk already exists: $DISK_PATH"
[[ ! -e "$OLD_SEED_ISO" ]] || die "leftover seed ISO: $OLD_SEED_ISO (remove with vm-delete.sh)"

# Only a SHA-512 hash of the password goes into cloud-init
PASSWORD_HASH=""
if [[ -n "$PASSWORD" ]]; then
  [[ "$PASSWORD" != *$'\n'* ]] || die "password cannot contain a newline."
  PASSWORD_HASH="$(printf '%s\n' "$PASSWORD" | openssl passwd -6 -stdin)"
fi

SUDO_RULE="ALL=(ALL) NOPASSWD:ALL"
[[ "$NO_SUDO_PW" -eq 1 ]] && SUDO_RULE="ALL=(ALL) ALL"

case "$SSH_PW_MODE" in
  on) SSH_PWAUTH="true" ;;
  off) SSH_PWAUTH="false" ;;
  auto) if [[ ${#SSH_KEYS[@]} -gt 0 ]]; then SSH_PWAUTH="false"; else SSH_PWAUTH="true"; fi ;;
esac

TMP_DIR="$(mktemp -d "/tmp/vm-create-${NAME}.XXXXXX")"
DISK_CREATED=0
cleanup() {
  local rc=$?
  rm -rf -- "$TMP_DIR"
  # On failure, remove the new disk, but only if no VM ended up using it
  if [[ $rc -ne 0 && $DISK_CREATED -eq 1 ]]; then
    if virsh --connect "$CONNECT_URI" dominfo "$NAME" >/dev/null 2>&1; then
      echo "VM '$NAME' exists despite the error; check it or run vm-delete.sh." >&2
    else
      rm -f -- "$DISK_PATH"
      echo "Removed unused disk: $DISK_PATH" >&2
    fi
  fi
}
trap cleanup EXIT

{
  echo "instance-id: $(yaml_quote "$INSTANCE_ID")"
  echo "local-hostname: $(yaml_quote "$HOSTNAME_GUEST")"
} >"$TMP_DIR/meta-data"

{
  echo "#cloud-config"
  echo "users:"
  echo "  - name: $(yaml_quote "$USERNAME")"
  echo "    sudo: $(yaml_quote "$SUDO_RULE")"
  echo "    shell: /bin/bash"
  if [[ -n "$PASSWORD_HASH" ]]; then
    echo "    lock_passwd: false"
    echo "    hashed_passwd: $(yaml_quote "$PASSWORD_HASH")"
  else
    echo "    lock_passwd: true"
  fi
  if [[ ${#SSH_KEYS[@]} -gt 0 ]]; then
    echo "    ssh_authorized_keys:"
    for key in "${SSH_KEYS[@]}"; do
      echo "      - $(yaml_quote "$key")"
    done
  fi
  echo "ssh_pwauth: ${SSH_PWAUTH}"
} >"$TMP_DIR/user-data"

QEMU_CMD=(
  qemu-img create -f qcow2 -F qcow2 -b "$BASE_IMG" "$DISK_PATH" "$DISK_SIZE"
)
VIRT_CMD=(
  virt-install --connect "$CONNECT_URI"
  --name "$NAME"
  --memory "$RAM_MB"
  --vcpus "$VCPUS"
  --import
  --disk "path=${DISK_PATH},format=qcow2,bus=virtio"
  --cloud-init "user-data=${TMP_DIR}/user-data,meta-data=${TMP_DIR}/meta-data"
  --network "bridge=${BRIDGE},model=virtio"
  --os-variant "$OS_VARIANT"
  --boot uefi
  --graphics "none"
  --console "pty,target_type=serial"
)
if [[ "$ATTACH_CONSOLE" -eq 1 ]]; then
  VIRT_CMD+=(--autoconsole text)
else
  VIRT_CMD+=(--noautoconsole)
fi

if [[ "$DRY_RUN" -eq 1 ]]; then
  printf 'DRY RUN:\n  '; printf '%q ' "${QEMU_CMD[@]}"; echo
  printf '  '; printf '%q ' "${VIRT_CMD[@]}"; echo
  echo "--- user-data ---"
  sed 's/\(hashed_passwd:\).*/\1 <redacted>/' "$TMP_DIR/user-data"
  exit 0
fi

mkdir -p "$IMAGES_DIR"
DISK_CREATED=1
"${QEMU_CMD[@]}"
"${VIRT_CMD[@]}"

echo "Created and started VM: $NAME"
echo "  Disk:    $DISK_PATH"
echo "  Console: virsh --connect ${CONNECT_URI} console ${NAME}"
echo "  Note: a reboot during this first boot powers the VM off; use 'virsh start ${NAME}'."
