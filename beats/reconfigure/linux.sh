#!/usr/bin/env bash
#
# Interactive reconfiguration of a Beat installed by beats/install/linux.sh,
# without reinstalling. Every prompt shows the CURRENT value: Enter keeps it, a
# new value replaces it, "-" removes it. Each section is opt-in, so --yes
# changes nothing. Only one output may be active: remove the other with "-".
#
# Usage: ./linux.sh [--yes]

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
U_CONF_FILE="$BEAT.yml"
U_KEYS=(
  "name|scalar" "tags|list" "logging.level|scalar" "setup.kibana.host|scalar"
  "output.elasticsearch.hosts|list" "output.elasticsearch.username|scalar"
  "output.elasticsearch.ssl.certificate_authorities|list"
  "output.elasticsearch.ssl.ca_trusted_fingerprint|scalar"
  "output.logstash.hosts|list"
)
U_SECRETS=("Elasticsearch password (keystore key ES_PWD)|ES_PWD")

product_secret_add() {
  ( cd "$P_HOME"
    [[ -f "data/$BEAT.keystore" ]] || "./$BEAT" keystore create
    printf '%s' "$2" | "./$BEAT" keystore add "$1" --stdin --force )
  info "Reference it in the config as \"\${$1}\" (output.elasticsearch.password is set by the installer)."
}

# Modules (Filebeat / Metricbeat only): enable or disable by name.
extra_reconfigure() {
  [[ "$BEAT" == "filebeat" || "$BEAT" == "metricbeat" ]] || return 1
  section "Modules"
  confirm "Enable or disable modules?" "n" || return 1
  ( cd "$P_HOME" && "./$BEAT" modules list 2>/dev/null | sed -n '/^Enabled:/,/^Disabled:/p' ) || true
  local en dis did=1
  ask en  "Modules to ENABLE (comma separated, e.g. nginx,system)" ""
  ask dis "Modules to DISABLE (comma separated)" ""
  # shellcheck disable=SC2086
  if [[ -n "$en" ]];  then ( cd "$P_HOME" && "./$BEAT" modules enable  ${en//,/ } ); did=0; fi
  # shellcheck disable=SC2086
  if [[ -n "$dis" ]]; then ( cd "$P_HOME" && "./$BEAT" modules disable ${dis//,/ } ); did=0; fi
  return $did
}

reconfigure_product
