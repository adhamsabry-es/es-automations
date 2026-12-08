#!/usr/bin/env bash
#
# Interactive uninstaller for a Beat (Filebeat, Metricbeat, Heartbeat, Auditbeat,
# Packetbeat) installed by beats/install/linux.sh.
#
# Usage: ./linux.sh [--yes]
#   --yes   Accept defaults. Destructive prompts default to "no", so data
#           (including the keystore), logs and config are kept.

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

BEATS="filebeat metricbeat heartbeat auditbeat packetbeat"
info "Beats: $BEATS"
ask BEAT "Which Beat" "filebeat"
[[ " $BEATS " == *" $BEAT "* ]] || die "Unknown Beat '$BEAT'. Choose one of: $BEATS"

U_PRODUCT="$BEAT" U_LABEL="$BEAT" U_GLOB="$BEAT-*" U_BIN="$BEAT"
U_PGREP="^@HOME@/$BEAT( |\$)"
U_CONF="$BEAT.yml modules.d" U_DATA="data" U_LOGS="logs"

uninstall_product
