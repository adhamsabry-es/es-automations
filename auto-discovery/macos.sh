#!/usr/bin/env bash
#
# macOS entry point for auto-discovery. The implementation lives in unix.sh
# (shared with linux.sh); when run via `curl | bash` it is fetched from GitHub.
#
#   ./auto-discovery/macos.sh [options]          # see --help
#   curl -o- https://raw.githubusercontent.com/adhamsabry-es/es-automations/refs/heads/main/auto-discovery/macos.sh | bash
set -euo pipefail

here=""
[[ -n "${BASH_SOURCE[0]:-}" && -f "${BASH_SOURCE[0]}" ]] && here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [[ -n "$here" && -f "$here/unix.sh" ]]; then
  exec bash "$here/unix.sh" "$@"
fi

tmp="$(mktemp)"; trap 'rm -f "$tmp"' EXIT
curl -fsSL "https://raw.githubusercontent.com/adhamsabry-es/es-automations/refs/heads/main/auto-discovery/unix.sh" -o "$tmp"
bash "$tmp" "$@"
