#!/usr/bin/env bash
set -euo pipefail

name=""
base="/home/git"
admin_host="homeserver"
force=0
dry_run=0

show_help() {
  cat <<'EOF'
Usage: delete-repo.sh --name <repo> [options]

Delete a bare Git repository from your SSH server.

Options:
  --name <repo>       Repository name (with or without .git) [required]
  --base <path>       Server repos directory (default: /home/git)
  --admin-host <host> SSH host for removing the repo (default: homeserver)
  --force             Skip confirmation prompt
  --dry-run           Print command without deleting anything
  -h, --help          Show this help
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --name)       name="${2:?}"; shift 2 ;;
    --base)       base="${2:?}"; shift 2 ;;
    --admin-host) admin_host="${2:?}"; shift 2 ;;
    --force)      force=1; shift ;;
    --dry-run)    dry_run=1; shift ;;
    -h|--help)    show_help; exit 0 ;;
    *)            echo "Unknown option: $1" >&2; exit 1 ;;
  esac
done

[[ -n "$name" ]] || { echo "Error: --name is required" >&2; exit 1; }

slug="${name%.git}"
base="${base%/}"
repo_path="${base}/${slug}.git"

if [[ -z "$slug" || "$repo_path" == "/" || "$repo_path" == "$base" ]]; then
  echo "Refusing unsafe path: $repo_path" >&2
  exit 1
fi

if [[ "$dry_run" -eq 1 ]]; then
  echo "[dry-run] ssh $admin_host \"sudo rm -rf -- '$repo_path'\""
  exit 0
fi

if [[ "$force" -eq 0 ]]; then
  read -r -p "Delete $repo_path on $admin_host? Type '$slug' to confirm: " confirm
  [[ "$confirm" == "$slug" ]] || { echo "Cancelled."; exit 1; }
fi

ssh "$admin_host" "sudo rm -rf -- '$repo_path'"
echo "Deleted: $repo_path"
