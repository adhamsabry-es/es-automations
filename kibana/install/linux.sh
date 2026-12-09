#!/usr/bin/env bash
#
# Interactive installer for Kibana from the Linux archive (.tar.gz).
# Based on: https://www.elastic.co/docs/deploy-manage/deploy/self-managed/install-kibana-from-archive-on-linux-macos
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
ask VERSION     "Kibana version" "9.6.0"
ask INSTALL_DIR "Directory to download and extract into" "$PWD"
require_no_spaces "$INSTALL_DIR"
mkdir -p "$INSTALL_DIR"
INSTALL_DIR="$(cd "$INSTALL_DIR" && pwd)"

ARCHIVE="kibana-${VERSION}-linux-${ARCH}.tar.gz"
URL="https://artifacts.elastic.co/downloads/kibana/${ARCHIVE}"
KB_HOME="$INSTALL_DIR/kibana-${VERSION}"
CONF="$KB_HOME/config/kibana.yml"

ensure_archive "$URL" "$INSTALL_DIR" "$KB_HOME"

# ------------------------------------------------------ 2. server settings ----

section "Load balancer / multiple instances"
info "Several Kibana instances behind a load balancer must share their encryption keys and auth settings,"
info "use the same server.publicBaseUrl and run the same Kibana version."
LB=false
LB_ROLE=""
if confirm "Will this Kibana run behind a load balancer together with other Kibana instances?" "n"; then
  LB=true
  info "  first      = the first instance: generate the shared keys here"
  info "  additional = another instance of an existing Kibana: copy the shared settings from it"
  ask LB_ROLE "Role (first/additional)" "first"
fi

section "Server settings (kibana.yml)"
ask KB_PORT   "server.port" "5601"
ask KB_NAME   "server.name" "$(hostname -s)"
yml_set "$CONF" server.port "$KB_PORT"
yml_set "$CONF" server.name "\"$KB_NAME\""
KB_HOST="" KB_PUBLIC=""
if $LB; then
  info "server.host and server.publicBaseUrl are asked in the load balancer step below."
else
  info "server.host: 'localhost' is loopback-only. Use 0.0.0.0 to allow remote access (and open the port in your firewall)."
  ask KB_HOST   "server.host" "localhost"
  info "server.publicBaseUrl: the URL users type in the browser (needed behind a proxy / for alerting links)."
  ask KB_PUBLIC "server.publicBaseUrl" ""
  yml_set "$CONF" server.host "\"$KB_HOST\""
  [[ -n "$KB_PUBLIC" ]] && yml_set "$CONF" server.publicBaseUrl "\"$KB_PUBLIC\""
fi

# ------------------------------------------------- 2b. HTTPS for browsers ----

section "HTTPS for browsers (server.ssl)"
info "Encrypts traffic between browsers and Kibana. Elasticsearch's auto-configuration does NOT do this for you."
info "  none        = plain HTTP (default)"
info "  existing    = your own certificate (PEM cert + key, or a PKCS#12 keystore)"
info "  self-signed = generate one with openssl (testing only; browsers will warn)"
ask TLS_MODE "HTTPS mode (none/existing/self-signed)" "none"
KB_SCHEME="http"
if [[ "$TLS_MODE" != "none" && -n "$TLS_MODE" ]]; then
  kibana_https_setup "$KB_HOME" "$TLS_MODE"
  KB_SCHEME="https"
  if [[ "$KB_PUBLIC" == http://* ]]; then
    info "WARNING: server.publicBaseUrl starts with http://. Kibana uses it to call its own APIs; change it to https://."
  fi
fi

# ------------------------------------------- 3. connection to Elasticsearch ----

section "Connection to Elasticsearch"
info "Recommended: an enrollment token. On the Elasticsearch node run:"
info "  bin/elasticsearch-create-enrollment-token -s kibana"
ask_secret KB_TOKEN "Enrollment token"

if [[ -n "$KB_TOKEN" ]]; then
  if ( cd "$KB_HOME" && ./bin/kibana-setup --enrollment-token "$KB_TOKEN" ); then
    info "Kibana is configured to talk to Elasticsearch."
  else
    info "WARNING: kibana-setup failed (token expired or Elasticsearch unreachable?). Re-run the reconfigure script or kibana-setup later."
  fi
else
  info "Manual setup (leave blank to keep Kibana's default, http://localhost:9200)."
  info "Use the kibana_system user or a service account token, never the 'elastic' superuser."
  ask ES_HOSTS "elasticsearch.hosts (comma separated, e.g. https://localhost:9200)" ""
  if [[ -n "$ES_HOSTS" ]]; then
    ask ES_USER "elasticsearch.username" "kibana_system"
    ask_secret ES_PASS "elasticsearch.password (stored in the Kibana keystore)"
    ask ES_CA "elasticsearch.ssl.certificateAuthorities (path to http_ca.crt)" ""
    yml_set "$CONF" elasticsearch.hosts "$(quoted_list "$ES_HOSTS")"
    [[ -n "$ES_USER" ]] && yml_set "$CONF" elasticsearch.username "\"$ES_USER\""
    [[ -n "$ES_PASS" ]] && kibana_keystore_add "$KB_HOME" elasticsearch.password "$ES_PASS"
    [[ -n "$ES_CA" ]] && yml_set "$CONF" elasticsearch.ssl.certificateAuthorities "$(quoted_list "$ES_CA")"
  fi
fi

# --------------------------------------------------- 4. keys & memory ----

if $LB; then
  section "Load balancer settings"
  kibana_lb_setup "$KB_HOME"
  KB_HOST="$(yml_get "$CONF" server.host)"
  KB_PUBLIC="$(yml_get "$CONF" server.publicBaseUrl)"
fi

section "Encryption keys & memory"
info "Encryption keys keep saved objects, reports and sessions valid across restarts."
KEYS_DEFAULT="generate"
if $LB && [[ "$LB_ROLE" == "additional" ]]; then
  info "Additional instance: reuse the keys (and auth settings) of an existing instance, do NOT generate new ones."
  KEYS_DEFAULT="ssh"
fi
info "  generate = create new keys;  ssh = copy the shared settings from another host;"
info "  paste = type the keys of an existing instance;  skip = leave unset"
ask KEYS_MODE "Encryption keys (generate/ssh/paste/skip)" "$KEYS_DEFAULT"
if [[ -n "$KEYS_MODE" && "$KEYS_MODE" != "skip" ]]; then
  kibana_keys_setup "$KB_HOME" "$KEYS_MODE"
fi
info "Node.js heap in MB (default is chosen by Node.js)."
ask KB_HEAP "Max old-space size (MB)" ""
[[ -n "$KB_HEAP" ]] && kibana_heap_set "$KB_HOME" "$KB_HEAP"

if $LB; then
  info "To add another instance: run this installer on that host, answer yes to the load balancer question,"
  info "choose 'additional', and use 'ssh' to copy the shared settings from this host ($(hostname -s):$KB_HOME/config/kibana.yml)."
fi

# ----------------------------------------------------- 5. record & start ----

REC="$(product_record kibana)"
mkdir -p "$(dirname "$REC")"
{
  echo "HOME=$KB_HOME"
  echo "INSTALL_DIR=$INSTALL_DIR"
  echo "ARCHIVE=$ARCHIVE"
  echo "PID_FILE=$KB_HOME/kibana.pid"
  echo "LOG_FILE=$KB_HOME/logs/kibana.log"
  echo "START_CMD=$KB_HOME/bin/kibana"
  echo "ENV="
  echo "RUN_USER=$USER"
} > "$REC"

finish_install "$REC" "Kibana" "kibana" \
  "Open ${KB_SCHEME}://${KB_HOST/#0.0.0.0/<this-host>}:${KB_PORT} and sign in as 'elastic' (reset: elasticsearch-reset-password -u elastic). Without an enrollment token, Kibana prints a link and verification code: bin/kibana-verification-code."
