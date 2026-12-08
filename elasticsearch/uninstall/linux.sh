#!/usr/bin/env bash
#
# Interactive uninstaller for an Elasticsearch archive install created by
# elasticsearch/install/linux.sh (also works for any archive install if you
# point it at the right directory).
#
# Usage: ./linux.sh [--yes]
#   --yes   Accept all defaults. Destructive prompts (data, logs, config)
#           default to "no", so --yes keeps your data.

set -euo pipefail

ASSUME_YES=false
[[ "${1:-}" == "--yes" || "${1:-}" == "-y" ]] && ASSUME_YES=true

# ------------------------------------------------------------ load library ----
# Works both from a checkout and when piped from curl (see install/linux.sh).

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

# ------------------------------------------------------------- helpers ----

# Refuse to delete anything that looks dangerous.
safe_path() {
  local p="$1"
  [[ -n "$p" && "$p" == /* ]] || return 1
  case "$p" in
    /|/home|/root|/etc|/usr|/var|/opt|/tmp|"$HOME"|"$HOME"/) return 1 ;;
  esac
  return 0
}

remove_path() { # remove_path PATH
  if [[ -e "$1" ]]; then rm -rf -- "$1" && info "Removed $1"; fi
}

# ------------------------------------------------------------ preflight ----

require_linux
require_non_root

# -------------------------------------------------- 1. locate install ----

section "Locate installation"

# Defaults recorded by install/linux.sh, if present.
RECORD_FILE="${XDG_STATE_HOME:-$HOME/.local/state}/es-automations/elasticsearch.env"
R_ES_HOME="" R_INSTALL_DIR="" R_ARCHIVE="" R_ES_PATH_CONF="" R_PATH_DATA="" R_PATH_LOGS=""
R_SYSCTL_FILE="" R_LIMITS_FILE="" R_PID_FILE="" R_SERVICE_NAME="" R_JOINED=""
if [[ -f "$RECORD_FILE" ]]; then
  read_install_record "$RECORD_FILE"
  info "Found install record: $RECORD_FILE"
fi

DEFAULT_HOME="$R_ES_HOME"
if [[ -z "$DEFAULT_HOME" ]]; then
  # Fall back to the newest elasticsearch-* directory in the current directory.
  DEFAULT_HOME="$(ls -d "$PWD"/elasticsearch-*/ 2>/dev/null | sort -V | tail -n1 || true)"
  DEFAULT_HOME="${DEFAULT_HOME%/}"
fi

ask ES_HOME "Elasticsearch home directory to remove" "$DEFAULT_HOME"
[[ -n "$ES_HOME" ]] || die "No installation directory given."
ES_HOME="$(cd "$ES_HOME" 2>/dev/null && pwd)" || die "Directory not found."
[[ -x "$ES_HOME/bin/elasticsearch" ]] || die "$ES_HOME does not look like an Elasticsearch install (no bin/elasticsearch)."
safe_path "$ES_HOME" || die "Refusing to remove $ES_HOME."

# Locate config, data and logs (custom locations may be outside ES_HOME).
CONF_DIR="${R_ES_PATH_CONF:-${ES_PATH_CONF:-$ES_HOME/config}}"
YML="$CONF_DIR/elasticsearch.yml"
PATH_DATA="$R_PATH_DATA"; [[ -n "$PATH_DATA" ]] || PATH_DATA="$(yml_get "$YML" path.data)"
PATH_LOGS="$R_PATH_LOGS"; [[ -n "$PATH_LOGS" ]] || PATH_LOGS="$(yml_get "$YML" path.logs)"
PATH_DATA="${PATH_DATA:-$ES_HOME/data}"
PATH_LOGS="${PATH_LOGS:-$ES_HOME/logs}"

info "Install:  $ES_HOME"
info "Config:   $CONF_DIR"
info "Data:     $PATH_DATA"
info "Logs:     $PATH_LOGS"

# ----------------------------------------------------- 2. drain ----

section "Drain this node from its cluster"
SERVICE_NAME=""
if has_systemd; then SERVICE_NAME="$(find_service "$ES_HOME" "$R_SERVICE_NAME")"; fi
PID_FILE="${R_PID_FILE:-$ES_HOME/elasticsearch.pid}"
PIDS="$(find_es_pids "$ES_HOME" "$PID_FILE")"
DRAINED=false
NODE_NAME=""

if [[ -z "${PIDS// /}" ]]; then
  info "The node is not running, so there is nothing to drain."
  info "If it belonged to a multi-node cluster, its shard copies are unavailable until replicas are rebuilt elsewhere."
else
  info "If this node belongs to a multi-node cluster, move its shards to the other nodes BEFORE stopping it."
  info "Otherwise the cluster loses shard copies (yellow/red) until they are rebuilt. Skip this for a single-node install."
  DRAIN_DEFAULT="n"
  [[ "$R_JOINED" == "true" ]] && DRAIN_DEFAULT="y"
  if confirm "Check the cluster and drain this node first?" "$DRAIN_DEFAULT"; then
    HTTP_PORT="$(yml_get "$YML" http.port)"; HTTP_PORT="${HTTP_PORT:-9200}"
    ask ES_API_URL "Cluster URL (any node)" "https://localhost:$HTTP_PORT"
    CA_DEFAULT=""
    [[ -f "$CONF_DIR/certs/http_ca.crt" ]] && CA_DEFAULT="$CONF_DIR/certs/http_ca.crt"
    ask ES_API_CACERT "CA certificate (blank = skip TLS verification)" "$CA_DEFAULT"
    ask ES_API_USER "Username" "elastic"
    ask_secret ES_API_PASS "Password for $ES_API_USER"
    if [[ -z "$ES_API_PASS" ]]; then
      info "No password given; skipping the drain."
    else
      NODE_NAME="$(yml_get "$YML" node.name)"
      [[ -n "$NODE_NAME" ]] || NODE_NAME="$(hostname -s)"
      ask NODE_NAME "This node's name (node.name)" "$NODE_NAME"
      NODES_OUT="$(es_api GET "/_cat/nodes?h=name,node.role" 2>&1 || true)"
      if [[ -z "$NODES_OUT" || "$NODES_OUT" == *'"error"'* || "$NODES_OUT" == *"curl:"* ]]; then
        info "Could not query the cluster (check URL, CA and credentials); skipping the drain."
      else
        NODE_COUNT="$(printf '%s\n' "$NODES_OUT" | grep -c . || true)"
        NODE_ROLE="$(printf '%s\n' "$NODES_OUT" | awk -v n="$NODE_NAME" '$1 == n { print $2 }')"
        info "The cluster has $NODE_COUNT node(s)."
        if [[ "$NODE_COUNT" -le 1 ]]; then
          info "Single-node cluster: there is nowhere to move shards, nothing to drain."
        elif [[ -z "$NODE_ROLE" ]]; then
          info "No node named '$NODE_NAME' in the cluster; check node.name. Skipping the drain."
        else
          if [[ "$NODE_ROLE" == *m* ]]; then
            info "'$NODE_NAME' is master-eligible. Remove master-eligible nodes ONE AT A TIME and keep a majority."
            info "If only two master-eligible nodes remain, first run: POST /_cluster/voting_config_exclusions?node_names=$NODE_NAME"
          fi
          if confirm "Drain '$NODE_NAME' now (exclude it from shard allocation and wait for relocation)?" "y"; then
            if es_drain_node "$NODE_NAME"; then
              DRAINED=true
              info "'$NODE_NAME' holds no shards and is safe to stop."
            else
              confirm "The drain did not finish. Stop and uninstall anyway?" "n" || die "Aborted; the node is still running. The allocation exclusion for '$NODE_NAME' stays set."
            fi
          fi
        fi
      fi
    fi
  fi
fi

# ---------------------------------------------------------- 3. stop ----

section "Stop Elasticsearch"
if [[ -n "$SERVICE_NAME" ]]; then
  info "Found systemd service: $SERVICE_NAME"
  if systemctl is-active --quiet "$SERVICE_NAME" 2>/dev/null; then
    confirm "Stop the '$SERVICE_NAME' service now?" "y" || die "Elasticsearch must be stopped before uninstalling."
    sudo systemctl stop "$SERVICE_NAME"
  fi
fi

PIDS="$(find_es_pids "$ES_HOME" "$PID_FILE")"
if [[ -n "${PIDS// /}" ]]; then
  info "Running process(es): $PIDS"
  confirm "Stop Elasticsearch now?" "y" || die "Elasticsearch must be stopped before uninstalling."
  stop_pids "$PIDS"
else
  info "No running Elasticsearch process found."
fi

# ----------------------------------------------------- 4. what to remove ----

section "What to remove"
info "Data, logs and config are kept unless you say yes."
confirm "Delete DATA ($PATH_DATA)? This destroys all indices" "n" && DEL_DATA=true || DEL_DATA=false
confirm "Delete LOGS ($PATH_LOGS)?" "n" && DEL_LOGS=true || DEL_LOGS=false
confirm "Delete CONFIG ($CONF_DIR) incl. certificates and keystore?" "n" && DEL_CONF=true || DEL_CONF=false

DEL_ARCHIVE=false
ARCHIVE_DIR="${R_INSTALL_DIR:-$(dirname "$ES_HOME")}"
ARCHIVE_NAME="${R_ARCHIVE:-$(basename "$ES_HOME")-linux-$(detect_arch).tar.gz}"
if [[ -f "$ARCHIVE_DIR/$ARCHIVE_NAME" || -f "$ARCHIVE_DIR/$ARCHIVE_NAME.sha512" ]]; then
  confirm "Delete downloaded archive ($ARCHIVE_DIR/$ARCHIVE_NAME and .sha512)?" "y" && DEL_ARCHIVE=true
fi

DEL_SERVICE=false
if [[ -n "$SERVICE_NAME" ]]; then
  confirm "Remove the '$SERVICE_NAME' systemd service (disable at boot and delete the unit file)?" "y" && DEL_SERVICE=true
fi

SYSCTL_FILE="${R_SYSCTL_FILE:-/etc/sysctl.d/99-elasticsearch.conf}"
LIMITS_FILE="${R_LIMITS_FILE:-/etc/security/limits.d/99-elasticsearch.conf}"
DEL_SYS=false
if [[ -f "$SYSCTL_FILE" || -f "$LIMITS_FILE" ]]; then
  info "System settings files found:"
  [[ -f "$SYSCTL_FILE" ]] && info "  $SYSCTL_FILE"
  [[ -f "$LIMITS_FILE" ]] && info "  $LIMITS_FILE"
  confirm "Remove them (needs sudo)? Other Elasticsearch installs on this host would lose these settings" "n" && DEL_SYS=true
fi

# ------------------------------------------------------------ 4. confirm ----

section "Summary"
info "Will remove program files in $ES_HOME"
$DEL_DATA && info "Will DELETE data:   $PATH_DATA"
$DEL_LOGS && info "Will DELETE logs:   $PATH_LOGS"
$DEL_CONF && info "Will DELETE config: $CONF_DIR"
$DEL_ARCHIVE && info "Will delete archive: $ARCHIVE_DIR/$ARCHIVE_NAME"
$DEL_SERVICE && info "Will remove systemd service: $SERVICE_NAME"
$DEL_SYS && info "Will remove system settings files"
confirm "Proceed?" "n" || { info "Aborted. Nothing was removed."; exit 0; }

# ------------------------------------------------------------ 5. remove ----

section "Removing"

KEEP=()   # paths inside ES_HOME that must survive
$DEL_DATA || KEEP+=("$PATH_DATA")
$DEL_LOGS || KEEP+=("$PATH_LOGS")
$DEL_CONF || KEEP+=("$CONF_DIR")

# Delete data/logs/config wherever they live (guarding dangerous paths).
for pair in "$DEL_DATA:$PATH_DATA" "$DEL_LOGS:$PATH_LOGS" "$DEL_CONF:$CONF_DIR"; do
  flag="${pair%%:*}"; path="${pair#*:}"
  if [[ "$flag" == true ]]; then
    safe_path "$path" || { info "Skipping unsafe path: $path"; continue; }
    remove_path "$path"
  fi
done

# Program files: remove everything in ES_HOME except kept directories.
is_kept() {
  local entry="$1" k
  for k in ${KEEP[@]+"${KEEP[@]}"}; do
    [[ "$k" == "$entry" || "$k" == "$entry"/* ]] && return 0
  done
  return 1
}

if [[ ${#KEEP[@]} -eq 0 ]]; then
  remove_path "$ES_HOME"
else
  shopt -s dotglob nullglob
  for entry in "$ES_HOME"/*; do
    is_kept "$entry" || remove_path "$entry"
  done
  shopt -u dotglob nullglob
  # Drop ES_HOME itself if nothing remains.
  rmdir "$ES_HOME" 2>/dev/null && info "Removed $ES_HOME" || info "Kept $ES_HOME (contains preserved data/logs/config)"
fi

if $DEL_ARCHIVE; then
  remove_path "$ARCHIVE_DIR/$ARCHIVE_NAME"
  remove_path "$ARCHIVE_DIR/$ARCHIVE_NAME.sha512"
fi

if $DEL_SERVICE; then
  sudo systemctl disable "$SERVICE_NAME" 2>/dev/null || true
  sudo rm -f -- "/etc/systemd/system/$SERVICE_NAME.service"
  sudo systemctl daemon-reload
  info "Removed systemd service $SERVICE_NAME"
fi

if $DEL_SYS; then
  command -v sudo >/dev/null 2>&1 || die "sudo not available; remove $SYSCTL_FILE and $LIMITS_FILE manually."
  [[ -f "$SYSCTL_FILE" ]] && sudo rm -f -- "$SYSCTL_FILE" && info "Removed $SYSCTL_FILE"
  [[ -f "$LIMITS_FILE" ]] && sudo rm -f -- "$LIMITS_FILE" && info "Removed $LIMITS_FILE"
  info "The running kernel keeps vm.max_map_count until reboot; swap (if disabled) stays off until you run 'sudo swapon -a'."
fi

# Remove the install record once the install directory is gone.
if [[ ! -d "$ES_HOME" && -f "$RECORD_FILE" ]]; then
  rm -f -- "$RECORD_FILE" && info "Removed install record $RECORD_FILE"
fi

section "Done"

if $DRAINED; then
  info "The allocation exclusion for '$NODE_NAME' is still set in the cluster. It is harmless, but clear it"
  info "(from any remaining node) if you will reuse that node name:"
  info "  PUT /_cluster/settings {\"persistent\":{\"cluster.routing.allocation.exclude._name\":null}}"
fi
