#!/usr/bin/env bash
#
# Interactive management of an installed Elastic Agent, without reinstalling:
#   status    show the agent and component health
#   reenroll  point the agent at a different Fleet Server / token / CA (elastic-agent enroll)
#   restart   restart the agent service
# For Fleet-managed agents, policies (integrations, outputs) are changed in Kibana > Fleet.
# Uses sudo for the agent commands.
#
# Usage: ./linux.sh [--yes]
#   --yes   Shows status only.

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

section "Action"
info "status   = show agent health"
info "reenroll = enroll again with a new Fleet Server URL / enrollment token / CA (agent restarts)"
info "restart  = restart the elastic-agent service"
ask ACTION "Action (status/reenroll/restart)" "status"

case "$ACTION" in
  status)
    $SUDO "$AGENT_BIN" status || true ;;
  restart)
    $SUDO "$AGENT_BIN" restart && info "Restarted." ;;
  reenroll)
    ask MODE "Mode (fleet/fleet-server)" "fleet"
    [[ "$MODE" == "fleet" || "$MODE" == "fleet-server" ]] || die "Mode must be fleet or fleet-server."
    agent_collect_flags "$MODE"
    info "Will run: $SUDO $AGENT_BIN enroll --force$AGENT_SHOW"
    confirm "Proceed?" "y" || { info "Aborted."; exit 0; }
    $SUDO "$AGENT_BIN" enroll --force ${AGENT_FLAGS[@]+"${AGENT_FLAGS[@]}"}
    info "Re-enrolled. Check with: $SUDO $AGENT_BIN status" ;;
  *) die "Unknown action '$ACTION'." ;;
esac

section "Done"
