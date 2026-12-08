#!/usr/bin/env bash
#
# Interactive installer for a Beat (Filebeat, Metricbeat, Heartbeat, Auditbeat or
# Packetbeat) from the Linux archive (.tar.gz).
# Based on: https://www.elastic.co/docs/reference/beats/filebeat/filebeat-installation-configuration
#
# Every option is prompted with its default in [brackets]. Press Enter to accept
# the default. Options with no default are skipped when left blank.
#
# Usage: ./linux.sh [--yes]
#   --yes   Accept all defaults without prompting (blank options stay unset).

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
require_non_root
ARCH="$(detect_arch)"
require_tools wget tar curl

BEATS="filebeat metricbeat heartbeat auditbeat packetbeat"
info "Beats: $BEATS"
ask BEAT "Which Beat" "filebeat"
[[ " $BEATS " == *" $BEAT "* ]] || die "Unknown Beat '$BEAT'. Choose one of: $BEATS"

# --------------------------------------------------------- 1. install ----

section "Installation"
ask VERSION     "$BEAT version" "9.6.0"
ask INSTALL_DIR "Directory to download and extract into" "$PWD"
require_no_spaces "$INSTALL_DIR"
mkdir -p "$INSTALL_DIR"
INSTALL_DIR="$(cd "$INSTALL_DIR" && pwd)"

ARCHIVE="${BEAT}-${VERSION}-linux-${ARCH}.tar.gz"
URL="https://artifacts.elastic.co/downloads/beats/${BEAT}/${ARCHIVE}"
B_HOME="$INSTALL_DIR/${BEAT}-${VERSION}-linux-${ARCH}"
CONF="$B_HOME/$BEAT.yml"

ensure_archive "$URL" "$INSTALL_DIR" "$B_HOME"

RUN_AS="$USER"
EXTRA_ARGS=""
if [[ "$BEAT" == "auditbeat" || "$BEAT" == "packetbeat" ]]; then
  info "$BEAT needs root privileges (kernel audit / packet capture); it will run as a systemd service as root."
  RUN_AS="root"
  EXTRA_ARGS=" --strict.perms=false"
fi

# ------------------------------------------------------ 2. configuration ----

section "General ($BEAT.yml)"
ask B_NAME "name (shipper name)" "$(hostname -s)"
ask B_TAGS "tags (comma separated)" ""
ask B_LOG  "logging.level" "info"
[[ -n "$B_NAME" ]] && yml_set "$CONF" name "\"$B_NAME\""
[[ -n "$B_TAGS" ]] && yml_set "$CONF" tags "$(quoted_list "$B_TAGS")"
[[ -n "$B_LOG" ]]  && yml_set "$CONF" logging.level "$B_LOG"

section "Output"
info "Only one output can be active. The default Elasticsearch block is replaced by your choice."
ask OUTPUT "Output (elasticsearch/logstash)" "elasticsearch"
yml_drop_block "$CONF" output.elasticsearch
SECRET_PASS=""

case "$OUTPUT" in
  elasticsearch)
    ask B_HOSTS "output.elasticsearch.hosts (comma separated)" "https://localhost:9200"
    ask B_USER  "output.elasticsearch.username" ""
    ask_secret SECRET_PASS "Password (stored in the Beats keystore as ES_PWD)"
    info "TLS: provide a CA file OR a CA fingerprint (sha256, from elasticsearch-keystore / certs)."
    ask B_CA "output.elasticsearch.ssl.certificate_authorities (path to http_ca.crt)" ""
    ask B_FP "output.elasticsearch.ssl.ca_trusted_fingerprint" ""
    yml_set "$CONF" output.elasticsearch.hosts "$(quoted_list "$B_HOSTS")"
    [[ -n "$B_USER" ]] && yml_set "$CONF" output.elasticsearch.username "\"$B_USER\""
    [[ -n "$B_CA" ]]   && yml_set "$CONF" output.elasticsearch.ssl.certificate_authorities "$(quoted_list "$B_CA")"
    [[ -n "$B_FP" ]]   && yml_set "$CONF" output.elasticsearch.ssl.ca_trusted_fingerprint "\"$B_FP\""
    if [[ -n "$SECRET_PASS" ]]; then
      ( cd "$B_HOME"
        [[ -f "data/$BEAT.keystore" ]] || "./$BEAT" keystore create
        printf '%s' "$SECRET_PASS" | "./$BEAT" keystore add ES_PWD --stdin --force )
      yml_set "$CONF" output.elasticsearch.password '"${ES_PWD}"'
    fi
    ;;
  logstash)
    ask B_HOSTS "output.logstash.hosts (comma separated)" "localhost:5044"
    yml_set "$CONF" output.logstash.hosts "$(quoted_list "$B_HOSTS")"
    ;;
  *) die "Unknown output '$OUTPUT' (use elasticsearch or logstash)." ;;
esac

info "setup.kibana.host is used by '$BEAT setup' to load dashboards. Blank = skip."
ask B_KIBANA "setup.kibana.host (e.g. http://localhost:5601)" ""
[[ -n "$B_KIBANA" ]] && yml_set "$CONF" setup.kibana.host "\"$B_KIBANA\""

if [[ "$BEAT" == "filebeat" || "$BEAT" == "metricbeat" ]]; then
  section "Modules"
  ask B_MODULES "Modules to enable (comma separated, e.g. system,nginx)" "system"
  if [[ -n "$B_MODULES" ]]; then
    # shellcheck disable=SC2086
    ( cd "$B_HOME" && "./$BEAT" modules enable ${B_MODULES//,/ } )
  fi
fi

section "Test & setup"
if confirm "Test the connection to the output now?" "y"; then
  ( cd "$B_HOME" && "./$BEAT" test output ) || info "WARNING: output test failed; check hosts and credentials."
fi
if confirm "Load index templates and dashboards now ('$BEAT setup', needs Elasticsearch and Kibana)?" "n"; then
  ( cd "$B_HOME" && "./$BEAT" setup -e ) || info "WARNING: setup failed; run it later after fixing the connection."
fi

# ----------------------------------------------------- 3. record & start ----

REC="$(product_record "$BEAT")"
mkdir -p "$(dirname "$REC")"
{
  echo "HOME=$B_HOME"
  echo "INSTALL_DIR=$INSTALL_DIR"
  echo "ARCHIVE=$ARCHIVE"
  echo "PID_FILE=$B_HOME/$BEAT.pid"
  echo "LOG_FILE=$B_HOME/logs/$BEAT-console.log"
  echo "START_CMD=$B_HOME/$BEAT -e -c $B_HOME/$BEAT.yml --path.home $B_HOME${EXTRA_ARGS}"
  echo "ENV="
  echo "RUN_USER=$RUN_AS"
} > "$REC"

HINT="Check the output with: cd $B_HOME && ./$BEAT test output"
[[ "$BEAT" == "heartbeat" ]] && HINT+="   (ICMP monitors need root or: sudo setcap cap_net_raw+ep $B_HOME/heartbeat)"
finish_install "$REC" "$BEAT" "$BEAT" "$HINT"
