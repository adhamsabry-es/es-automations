#!/usr/bin/env bash
#
# Interactive installer for Logstash from the Linux archive (.tar.gz).
# Based on: https://www.elastic.co/docs/reference/logstash/installing-logstash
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

# --------------------------------------------------------- 1. install ----

section "Installation"
ask VERSION     "Logstash version" "9.6.0"
ask INSTALL_DIR "Directory to download and extract into" "$PWD"
require_no_spaces "$INSTALL_DIR"
mkdir -p "$INSTALL_DIR"
INSTALL_DIR="$(cd "$INSTALL_DIR" && pwd)"

ARCHIVE="logstash-${VERSION}-linux-${ARCH}.tar.gz"
URL="https://artifacts.elastic.co/downloads/logstash/${ARCHIVE}"
LS_HOME="$INSTALL_DIR/logstash-${VERSION}"
CONF="$LS_HOME/config/logstash.yml"

ensure_archive "$URL" "$INSTALL_DIR" "$LS_HOME"

# ------------------------------------------------------ 2. logstash.yml ----

section "Logstash settings (logstash.yml)"
ask LS_NODE    "node.name" "$(hostname -s)"
info "pipeline.workers: blank = number of CPU cores."
ask LS_WORKERS "pipeline.workers" ""
ask LS_BATCH   "pipeline.batch.size" "125"
ask LS_DELAY   "pipeline.batch.delay (ms)" "50"
info "queue.type: 'memory' (default) or 'persisted' (survives restarts; set queue.max_bytes)."
ask LS_QUEUE   "queue.type" "memory"
ask LS_QBYTES  "queue.max_bytes (e.g. 1gb)" ""
ask LS_RELOAD  "config.reload.automatic (true/false)" "false"
ask LS_API_HOST "api.http.host (monitoring API bind address)" "127.0.0.1"
ask LS_API_PORT "api.http.port" "9600"
ask LS_LOG     "log.level" "info"

for pair in node.name:"$LS_NODE" pipeline.workers:"$LS_WORKERS" pipeline.batch.size:"$LS_BATCH" \
            pipeline.batch.delay:"$LS_DELAY" queue.type:"$LS_QUEUE" queue.max_bytes:"$LS_QBYTES" \
            config.reload.automatic:"$LS_RELOAD" api.http.host:"$LS_API_HOST" \
            api.http.port:"$LS_API_PORT" log.level:"$LS_LOG"; do
  [[ -n "${pair#*:}" ]] && yml_set "$CONF" "${pair%%:*}" "${pair#*:}"
done

section "JVM heap"
info "Default is 1g. Set Xms and Xmx to the same value, e.g. 2g."
ask LS_HEAP "Heap size" ""
[[ -n "$LS_HEAP" ]] && logstash_heap_set "$LS_HOME" "$LS_HEAP"

# ------------------------------------------------------- 3. pipeline ----

section "Starter pipeline"
info "Without a pipeline Logstash has nothing to run. This writes config/conf.d/main.conf (edit it any time)."
ask PL_INPUT "Input (beats/stdin/none)" "beats"

if [[ "$PL_INPUT" != "none" && -n "$PL_INPUT" ]]; then
  case "$PL_INPUT" in
    beats)
      ask PL_PORT "Beats listen port" "5044"
      INPUT_BLOCK="  beats {
    port => ${PL_PORT}
  }" ;;
    stdin) INPUT_BLOCK="  stdin { }" ;;
    *) die "Unknown input '$PL_INPUT' (use beats, stdin or none)." ;;
  esac

  info "Output: give Elasticsearch hosts to send events there; blank prints events to the console."
  ask PL_ES_HOSTS "Elasticsearch hosts (comma separated, e.g. https://localhost:9200)" ""
  OUTPUT_BLOCK="  stdout { codec => rubydebug }"
  if [[ -n "$PL_ES_HOSTS" ]]; then
    ask PL_USER "Elasticsearch username" ""
    ask_secret PL_PASS "Elasticsearch password (stored in the pipeline file, mode 600)"
    ask PL_CA "CA certificate path (http_ca.crt)" ""
    ask PL_INDEX "Index / data stream name" ""
    OUTPUT_BLOCK="  elasticsearch {
    hosts => $(quoted_list "$PL_ES_HOSTS")"
    [[ -n "$PL_USER" ]]  && OUTPUT_BLOCK+=$'\n'"    user => \"$PL_USER\""
    [[ -n "$PL_PASS" ]]  && OUTPUT_BLOCK+=$'\n'"    password => \"$PL_PASS\""
    [[ -n "$PL_CA" ]]    && OUTPUT_BLOCK+=$'\n'"    ssl_certificate_authorities => [\"$PL_CA\"]"
    [[ -n "$PL_INDEX" ]] && OUTPUT_BLOCK+=$'\n'"    index => \"$PL_INDEX\""
    OUTPUT_BLOCK+=$'\n'"  }"
  fi

  mkdir -p "$LS_HOME/config/conf.d"
  PL_FILE="$LS_HOME/config/conf.d/main.conf"
  umask 077
  printf 'input {\n%s\n}\n\noutput {\n%s\n}\n' "$INPUT_BLOCK" "$OUTPUT_BLOCK" > "$PL_FILE"
  umask 022
  chmod 600 "$PL_FILE"
  printf -- '- pipeline.id: main\n  path.config: "%s/config/conf.d/*.conf"\n' "$LS_HOME" > "$LS_HOME/config/pipelines.yml"
  info "Wrote $PL_FILE and config/pipelines.yml"
fi

# ----------------------------------------------------- 4. record & start ----

REC="$(product_record logstash)"
mkdir -p "$(dirname "$REC")"
{
  echo "HOME=$LS_HOME"
  echo "INSTALL_DIR=$INSTALL_DIR"
  echo "ARCHIVE=$ARCHIVE"
  echo "PID_FILE=$LS_HOME/logstash.pid"
  echo "LOG_FILE=$LS_HOME/logs/logstash-console.log"
  echo "START_CMD=$LS_HOME/bin/logstash"
  echo "ENV="
  echo "RUN_USER=$USER"
} > "$REC"

finish_install "$REC" "Logstash" "logstash" \
  "Check it with: curl http://${LS_API_HOST}:${LS_API_PORT}   Validate a pipeline: $LS_HOME/bin/logstash -t"
