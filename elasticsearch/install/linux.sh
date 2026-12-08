#!/usr/bin/env bash
#
# Interactive installer for Elasticsearch from the Linux archive (.tar.gz).
# Based on: https://www.elastic.co/docs/deploy-manage/deploy/self-managed/install-elasticsearch-from-archive-on-linux-macos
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
# Works both from a checkout (./elasticsearch/install/linux.sh) and when piped
# from curl, where there is no local file and the library is fetched instead.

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

YML_LINES=()
add_yml() { [[ -n "$2" ]] && YML_LINES+=("$1: $2"); return 0; }

# ------------------------------------------------------------- preflight ----

require_linux
require_non_root
ARCH="$(detect_arch)"
require_tools wget tar curl

# --------------------------------------------------------- 1. install ----

section "Installation"
ask ES_VERSION  "Elasticsearch version" "9.6.0"
ask INSTALL_DIR "Directory to download and extract into" "$PWD"

mkdir -p "$INSTALL_DIR"
INSTALL_DIR="$(cd "$INSTALL_DIR" && pwd)"
ARCHIVE="elasticsearch-${ES_VERSION}-linux-${ARCH}.tar.gz"
URL="https://artifacts.elastic.co/downloads/elasticsearch/${ARCHIVE}"
ES_HOME="$INSTALL_DIR/elasticsearch-${ES_VERSION}"

if [[ -d "$ES_HOME" ]]; then
  confirm "$ES_HOME already exists. Reuse it and skip download?" "y" \
    || die "Remove or rename $ES_HOME and re-run."
else
  (
    cd "$INSTALL_DIR"
    wget -c "$URL"
    wget -c "${URL}.sha512"
    sha_check "${ARCHIVE}.sha512"
    tar -xzf "$ARCHIVE"
  )
  info "Extracted to $ES_HOME"
fi

# ----------------------------------------- 2. environment / directories ----

section "Environment & directories"
info "ES_PATH_CONF: custom config directory (keeps config outside the install dir so upgrades are easier)."
ask ES_PATH_CONF "ES_PATH_CONF" ""
info "ES_JAVA_HOME: use your own JDK instead of the bundled one."
ask ES_JAVA_HOME "ES_JAVA_HOME" ""
info "ES_TMPDIR: temp directory (default is a private dir under the system temp)."
ask ES_TMPDIR "ES_TMPDIR" ""

CONF_DIR="${ES_PATH_CONF:-$ES_HOME/config}"
if [[ -n "$ES_PATH_CONF" && ! -d "$ES_PATH_CONF" ]]; then
  mkdir -p "$ES_PATH_CONF"
  cp -r "$ES_HOME/config/." "$ES_PATH_CONF/"
  info "Copied default config to $ES_PATH_CONF"
fi
[[ -n "$ES_JAVA_HOME" ]] && export ES_JAVA_HOME
[[ -n "$ES_PATH_CONF" ]] && export ES_PATH_CONF
[[ -n "$ES_TMPDIR" ]] && { mkdir -p "$ES_TMPDIR"; export ES_TMPDIR; }

# -------------------------------------------------- 3. elasticsearch.yml ----

section "Node & cluster settings (elasticsearch.yml)"
ask CLUSTER_NAME "cluster.name" "elasticsearch"
ask NODE_NAME    "node.name" "$(hostname -s)"
info "node.roles examples: master, data, ingest, ml, remote_cluster_client (comma separated). Blank = all roles."
ask NODE_ROLES   "node.roles" ""
ask PATH_DATA    "path.data" "$ES_HOME/data"
ask PATH_LOGS    "path.logs" "$ES_HOME/logs"
info "network.host: 127.0.0.1 is loopback-only. Any non-loopback value enables production bootstrap checks."
ask NETWORK_HOST "network.host" "127.0.0.1"
ask HTTP_PORT    "http.port" "9200"
ask TRANSPORT_PORT "transport.port" "9300"
info "Multi-node only. Comma separated, e.g. host1:9300,host2:9300"
ask SEED_HOSTS   "discovery.seed_hosts" ""
info "First-time bootstrap of a NEW multi-node cluster only. Comma separated node names."
ask INITIAL_MASTERS "cluster.initial_master_nodes" ""
info "discovery.type: 'single-node' for a standalone node. Leave blank for the default (auto-configured when security is untouched)."
ask DISCOVERY_TYPE "discovery.type" ""

add_yml cluster.name "$CLUSTER_NAME"
add_yml node.name "$NODE_NAME"
[[ -n "$NODE_ROLES" ]] && add_yml node.roles "$(bare_list "$NODE_ROLES")"
add_yml path.data "$PATH_DATA"
add_yml path.logs "$PATH_LOGS"
add_yml network.host "$NETWORK_HOST"
add_yml http.port "$HTTP_PORT"
add_yml transport.port "$TRANSPORT_PORT"
add_yml discovery.type "$DISCOVERY_TYPE"
[[ -n "$SEED_HOSTS" ]] && add_yml discovery.seed_hosts "$(quoted_list "$SEED_HOSTS")"
[[ -n "$INITIAL_MASTERS" ]] && add_yml cluster.initial_master_nodes "$(quoted_list "$INITIAL_MASTERS")"

section "Security & memory settings"
info "Security is ON by default and is auto-configured on first start (TLS certs + elastic password)."
info "Do NOT set xpack.security.* here unless you must: any such setting makes Elasticsearch skip auto-configuration,"
info "which then fails the 'Transport SSL must be enabled' bootstrap check on non-loopback hosts."
if confirm "Disable security entirely (xpack.security.enabled: false)? Not recommended" "n"; then
  SECURITY_DISABLED=true
else
  SECURITY_DISABLED=false
fi
info "bootstrap.memory_lock locks the heap in RAM to prevent swapping (needs memlock limit below)."
ask MEMORY_LOCK "bootstrap.memory_lock (true/false)" ""
$SECURITY_DISABLED && add_yml xpack.security.enabled "false"
add_yml bootstrap.memory_lock "$MEMORY_LOCK"

# ---------------------------------------------------------- 4. JVM heap ----

section "JVM heap (config/jvm.options.d)"
info "Default: sized automatically (50% of RAM). Set Xms and Xmx to the same value, e.g. 4g."
ask HEAP "Heap size" ""

# ----------------------------------------------------- write config ----

if [[ ${#YML_LINES[@]} -gt 0 ]]; then
  {
    echo ""
    echo "# --- Added by install script on $(date -u +%Y-%m-%dT%H:%M:%SZ) ---"
    printf '%s\n' "${YML_LINES[@]}"
  } >> "$CONF_DIR/elasticsearch.yml"
  info "Updated $CONF_DIR/elasticsearch.yml"
fi

if [[ -n "$HEAP" ]]; then
  mkdir -p "$CONF_DIR/jvm.options.d"
  printf -- '-Xms%s\n-Xmx%s\n' "$HEAP" "$HEAP" > "$CONF_DIR/jvm.options.d/heap.options"
  info "Wrote $CONF_DIR/jvm.options.d/heap.options"
fi

mkdir -p "$PATH_DATA" "$PATH_LOGS" 2>/dev/null || true

# ------------------------------------------ 5. OS-level system settings ----

section "System settings (require sudo)"
CUR_MAP="$(sysctl -n vm.max_map_count 2>/dev/null || echo unknown)"
CUR_NOFILE="$(ulimit -n)"
info "Current: vm.max_map_count=$CUR_MAP, open files (ulimit -n)=$CUR_NOFILE"

ask MAX_MAP_COUNT "vm.max_map_count (persisted in /etc/sysctl.d/99-elasticsearch.conf)" "262144"
ask NOFILE        "nofile limit (max open file descriptors)" "65535"
ask NPROC         "nproc limit (max threads)" "4096"
info "memlock: 'unlimited' is required if bootstrap.memory_lock is true."
if [[ "$MEMORY_LOCK" == "true" ]]; then MEMLOCK_DEFAULT="unlimited"; else MEMLOCK_DEFAULT=""; fi
ask MEMLOCK "memlock limit" "$MEMLOCK_DEFAULT"
if confirm "Disable swap now with 'swapoff -a' (recommended alternative to memory_lock; not persistent)?" "n"; then
  DISABLE_SWAP=true
else
  DISABLE_SWAP=false
fi

APPLY_SYS=false
LIMITS_APPLIED=false
SYSCTL_APPLIED=false
LIMITS_FILE=/etc/security/limits.d/99-elasticsearch.conf
SYSCTL_FILE=/etc/sysctl.d/99-elasticsearch.conf
if [[ -n "$MAX_MAP_COUNT$NOFILE$NPROC$MEMLOCK" ]] || $DISABLE_SWAP; then
  if confirm "Apply the system settings above with sudo?" "y"; then APPLY_SYS=true; fi
fi

if $APPLY_SYS; then
  command -v sudo >/dev/null 2>&1 || die "sudo not available; apply system settings manually."
  if [[ -n "$MAX_MAP_COUNT" ]]; then
    apply_sysctl "$MAX_MAP_COUNT" "$SYSCTL_FILE"
    SYSCTL_APPLIED=true
  fi
  if [[ -n "$NOFILE$NPROC$MEMLOCK" ]]; then
    apply_limits "$LIMITS_FILE" "$USER" "$NOFILE" "$NPROC" "$MEMLOCK"
    LIMITS_APPLIED=true
    info "Wrote $LIMITS_FILE for user '$USER'."
  fi
  $DISABLE_SWAP && sudo swapoff -a
else
  info "Skipped. Apply manually if needed before running in production."
fi

# ------------------------------------------ 5b. auto-start service ----

section "Auto-start service (systemd)"
SERVICE_ENABLED=false
SERVICE_NAME=""
if has_systemd; then
  info "Creates a systemd unit so Elasticsearch starts automatically when the machine boots (needs sudo)."
  info "The unit sets its own nofile/nproc/memlock limits, so it does not depend on a re-login."
  if confirm "Start Elasticsearch automatically at boot?" "n"; then
    ask SERVICE_NAME "Service name" "elasticsearch"
    SERVICE_ENABLED=true
  fi
else
  info "systemd not detected; skipping auto-start service."
fi

if $SERVICE_ENABLED; then
  command -v sudo >/dev/null 2>&1 || die "sudo not available; cannot create the service."
  UNIT_MEMLOCK="$MEMLOCK"
  [[ "$MEMORY_LOCK" == "true" ]] && UNIT_MEMLOCK="unlimited"
  write_systemd_unit "$SERVICE_NAME" "$ES_HOME" "$USER" "$NOFILE" "$NPROC" "$UNIT_MEMLOCK"
  sudo systemctl enable "$SERVICE_NAME"
  info "Created /etc/systemd/system/$SERVICE_NAME.service and enabled it at boot."
fi

# ------------------------------------------------- install record ----
# Lets uninstall/linux.sh find everything this script created.

RECORD_DIR="${XDG_STATE_HOME:-$HOME/.local/state}/es-automations"
RECORD_FILE="$RECORD_DIR/elasticsearch.env"
mkdir -p "$RECORD_DIR"
{
  echo "ES_HOME=$ES_HOME"
  echo "INSTALL_DIR=$INSTALL_DIR"
  echo "ARCHIVE=$ARCHIVE"
  echo "ES_PATH_CONF=$ES_PATH_CONF"
  echo "PATH_DATA=$PATH_DATA"
  echo "PATH_LOGS=$PATH_LOGS"
  $SYSCTL_APPLIED && echo "SYSCTL_FILE=$SYSCTL_FILE"
  $LIMITS_APPLIED && echo "LIMITS_FILE=$LIMITS_FILE"
  echo "PID_FILE=$ES_HOME/elasticsearch.pid"
  [[ -n "$NOFILE" ]] && echo "NOFILE=$NOFILE"
  [[ -n "$NPROC" ]] && echo "NPROC=$NPROC"
  [[ -n "$MEMLOCK" ]] && echo "MEMLOCK=$MEMLOCK"
  [[ -n "$MAX_MAP_COUNT" ]] && echo "MAX_MAP_COUNT=$MAX_MAP_COUNT"
  $SERVICE_ENABLED && echo "SERVICE_NAME=$SERVICE_NAME"
  true
} > "$RECORD_FILE"

# ----------------------------------------------------------- 6. start ----

START_CMD="cd $ES_HOME && ./bin/elasticsearch"
[[ -n "$ES_PATH_CONF" ]] && START_CMD="export ES_PATH_CONF=$ES_PATH_CONF; $START_CMD"
[[ -n "$ES_JAVA_HOME" ]] && START_CMD="export ES_JAVA_HOME=$ES_JAVA_HOME; $START_CMD"

section "Start Elasticsearch"
if $SERVICE_ENABLED; then
  # The unit carries its own limits, so it can start right away.
  if confirm "Start the '$SERVICE_NAME' service now?" "y"; then
    sudo systemctl start "$SERVICE_NAME"
    info "Started. It will also start automatically at boot."
  else
    info "Start later with: sudo systemctl start $SERVICE_NAME"
  fi
  info "Status: systemctl status $SERVICE_NAME      Logs: journalctl -u $SERVICE_NAME -f"
  info "On first start the elastic password is printed to the logs. Or set one with:"
  info "  $ES_HOME/bin/elasticsearch-reset-password -u elastic"
  info "Enrollment token for Kibana:"
  info "  $ES_HOME/bin/elasticsearch-create-enrollment-token -s kibana"
  exit 0
fi

if $LIMITS_APPLIED; then
  # nofile/nproc/memlock only take effect in a NEW login session, so starting
  # now would run with the old limits and fail the bootstrap checks.
  info "System limits were changed. They only apply to new login sessions, so Elasticsearch is NOT started now."
  info "Reboot (or log out and back in), then start it with:"
  info "  $START_CMD"
  if $DISABLE_SWAP; then info "Note: 'swapoff -a' does not survive a reboot; remove swap entries from /etc/fstab to make it permanent."; fi
  if confirm "Reboot now?" "n"; then
    sudo reboot
  fi
  exit 0
fi

if confirm "Start Elasticsearch now?" "y"; then
  ask RUN_MODE "Run mode (foreground/daemon)" "foreground"
  cd "$ES_HOME"
  if [[ "$RUN_MODE" == "daemon" ]]; then
    ask PID_FILE "PID file" "$ES_HOME/elasticsearch.pid"
    echo "PID_FILE=$PID_FILE" >> "$RECORD_FILE"
    ./bin/elasticsearch -d -p "$PID_FILE"
    info "Started in background (PID file: $PID_FILE). Logs: $PATH_LOGS"
    info "Stop with:  pkill -F $PID_FILE"
    info "Daemon mode hides the generated password. Reset it with:"
    info "  $ES_HOME/bin/elasticsearch-reset-password -u elastic"
    info "Enrollment token for Kibana:"
    info "  $ES_HOME/bin/elasticsearch-create-enrollment-token -s kibana"
  else
    info "Running in foreground. The elastic password and enrollment token print on first start."
    exec ./bin/elasticsearch
  fi
else
  info "Start later with: $START_CMD"
fi

info "Verify with: curl --cacert $ES_HOME/config/certs/http_ca.crt -u elastic https://localhost:${HTTP_PORT:-9200}"
