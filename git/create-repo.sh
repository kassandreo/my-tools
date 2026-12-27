#!/usr/bin/env bash
set -euo pipefail

name=""
branch="main"
remote="origin"
base="/home/git"
admin_host="homeserver"
git_host="git_homeserver"
dir="."
user_name=""
user_email=""
init_local=0
push_repo=0
dry_run=0

show_help() {
  cat <<'EOF'
Usage: create-repo.sh --name <repo> [options]

Create a bare Git repo on your SSH server and optionally link/push a local folder.

Options:
  --name <repo>         Repository name (with or without .git) [required]
  --dir <path>          Local folder for --init-local / --push (default: .)
  --branch <name>       Initial/push branch name (default: main)
  --remote <name>       Git remote name (default: origin)
  --base <path>         Server repos directory (default: /home/git)
  --admin-host <host>   SSH host for creating the repo (default: homeserver)
  --git-host <host>     SSH host for Git remote URL (default: git_homeserver)
  --user-name <name>    Set local git user.name for this repo only
  --user-email <email>  Set local git user.email for this repo only
  --init-local          Init local repo if needed and set remote URL
  --push                Set remote, make initial commit if empty, and push -u
  --dry-run             Print commands without running them
  -h, --help            Show this help
EOF
}

run() {
  if [[ "$dry_run" -eq 1 ]]; then
    echo "[dry-run] $*"
  else
    "$@"
  fi
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --name)       name="${2:?}"; shift 2 ;;
    --dir)        dir="${2:?}"; shift 2 ;;
    --branch)     branch="${2:?}"; shift 2 ;;
    --remote)     remote="${2:?}"; shift 2 ;;
    --base)       base="${2:?}"; shift 2 ;;
    --admin-host) admin_host="${2:?}"; shift 2 ;;
    --git-host)   git_host="${2:?}"; shift 2 ;;
    --user-name)  user_name="${2:?}"; shift 2 ;;
    --user-email) user_email="${2:?}"; shift 2 ;;
    --init-local) init_local=1; shift ;;
    --push)       push_repo=1; shift ;;
    --dry-run)    dry_run=1; shift ;;
    -h|--help)    show_help; exit 0 ;;
    *)            echo "Unknown option: $1" >&2; exit 1 ;;
  esac
done

[[ -n "$name" ]] || { echo "Error: --name is required" >&2; exit 1; }

slug="${name%.git}"
base="${base%/}"
repo_path="${base}/${slug}.git"
remote_url="${git_host}:${repo_path}"

run ssh "$admin_host" "sudo mkdir -p '$repo_path' && sudo git init --bare --initial-branch='$branch' '$repo_path' && sudo chown -R git:git '$repo_path'"

if [[ "$init_local" -eq 1 || "$push_repo" -eq 1 ]]; then
  run mkdir -p "$dir"
  if [[ "$dry_run" -eq 0 ]]; then
    git -C "$dir" rev-parse --is-inside-work-tree >/dev/null 2>&1 || git -C "$dir" init -b "$branch"
    git -C "$dir" branch -M "$branch"
    [[ -n "$user_name" ]] && git -C "$dir" config user.name "$user_name"
    [[ -n "$user_email" ]] && git -C "$dir" config user.email "$user_email"
    if git -C "$dir" remote get-url "$remote" >/dev/null 2>&1; then
      git -C "$dir" remote set-url "$remote" "$remote_url"
    else
      git -C "$dir" remote add "$remote" "$remote_url"
    fi
  else
    echo "[dry-run] configure git in $dir (remote $remote -> $remote_url, branch $branch)"
  fi
fi

if [[ "$push_repo" -eq 1 ]]; then
  if [[ "$dry_run" -eq 0 ]]; then
    if ! git -C "$dir" rev-parse --verify HEAD >/dev/null 2>&1; then
      echo "# $slug" > "$dir/README.md"
      git -C "$dir" add README.md
      git -C "$dir" commit -m "Initial commit"
    fi
    git -C "$dir" push -u "$remote" "$branch"
  else
    echo "[dry-run] push $branch to $remote ($remote_url) from $dir"
  fi
fi

echo "Ready: $remote_url"

