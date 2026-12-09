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
  "server.port|scalar" "server.host|scalar" "server.name|scalar" "server.publicBaseUrl|scalar" "xpack.security.cookieName|scalar"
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

KB_BACKED_UP=false
kb_backup() {
  $KB_BACKED_UP && return 0
  cp -p "$P_HOME/config/kibana.yml" "$P_HOME/config/kibana.yml.bak.$(date +%Y%m%d%H%M%S)"
  KB_BACKED_UP=true
}

# Several instances behind a load balancer: publicBaseUrl, host, cookie name, hints.
kibana_lb_menu() {
  section "Load balancer / multiple instances"
  info "Instances behind one load balancer must share the same keys, auth settings, publicBaseUrl and version."
  confirm "Configure this instance for a load balancer?" "n" || return 1
  kb_backup
  kibana_lb_setup "$P_HOME"
}

# Encryption keys: generate missing ones, paste, copy from another host (ssh), or show.
kibana_keys_menu() {
  local mode
  section "Encryption keys (shared across instances)"
  info "All Kibana instances of one cluster need identical xpack.*.encryptionKey values and auth/session settings."
  confirm "Change or sync the encryption keys?" "n" || return 1
  info "  generate = create keys that are not set yet"
  info "  ssh      = copy the shared settings from another Kibana host"
  info "  paste    = type the three keys of an existing instance"
  info "  show     = print this host's shared settings, to copy to other instances"
  ask mode "Action (generate/ssh/paste/show)" "ssh"
  [[ "$mode" == "show" ]] || kb_backup
  kibana_keys_setup "$P_HOME" "$mode"
  [[ "$KB_KEYS_CHANGED" == true ]]
}

# HTTPS for browsers (server.ssl.*): enable with your own cert, self-signed, or disable.
kibana_https_menu() {
  local yml="$P_HOME/config/kibana.yml" mode pub
  section "HTTPS for browsers (server.ssl)"
  info "Current: server.ssl.enabled=$(yml_get "$yml" server.ssl.enabled || true)"
  confirm "Change HTTPS settings?" "n" || return 1
  info "existing    = your own certificate (PEM cert + key, or a PKCS#12 keystore)"
  info "self-signed = generate one with openssl (testing only)"
  info "disable     = turn HTTPS off (certificate settings stay in kibana.yml)"
  ask mode "Action (existing/self-signed/disable)" "existing"
  kb_backup
  kibana_https_setup "$P_HOME" "$mode"
  pub="$(yml_get "$yml" server.publicBaseUrl)"
  if [[ "$mode" != "disable" && "$pub" == http://* ]]; then
    if confirm "server.publicBaseUrl is '$pub'. Switch it to https://?" "y"; then
      yml_set "$yml" server.publicBaseUrl "\"https://${pub#http://}\""
    fi
  elif [[ "$mode" == "disable" && "$pub" == https://* ]]; then
    info "NOTE: server.publicBaseUrl is '$pub'. Keep it if a proxy terminates HTTPS in front of Kibana."
  fi
  return 0
}

extra_reconfigure() {
  local any=1
  kibana_lb_menu && any=0
  kibana_keys_menu && any=0
  kibana_https_menu && any=0
  return $any
}

reconfigure_product
