#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SRC="$SCRIPT_DIR/mpv"

if [[ ! -d "$SRC" ]]; then
  echo "Error: mpv/ folder not found next to install.sh" >&2
  exit 1
fi

MODE=""
for arg in "$@"; do
  case "$arg" in
    --flatpak) MODE="flatpak" ;;
    --native)  MODE="native" ;;
    -h|--help)
      echo "Usage: $0 [--flatpak | --native]"
      echo "  --flatpak   Install to ~/.var/app/io.mpv.Mpv/config/mpv"
      echo "  --native    Install to ~/.config/mpv"
      echo "  (default)   Auto-detect (prefers Flatpak if io.mpv.Mpv is installed)"
      exit 0
      ;;
    *) echo "Unknown option: $arg" >&2; exit 1 ;;
  esac
done

if [[ -z "$MODE" ]]; then
  if command -v flatpak >/dev/null 2>&1 && flatpak info io.mpv.Mpv >/dev/null 2>&1; then
    MODE="flatpak"
  elif command -v mpv >/dev/null 2>&1; then
    MODE="native"
  else
    echo "Neither Flatpak mpv (io.mpv.Mpv) nor native mpv was detected."
    echo "Install mpv first, or re-run with --flatpak or --native."
    exit 1
  fi
fi

if [[ "$MODE" == "flatpak" ]]; then
  DEST="$HOME/.var/app/io.mpv.Mpv/config/mpv"
else
  DEST="${XDG_CONFIG_HOME:-$HOME/.config}/mpv"
fi

mkdir -p "$(dirname "$DEST")"

if [[ -d "$DEST" ]]; then
  BAK="${DEST}.backup-$(date +%Y%m%d-%H%M%S)"
  echo "Backing up existing config to: $BAK"
  cp -a "$DEST" "$BAK"
  rm -rf "$DEST"
fi

echo "Installing MPV Learning Edition ($MODE) -> $DEST"
cp -a "$SRC" "$DEST"
echo "Done! Launch mpv to start using MPV Learning Edition."
echo "Note: To enable on-demand AI explanations, open Right-Click -> AI settings and enter your API key."
