#!/usr/bin/env bash
# Install a user-space symlink pointing to this checkout's subtitleme launcher
# (and optionally the repo agent skill). Runtime/models stay in the checkout.
set -euo pipefail
ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
PREFIX="${HOME}/.local"
SKILL_LINK="${HOME}/.agents/skills/subtitleme"
SKILL_SRC="$ROOT/.opencode/skills/subtitleme"
DO_SKILL=1
UNINSTALL=0
FORCE=0

while [ "$#" -gt 0 ]; do
  case "$1" in
    --prefix)
      [ "$#" -ge 2 ] || { echo "missing value for --prefix" >&2; exit 2; }
      PREFIX="$2"
      shift 2
      ;;
    --no-skill)
      DO_SKILL=0
      shift
      ;;
    --uninstall)
      UNINSTALL=1
      shift
      ;;
    --force)
      FORCE=1
      shift
      ;;
    --help|-h)
      cat <<'USAGE'
Install user-space pointer(s) to this SubtitleMe checkout.

Usage: scripts/install.sh [--prefix DIR] [--no-skill] [--force]
       scripts/install.sh --uninstall [--prefix DIR]

  --prefix DIR   install command under DIR/bin/subtitleme (default: ~/.local)
  --no-skill     skip ~/.agents/skills/subtitleme link
  --force        replace an existing target at the link paths
  --uninstall    remove installed symlinks pointing to this checkout
USAGE
      exit 0
      ;;
    *)
      echo "unknown option: $1" >&2
      exit 2
      ;;
  esac
done

CMD_SRC="$ROOT/subtitleme"
CMD_LINK="$PREFIX/bin/subtitleme"
SKILL_REAL=$(readlink -f "$SKILL_SRC" 2>/dev/null || printf '%s' "$SKILL_SRC")

remove_link() {
  local link="$1" expected="$2"
  if [ -L "$link" ]; then
    local resolved
    resolved=$(readlink -f "$link" 2>/dev/null || true)
    if [ "$resolved" = "$expected" ]; then
      rm -f "$link"
      echo "removed $link"
    else
      echo "skip $link (points elsewhere: ${resolved:-unknown})"
    fi
  elif [ -e "$link" ]; then
    echo "skip $link (not a symlink)" >&2
  fi
}

if [ "$UNINSTALL" -eq 1 ]; then
  remove_link "$CMD_LINK" "$(readlink -f "$CMD_SRC")"
  if [ "$DO_SKILL" -eq 1 ]; then
    remove_link "$SKILL_LINK" "$SKILL_REAL"
  fi
  exit 0
fi

if [ ! -x "$ROOT/bin/subtitleme" ]; then
  echo "error: $ROOT/bin/subtitleme not found; run scripts/bootstrap.sh first" >&2
  exit 1
fi

mkdir -p "$PREFIX/bin"
link_or_fail() {
  local link="$1" target="$2"
  if [ -L "$link" ]; then
    local resolved
    resolved=$(readlink -f "$link" 2>/dev/null || true)
    if [ "$resolved" = "$(readlink -f "$target")" ]; then
      ln -sfn "$target" "$link"
      echo "ok $link -> $target"
      return 0
    fi
  fi
  if [ -e "$link" ] && [ "$FORCE" -ne 1 ]; then
    echo "error: $link already exists (use --force to replace)" >&2
    return 1
  fi
  if [ "$FORCE" -eq 1 ]; then rm -rf "$link"; fi
  ln -s "$target" "$link"
  echo "ok $link -> $target"
}

link_or_fail "$CMD_LINK" "$CMD_SRC"
if [ "$DO_SKILL" -eq 1 ]; then
  if [ -d "$SKILL_SRC" ]; then
    mkdir -p "$(dirname "$SKILL_LINK")"
    link_or_fail "$SKILL_LINK" "$SKILL_SRC"
  else
    echo "note: skill source not found: $SKILL_SRC (skipped)" >&2
  fi
fi

case ":${PATH}:" in
  *":$PREFIX/bin:"*) ;;
  *) echo "note: $PREFIX/bin is not in PATH; add it to use 'subtitleme' directly" ;;
esac
echo "installed pointer to $ROOT (runtime/models stay in the checkout)"
echo "verify: subtitleme doctor"
