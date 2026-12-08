#!/usr/bin/env bash
#
# Interactive installer for Elastic Agent from the Linux archive (.tar.gz).
# Based on: https://www.elastic.co/docs/reference/fleet/install-elastic-agents
#
# `elastic-agent install` copies the agent to /opt/Elastic/Agent (or --base-path),
# registers a systemd service and enables it at boot, so no extra auto-start step
# is needed here. It requires root: the script uses sudo for that one command.
#
# Modes:
#   fleet         enroll in Fleet (Fleet Server URL + enrollment token)
#   fleet-server  install this host as a Fleet Server (ES URL + service token)
#   standalone    install without enrolling (configure elastic-agent.yml yourself)
#
# Usage: ./linux.sh [--yes]
#   --yes   Accept defaults. Fleet modes need a URL and token, so they cannot be
#           run with --yes.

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

# ------------------------------------------------------------- preflight ----

require_linux
ARCH="$(detect_arch)"
require_tools wget tar curl
has_systemd || die "The Elastic Agent tar.gz install requires systemd."
set_sudo

# --------------------------------------------------------- 1. download ----

section "Download"
info "The agent version must not be newer than your Fleet Server / Kibana version."
ask VERSION     "Elastic Agent version" "9.6.0"
ask INSTALL_DIR "Directory to download and extract into" "$PWD"
require_no_spaces "$INSTALL_DIR"
mkdir -p "$INSTALL_DIR"
INSTALL_DIR="$(cd "$INSTALL_DIR" && pwd)"

ARCHIVE="elastic-agent-${VERSION}-linux-${ARCH}.tar.gz"
URL="https://artifacts.elastic.co/downloads/beats/elastic-agent/${ARCHIVE}"
EXTRACT_DIR="$INSTALL_DIR/elastic-agent-${VERSION}-linux-${ARCH}"
ensure_archive "$URL" "$INSTALL_DIR" "$EXTRACT_DIR"

# ------------------------------------------------------------ 2. options ----

section "Install options"
ask MODE "Mode (fleet/fleet-server/standalone)" "fleet"
info "Default install location is /opt/Elastic/Agent. A different base path installs to <base>/Elastic/Agent."
ask BASE_PATH "Base path" "/opt"
BASE_PATH="${BASE_PATH%/}"

agent_collect_flags "$MODE"
INSTALL_ARGS=(--non-interactive)
[[ "$BASE_PATH" != "/opt" && -n "$BASE_PATH" ]] && INSTALL_ARGS+=("--base-path=$BASE_PATH")

# ---------------------------------------------------------- 3. install ----

section "Install"
info "Will run: $SUDO $EXTRACT_DIR/elastic-agent install ${INSTALL_ARGS[*]}$AGENT_SHOW"
confirm "Proceed?" "y" || { info "Aborted. The archive stays in $INSTALL_DIR."; exit 0; }

( cd "$EXTRACT_DIR" && $SUDO ./elastic-agent install "${INSTALL_ARGS[@]}" ${AGENT_FLAGS[@]+"${AGENT_FLAGS[@]}"} )

AGENT_BIN="${BASE_PATH:-/opt}/Elastic/Agent/elastic-agent"
REC="$(product_record elastic-agent)"
mkdir -p "$(dirname "$REC")"
{
  echo "AGENT_BIN=$AGENT_BIN"
  echo "INSTALL_DIR=$INSTALL_DIR"
  echo "ARCHIVE=$ARCHIVE"
  echo "EXTRACT_DIR=$EXTRACT_DIR"
  echo "MODE=$MODE"
} > "$REC"

section "Done"
info "Elastic Agent is installed as the 'elastic-agent' systemd service and starts at boot."
info "Status:  $SUDO $AGENT_BIN status"
info "Service: systemctl status elastic-agent      Logs: journalctl -u elastic-agent -f"
[[ "$MODE" == "fleet-server" ]] && info "Agents enroll against https://<this-host>:8220 (or the port you chose). Open that port in your firewall."
if confirm "Delete the extracted installer directory ($EXTRACT_DIR)? The agent no longer needs it" "n"; then
  rm -rf -- "${EXTRACT_DIR:?}"
  info "Removed $EXTRACT_DIR"
fi
