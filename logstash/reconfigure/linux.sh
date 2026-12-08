#!/usr/bin/env bash
#
# Interactive reconfiguration of a Logstash archive install, without reinstalling.
# Every prompt shows the CURRENT value: Enter keeps it, a new value replaces it,
# "-" removes it. Each section is opt-in, so --yes changes nothing.
# Pipelines live in config/conf.d/*.conf; edit those files directly.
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

U_PRODUCT=logstash U_LABEL=Logstash U_GLOB='logstash-*' U_BIN=bin/logstash
U_PGREP='@HOME@/jdk/'
U_CONF_FILE="config/logstash.yml"
U_KEYS=(
  "node.name|scalar" "pipeline.workers|scalar" "pipeline.batch.size|scalar" "pipeline.batch.delay|scalar"
  "queue.type|scalar" "queue.max_bytes|scalar" "config.reload.automatic|scalar"
  "api.http.host|scalar" "api.http.port|scalar" "log.level|scalar"
)
U_SECRETS=()
U_HEAP_LABEL="JVM heap size, e.g. 2g (Xms=Xmx; '-' resets to 1g)"

heap_get() { logstash_heap_get "$P_HOME"; }
heap_set() { logstash_heap_set "$P_HOME" "$1"; }

reconfigure_product
