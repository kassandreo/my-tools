#!/usr/bin/env bash
set -euo pipefail

base="/home/git"
admin_host="homeserver"
git_host="git_homeserver"
max_depth=2
urls=0
details=0
show_commit=0
show_tree=0
dry_run=0

show_help() {
  cat <<'EOF'
Usage: list-repos.sh [options]

List bare Git repositories on your SSH server.

Options:
  --base <path>       Server repos directory (default: /home/git)
  --admin-host <host> SSH host for scanning repos (default: homeserver)
  --git-host <host>   SSH host for --urls output (default: git_homeserver)
  --max-depth <n>     Search depth under --base (default: 2)
  --urls              Print git remote URLs instead of repo names
  --details           Print repo name, HEAD ref, and last modified date
  --commit            Show latest commit hash and message
  --tree              Show tracked files in the latest commit (HEAD)
  --dry-run           Print SSH command without running it
  -h, --help          Show this help
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --base)       base="${2:?}"; shift 2 ;;
    --admin-host) admin_host="${2:?}"; shift 2 ;;
    --git-host)   git_host="${2:?}"; shift 2 ;;
    --max-depth)  max_depth="${2:?}"; shift 2 ;;
    --urls)       urls=1; shift ;;
    --details)    details=1; shift ;;
    --commit)     show_commit=1; shift ;;
    --tree)       show_tree=1; shift ;;
    --dry-run)    dry_run=1; shift ;;
    -h|--help)    show_help; exit 0 ;;
    *)            echo "Unknown option: $1" >&2; exit 1 ;;
  esac
done

base="${base%/}"
cmd="sudo find '$base' -maxdepth '$max_depth' -type d -name '*.git' -exec sh -c 'for d; do [ -f \"\$d/HEAD\" ] && [ -d \"\$d/objects\" ] && [ -d \"\$d/refs\" ] && printf \"%s\n\" \"\$d\"; done' _ {} + | sort"

if [[ "$dry_run" -eq 1 ]]; then
  echo "[dry-run] ssh $admin_host \"$cmd\""
  exit 0
fi

ssh "$admin_host" "$cmd" | while IFS= read -r repo; do
  rel="${repo#"$base"/}"

  if [[ "$details" -eq 1 ]]; then
    head_ref=$(ssh "$admin_host" "sudo cat '$repo/HEAD'" | tr -d '\r\n')
    updated=$(ssh "$admin_host" "sudo stat -c '%y' '$repo' | cut -d'.' -f1")
    printf "%s\t%s\t%s\n" "$rel" "$head_ref" "$updated"
  elif [[ "$urls" -eq 1 ]]; then
    printf "%s:%s\n" "$git_host" "$repo"
  else
    printf "%s\n" "$rel"
  fi

  if [[ "$show_commit" -eq 1 ]]; then
    latest=$(ssh "$admin_host" "sudo git -c safe.directory='*' -C '$repo' log -1 --format='%h %s' 2>/dev/null" || true)
    echo "  commit: ${latest:-"(no commits)"}"
  fi

  if [[ "$show_tree" -eq 1 ]]; then
    files=$(ssh "$admin_host" "sudo git -c safe.directory='*' -C '$repo' ls-tree -r --name-only HEAD 2>/dev/null" || true)
    if [[ -n "$files" ]]; then
      printf '%s\n' "$files" | sed 's/^/    /'
    else
      echo "    (empty repo)"
    fi
  fi
done

