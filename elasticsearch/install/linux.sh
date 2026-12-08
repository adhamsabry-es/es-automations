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

# ---------------------------------------------------------------- helpers ----

ask() { # ask VAR "Prompt" [default]
  local var="$1" prompt="$2" default="${3:-}" reply=""
  if $ASSUME_YES; then
    reply="$default"
  else
    if [[ -n "$default" ]]; then
      read -r -p "$prompt [$default]: " reply || true
    else
      read -r -p "$prompt (blank = skip): " reply || true
    fi
    reply="${reply:-$default}"
  fi
  printf -v "$var" '%s' "$reply"
}

confirm() { # confirm "Question" default(y|n)
  local q="$1" default="${2:-n}" reply=""
  if $ASSUME_YES; then reply="$default"; else
    read -r -p "$q [$default]: " reply || true
    reply="${reply:-$default}"
  fi
  [[ "$reply" =~ ^[Yy] ]]
}

section() { printf '\n==== %s ====\n' "$1"; }
info()    { printf '  %s\n' "$1"; }
die()     { printf 'ERROR: %s\n' "$1" >&2; exit 1; }

# "a, b" -> [ "a", "b" ]   (YAML flow list of quoted strings)
quoted_list() {
  local out="" item
  IFS=',' read -ra items <<<"$1"
  for item in "${items[@]}"; do
    item="$(echo "$item" | xargs)"
    [[ -n "$item" ]] && out+="${out:+, }\"$item\""
  done
  echo "[ $out ]"
}

# "master, data" -> [ master, data ]
bare_list() {
  local out="" item
  IFS=',' read -ra items <<<"$1"
  for item in "${items[@]}"; do
    item="$(echo "$item" | xargs)"
    [[ -n "$item" ]] && out+="${out:+, }$item"
  done
  echo "[ $out ]"
}

YML_LINES=()
add_yml() { [[ -n "$2" ]] && YML_LINES+=("$1: $2"); return 0; }

sha_check() {
  if command -v shasum >/dev/null 2>&1; then shasum -a 512 -c "$1"
  elif command -v sha512sum >/dev/null 2>&1; then sha512sum -c "$1"
  else die "Neither shasum nor sha512sum found; cannot verify download."; fi
}

# ------------------------------------------------------------- preflight ----

[[ "$(uname -s)" == "Linux" ]] || die "This script is for Linux only."
[[ $EUID -ne 0 ]] || die "Elasticsearch refuses to run as root. Run this script as a regular user (sudo is requested only when needed)."

case "$(uname -m)" in
  x86_64)        ARCH="x86_64" ;;
  aarch64|arm64) ARCH="aarch64" ;;
  *) die "Unsupported architecture: $(uname -m)" ;;
esac

for tool in wget tar; do
  command -v "$tool" >/dev/null 2>&1 || die "'$tool' is required but not installed."
done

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

add_yml cluster.name "$CLUSTER_NAME"
add_yml node.name "$NODE_NAME"
[[ -n "$NODE_ROLES" ]] && add_yml node.roles "$(bare_list "$NODE_ROLES")"
add_yml path.data "$PATH_DATA"
add_yml path.logs "$PATH_LOGS"
add_yml network.host "$NETWORK_HOST"
add_yml http.port "$HTTP_PORT"
add_yml transport.port "$TRANSPORT_PORT"
[[ -n "$SEED_HOSTS" ]] && add_yml discovery.seed_hosts "$(quoted_list "$SEED_HOSTS")"
[[ -n "$INITIAL_MASTERS" ]] && add_yml cluster.initial_master_nodes "$(quoted_list "$INITIAL_MASTERS")"

section "Security & memory settings"
info "Security is auto-configured on first start (TLS + elastic password) when enabled."
ask SECURITY_ENABLED "xpack.security.enabled (true/false)" "true"
info "bootstrap.memory_lock locks the heap in RAM to prevent swapping (needs memlock limit below)."
ask MEMORY_LOCK "bootstrap.memory_lock (true/false)" ""
add_yml xpack.security.enabled "$SECURITY_ENABLED"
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
if [[ -n "$MAX_MAP_COUNT$NOFILE$NPROC$MEMLOCK" ]] || $DISABLE_SWAP; then
  if confirm "Apply the system settings above with sudo?" "y"; then APPLY_SYS=true; fi
fi

if $APPLY_SYS; then
  command -v sudo >/dev/null 2>&1 || die "sudo not available; apply system settings manually."
  if [[ -n "$MAX_MAP_COUNT" ]]; then
    echo "vm.max_map_count=$MAX_MAP_COUNT" | sudo tee /etc/sysctl.d/99-elasticsearch.conf >/dev/null
    sudo sysctl -w vm.max_map_count="$MAX_MAP_COUNT"
  fi
  if [[ -n "$NOFILE$NPROC$MEMLOCK" ]]; then
    LIMITS_FILE=/etc/security/limits.d/99-elasticsearch.conf
    {
      [[ -n "$NOFILE"  ]] && printf '%s - nofile %s\n' "$USER" "$NOFILE"
      [[ -n "$NPROC"   ]] && printf '%s - nproc %s\n' "$USER" "$NPROC"
      [[ -n "$MEMLOCK" ]] && printf '%s - memlock %s\n' "$USER" "$MEMLOCK"
    } | sudo tee "$LIMITS_FILE" >/dev/null
    info "Wrote $LIMITS_FILE for user '$USER'. Log out and back in for ulimit changes to apply."
  fi
  $DISABLE_SWAP && sudo swapoff -a
else
  info "Skipped. Apply manually if needed before running in production."
fi

# ----------------------------------------------------------- 6. start ----

section "Start Elasticsearch"
if confirm "Start Elasticsearch now?" "y"; then
  ask RUN_MODE "Run mode (foreground/daemon)" "foreground"
  cd "$ES_HOME"
  if [[ "$RUN_MODE" == "daemon" ]]; then
    ask PID_FILE "PID file" "$ES_HOME/elasticsearch.pid"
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
  info "Start later with: cd $ES_HOME && ./bin/elasticsearch"
fi

info "Verify with: curl --cacert $ES_HOME/config/certs/http_ca.crt -u elastic https://localhost:${HTTP_PORT:-9200}"
