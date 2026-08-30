#!/usr/bin/env bash
# Copy this template's .devcontainer/ into another repository.
#
#   scripts/apply-to-repo.sh <path-to-repo> [--force]
#
# Whatever branch of THIS repo is checked out is what gets copied:
#   main    minimal - Claude Code, Codex, git/GitHub
#   python  the same, plus uv and a managed Python
#
# Only .devcontainer/ travels. This repo's README, LICENSE, scripts/ and
# examples/ stay here.
set -euo pipefail

usage() {
  cat <<'USAGE'
Usage: scripts/apply-to-repo.sh <path-to-repo> [--force]

  <path-to-repo>  target repository (must exist)
  --force         overwrite an existing .devcontainer/ in the target
                  (a timestamped backup is kept next to it)
USAGE
}

TARGET=""
FORCE=0
for arg in "$@"; do
  case "$arg" in
    --force) FORCE=1 ;;
    -h|--help) usage; exit 0 ;;
    -*) echo "Unknown option: $arg" >&2; usage >&2; exit 2 ;;
    *)
      if [ -n "$TARGET" ]; then echo "Too many arguments." >&2; usage >&2; exit 2; fi
      TARGET="$arg"
      ;;
  esac
done
[ -n "$TARGET" ] || { usage >&2; exit 2; }

SRC_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SRC="$SRC_ROOT/.devcontainer"
[ -d "$SRC" ] || { echo "No .devcontainer/ found in $SRC_ROOT" >&2; exit 1; }

[ -d "$TARGET" ] || { echo "Target does not exist: $TARGET" >&2; exit 1; }
DEST_ROOT="$(cd "$TARGET" && pwd)"
DEST="$DEST_ROOT/.devcontainer"

if [ "$DEST_ROOT" = "$SRC_ROOT" ]; then
  echo "Target is this template repo itself; nothing to do." >&2
  exit 1
fi

if [ ! -d "$DEST_ROOT/.git" ] && ! git -C "$DEST_ROOT" rev-parse --git-dir >/dev/null 2>&1; then
  echo "Warning: $DEST_ROOT is not a git repository."
  echo "         The container expects one (it clones nothing; it mounts this folder)."
fi

if [ -e "$DEST" ]; then
  if [ "$FORCE" != 1 ]; then
    echo "$DEST already exists. Re-run with --force to replace it." >&2
    exit 1
  fi
  BACKUP="$DEST.backup-$(date +%Y%m%d-%H%M%S)"
  mv "$DEST" "$BACKUP"
  echo "Moved existing .devcontainer/ to $(basename "$BACKUP")"
fi

mkdir -p "$DEST"
# -a keeps the executable bits on setup.sh and the guards, which matters:
# a non-executable hook is a silently disabled hook.
cp -a "$SRC/." "$DEST/"

BRANCH="$(git -C "$SRC_ROOT" rev-parse --abbrev-ref HEAD 2>/dev/null || echo '?')"
NAME="$(basename "$DEST_ROOT")"

cat <<EOF

Copied .devcontainer/ (template branch: $BRANCH) into $DEST_ROOT

Next:
  1. Create a fine-grained GitHub token limited to the '$NAME' repo:
     https://github.com/settings/personal-access-tokens/new
     Repository access: Only select repositories -> $NAME
     Permissions: Contents RW, Pull requests RW, Metadata RO
  2. Open $DEST_ROOT in VS Code -> "Dev Containers: Reopen in Container"
  3. In the container terminal:
       gh auth login --hostname github.com --git-protocol https   # paste the token
       bash .devcontainer/setup.sh
       claude        # then /login
       codex login
  4. Commit .devcontainer/ to the repo when you are happy with it.

EOF
