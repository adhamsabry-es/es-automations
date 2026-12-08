#!/usr/bin/env bash
#
# Interactive reconfiguration of a Kibana archive install, without reinstalling.
# Every prompt shows the CURRENT value: Enter keeps it, a new value replaces it,
# "-" removes it. Each section is opt-in, so --yes changes nothing.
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

U_PRODUCT=kibana U_LABEL=Kibana U_GLOB='kibana-*' U_BIN=bin/kibana
U_PGREP='@HOME@/node/'
U_CONF_FILE="config/kibana.yml"
U_KEYS=(
  "server.port|scalar" "server.host|scalar" "server.name|scalar" "server.publicBaseUrl|scalar"
  "elasticsearch.hosts|list" "elasticsearch.username|scalar"
  "elasticsearch.ssl.certificateAuthorities|list" "elasticsearch.ssl.verificationMode|scalar"
  "i18n.locale|scalar"
)
U_SECRETS=(
  "Elasticsearch password|elasticsearch.password"
  "Elasticsearch service account token|elasticsearch.serviceAccountToken"
)
U_HEAP_LABEL="Node.js max heap in MB (--max-old-space-size)"

product_secret_add() { kibana_keystore_add "$P_HOME" "$1" "$2"; }
heap_get() { kibana_heap_get "$P_HOME"; }
heap_set() { kibana_heap_set "$P_HOME" "$1"; }

reconfigure_product
