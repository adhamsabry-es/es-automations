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
    tar -xzf "$ARCHIVE" 2> >(grep -v "Ignoring unknown extended header keyword" >&2 || true)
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

section "Cluster membership"
info "Join an existing, security-enabled cluster as an additional node using an enrollment token."
info "Create one on any existing node:  bin/elasticsearch-create-enrollment-token -s node  (valid 30 minutes, one per node)."
info "You are asked for the token only right before the first start, so it cannot expire while you configure."
if confirm "Join an existing cluster?" "n"; then JOIN=true; else JOIN=false; fi

section "Node & cluster settings (elasticsearch.yml)"
if $JOIN; then
  info "cluster.name MUST match the cluster you are joining (GET _cluster/health on an existing node shows it)."
  CLUSTER_NAME=""
  while [[ -z "$CLUSTER_NAME" ]]; do ask CLUSTER_NAME "cluster.name (required)" ""; done
else
  ask CLUSTER_NAME "cluster.name" "elasticsearch"
fi
ask NODE_NAME    "node.name" "$(hostname -s)"
info "node.roles examples: master, data, ingest, ml, remote_cluster_client (comma separated). Blank = all roles."
ask NODE_ROLES   "node.roles" ""
ask PATH_DATA    "path.data" "$ES_HOME/data"
ask PATH_LOGS    "path.logs" "$ES_HOME/logs"
info "network.host: 127.0.0.1 is loopback-only. Any non-loopback value enables production bootstrap checks."
NETWORK_DEFAULT="127.0.0.1"
if $JOIN; then
  NETWORK_DEFAULT="0.0.0.0"
  info "Joining a cluster needs a non-loopback address so the other nodes can reach this one on the transport port."
fi
ask NETWORK_HOST "network.host" "$NETWORK_DEFAULT"
if $JOIN; then
  case "$NETWORK_HOST" in
    127.*|localhost|::1) info "WARNING: '$NETWORK_HOST' is loopback; other nodes will not be able to reach this node." ;;
  esac
fi
ask HTTP_PORT    "http.port" "9200"
ask TRANSPORT_PORT "transport.port" "9300"
SEED_HOSTS="" INITIAL_MASTERS="" DISCOVERY_TYPE=""
if $JOIN; then
  info "discovery.seed_hosts, cluster.initial_master_nodes and discovery.type come from the enrollment token; not asked."
else
  info "Multi-node only. Comma separated, e.g. host1:9300,host2:9300"
  ask SEED_HOSTS   "discovery.seed_hosts" ""
  info "First-time bootstrap of a NEW multi-node cluster only. Comma separated node names."
  ask INITIAL_MASTERS "cluster.initial_master_nodes" ""
  info "discovery.type: 'single-node' for a standalone node. Leave blank for the default (auto-configured when security is untouched)."
  ask DISCOVERY_TYPE "discovery.type" ""
fi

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
SECURITY_DISABLED=false
if $JOIN; then
  info "Security stays enabled: enrollment tokens only work with auto-configured, security-enabled clusters."
elif confirm "Disable security entirely (xpack.security.enabled: false)? Not recommended" "n"; then
  SECURITY_DISABLED=true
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

# A non-loopback network.host without discovery settings fails the bootstrap checks.
if ! $JOIN; then es_discovery_check "$CONF_DIR/elasticsearch.yml" || true; fi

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
  $JOIN && echo "JOINED=true"
  true
} > "$RECORD_FILE"

# ----------------------------------------------------------- 6. start ----

START_CMD="cd $ES_HOME && ./bin/elasticsearch"
[[ -n "$ES_PATH_CONF" ]] && START_CMD="export ES_PATH_CONF=$ES_PATH_CONF; $START_CMD"
[[ -n "$ES_JAVA_HOME" ]] && START_CMD="export ES_JAVA_HOME=$ES_JAVA_HOME; $START_CMD"
$JOIN && START_CMD="$START_CMD --enrollment-token <TOKEN>"

# Asks for the enrollment token just in time (it expires after 30 minutes).
get_enrollment_token() {
  info "Create a token on any node of the cluster you are joining (valid 30 minutes, one per node):"
  info "  bin/elasticsearch-create-enrollment-token -s node"
  ask_secret ENROLL_TOKEN "Enrollment token"
  [[ -n "$ENROLL_TOKEN" ]] || die "An enrollment token is required to join a cluster. Create one and start later with: $START_CMD"
  check_enrollment_token "$ENROLL_TOKEN" "$ES_VERSION"
}

join_next_steps() {
  info "The node uses the cluster's existing 'elastic' password (no new one is generated)."
  info "Verify it joined (from any machine that can reach it):"
  info "  curl --cacert $CONF_DIR/certs/http_ca.crt -u elastic https://localhost:${HTTP_PORT:-9200}/_cat/nodes?v"
  info "Shards are rebalanced onto the new node automatically; watch: GET _cat/health?v"
}

section "Start Elasticsearch"
if $SERVICE_ENABLED; then
  # The unit carries its own limits, so it can start right away.
  if $JOIN; then
    if confirm "Join the cluster now? (starts the service once with your enrollment token)" "y"; then
      get_enrollment_token
      # The token is only needed for the first start; it is removed from the unit afterwards.
      ES_EXEC_ARGS="--enrollment-token $ENROLL_TOKEN" write_systemd_unit "$SERVICE_NAME" "$ES_HOME" "$USER" "$NOFILE" "$NPROC" "$UNIT_MEMLOCK"
      sudo systemctl start "$SERVICE_NAME"
      info "Waiting for the node to start and enroll (up to 2 minutes)..."
      if wait_for_https "${HTTP_PORT:-9200}" 120; then info "Node is up."
      else info "WARNING: the node has not answered yet. Check: journalctl -u $SERVICE_NAME -n 50"; fi
      write_systemd_unit "$SERVICE_NAME" "$ES_HOME" "$USER" "$NOFILE" "$NPROC" "$UNIT_MEMLOCK"
      info "Removed the one-time enrollment token from the unit file."
      join_next_steps
    else
      info "To join later, create a fresh token and run: $START_CMD"
    fi
  else
    if confirm "Start the '$SERVICE_NAME' service now?" "y"; then
      sudo systemctl start "$SERVICE_NAME"
      info "Started. It will also start automatically at boot."
    else
      info "Start later with: sudo systemctl start $SERVICE_NAME"
    fi
    info "On first start the elastic password is printed to the logs. Or set one with:"
    info "  $ES_HOME/bin/elasticsearch-reset-password -u elastic"
    info "Enrollment token for Kibana:"
    info "  $ES_HOME/bin/elasticsearch-create-enrollment-token -s kibana"
  fi
  info "Status: systemctl status $SERVICE_NAME      Logs: journalctl -u $SERVICE_NAME -f"
  exit 0
fi

if $LIMITS_APPLIED; then
  # nofile/nproc/memlock only take effect in a NEW login session, so starting
  # now would run with the old limits and fail the bootstrap checks.
  info "System limits were changed. They only apply to new login sessions, so Elasticsearch is NOT started now."
  info "Reboot (or log out and back in), then start it with:"
  info "  $START_CMD"
  if $JOIN; then info "Create a FRESH enrollment token right before starting (tokens last only 30 minutes)."; fi
  if $DISABLE_SWAP; then info "Note: 'swapoff -a' does not survive a reboot; remove swap entries from /etc/fstab to make it permanent."; fi
  if confirm "Reboot now?" "n"; then
    sudo reboot
  fi
  exit 0
fi

if confirm "Start Elasticsearch now?" "y"; then
  ask RUN_MODE "Run mode (foreground/daemon)" "foreground"
  ES_START_ARGS=()
  if $JOIN; then
    get_enrollment_token
    ES_START_ARGS=(--enrollment-token "$ENROLL_TOKEN")
  fi
  cd "$ES_HOME"
  if [[ "$RUN_MODE" == "daemon" ]]; then
    ask PID_FILE "PID file" "$ES_HOME/elasticsearch.pid"
    echo "PID_FILE=$PID_FILE" >> "$RECORD_FILE"
    ./bin/elasticsearch -d -p "$PID_FILE" ${ES_START_ARGS[@]+"${ES_START_ARGS[@]}"}
    info "Started in background (PID file: $PID_FILE). Logs: $PATH_LOGS"
    info "Stop with:  pkill -F $PID_FILE"
    if $JOIN; then
      info "Waiting for the node to start and enroll (up to 2 minutes)..."
      if wait_for_https "${HTTP_PORT:-9200}" 120; then info "Node is up."
      else info "WARNING: the node has not answered yet. Check the logs in $PATH_LOGS"; fi
      join_next_steps
    else
      info "Daemon mode hides the generated password. Reset it with:"
      info "  $ES_HOME/bin/elasticsearch-reset-password -u elastic"
      info "Enrollment token for Kibana:"
      info "  $ES_HOME/bin/elasticsearch-create-enrollment-token -s kibana"
    fi
  else
    if $JOIN; then
      info "Running in foreground and enrolling. In another terminal, verify with:"
      info "  curl --cacert $CONF_DIR/certs/http_ca.crt -u elastic https://localhost:${HTTP_PORT:-9200}/_cat/nodes?v"
    else
      info "Running in foreground. The elastic password and enrollment token print on first start."
    fi
    exec ./bin/elasticsearch ${ES_START_ARGS[@]+"${ES_START_ARGS[@]}"}
  fi
else
  info "Start later with: $START_CMD"
fi

if ! $JOIN; then
  info "Verify with: curl --cacert $ES_HOME/config/certs/http_ca.crt -u elastic https://localhost:${HTTP_PORT:-9200}"
fi
