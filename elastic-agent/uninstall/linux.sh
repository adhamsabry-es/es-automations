#!/usr/bin/env bash
#
# Interactive uninstaller for Elastic Agent installed by elastic-agent/install/linux.sh.
# Runs `elastic-agent uninstall --force`, which stops and removes the systemd
# service and deletes the agent directory (including its local data and logs).
# The agent also disappears from Fleet only after it is unenrolled in Kibana.
#
# Usage: ./linux.sh [--yes]
#   --yes   Accept defaults. The uninstall itself defaults to "no", so --yes
#           does nothing destructive.

set -euo pipefail

ASSUME_YES=false
[[ "${1:-}" == "--yes" || "${1:-}" == "-y" ]] && ASSUME_YES=true

# ------------------------------------------------------------ load library ----
# Works both from a checkout and when piped from curl, where the shared library
# is downloaded instead (see elasticsearch/install/linux.sh).

REPO_RAW_URL="${ES_AUTOMATIONS_RAW_URL:-https://raw.githubusercontent.com/adhamsabry-es/es-automations/refs/heads/main}"
LIB_REL="libs/linux/common.sh"
SCRIPT_DIR=""
[[ -n "${BASH_SOURCE[0]:-}" && -f "${BASH_SOURCE[0]}" ]] && SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

if [[ -n "$SCRIPT_DIR" && -f "$SCRIPT_DIR/../../$LIB_REL" ]]; then
  # shellcheck source=../../libs/linux/common.sh
  source "$SCRIPT_DIR/../../$LIB_REL"
else
  LIB_SRC="$(curl -fsSL "$REPO_RAW_URL/$LIB_REL")" \
    || { echo "ERROR: could not download $REPO_RAW_URL/$LIB_REL" >&2; exit 1; }
  source /dev/stdin <<<"$LIB_SRC"
fi

require_linux
set_sudo

section "Locate installation"

REC="$(product_record elastic-agent)"
R_AGENT_BIN="" R_INSTALL_DIR="" R_ARCHIVE="" R_EXTRACT_DIR=""
read_install_record "$REC"
[[ -f "$REC" ]] && info "Found install record: $REC"
DEFAULT_BIN="${R_AGENT_BIN:-/opt/Elastic/Agent/elastic-agent}"
ask AGENT_BIN "Installed elastic-agent binary" "$DEFAULT_BIN"
[[ -x "$AGENT_BIN" ]] || die "$AGENT_BIN not found or not executable."

section "Uninstall"
info "This stops the elastic-agent service and deletes $(dirname "$AGENT_BIN") (config, data, logs)."
info "Remember to remove the agent from Fleet in Kibana afterwards, or it shows as offline."
confirm "Uninstall Elastic Agent?" "n" || { info "Aborted. Nothing was removed."; exit 0; }

# The uninstall must be run from outside the agent directory.
( cd / && $SUDO "$AGENT_BIN" uninstall --force )
info "Elastic Agent uninstalled."

section "Cleanup"
EXTRACT="${R_EXTRACT_DIR:-}"
ARCHDIR="${R_INSTALL_DIR:-}"
if [[ -n "$EXTRACT" && -d "$EXTRACT" ]]; then
  if confirm "Delete the extracted installer directory ($EXTRACT)?" "y"; then rm -rf -- "${EXTRACT:?}"; info "Removed $EXTRACT"; fi
fi
if [[ -n "$ARCHDIR" && -n "${R_ARCHIVE:-}" && -f "$ARCHDIR/$R_ARCHIVE" ]]; then
  if confirm "Delete the downloaded archive ($ARCHDIR/$R_ARCHIVE and .sha512)?" "y"; then
    rm -f -- "${ARCHDIR:?}/${R_ARCHIVE:?}" "${ARCHDIR:?}/${R_ARCHIVE:?}.sha512"; info "Removed archive"
  fi
fi
[[ -f "$REC" ]] && { rm -f -- "$REC"; info "Removed install record $REC"; }
section "Done"
