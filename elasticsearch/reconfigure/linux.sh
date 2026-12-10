#!/usr/bin/env bash
#
# Interactive reconfiguration of an Elasticsearch archive install, without
# reinstalling. Works on installs created by elasticsearch/install/linux.sh and
# on other archive installs (point it at the right directory).
#
# Every prompt shows the CURRENT value. Enter keeps it, a new value replaces
# it, and "-" removes the setting. Nothing is changed unless you opt in to a
# section, so --yes is a no-op.
#
# Usage: ./linux.sh [--yes]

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

require_linux
require_non_root

# -------------------------------------------------- 1. locate install ----

section "Locate installation"

RECORD_FILE="${XDG_STATE_HOME:-$HOME/.local/state}/es-automations/elasticsearch.env"
R_ES_HOME="" R_ES_PATH_CONF="" R_PID_FILE="" R_SERVICE_NAME=""
R_NOFILE="" R_NPROC="" R_MEMLOCK="" R_MAX_MAP_COUNT=""
read_install_record "$RECORD_FILE"
[[ -f "$RECORD_FILE" ]] && info "Found install record: $RECORD_FILE"

DEFAULT_HOME="$R_ES_HOME"
if [[ -z "$DEFAULT_HOME" ]]; then
  DEFAULT_HOME="$(ls -d "$PWD"/elasticsearch-*/ 2>/dev/null | sort -V | tail -n1 || true)"
  DEFAULT_HOME="${DEFAULT_HOME%/}"
fi

ask ES_HOME "Elasticsearch home directory to reconfigure" "$DEFAULT_HOME"
[[ -n "$ES_HOME" ]] || die "No installation directory given."
ES_HOME="$(cd "$ES_HOME" 2>/dev/null && pwd)" || die "Directory not found."
[[ -x "$ES_HOME/bin/elasticsearch" ]] || die "$ES_HOME does not look like an Elasticsearch install (no bin/elasticsearch)."

ES_PATH_CONF="${R_ES_PATH_CONF:-${ES_PATH_CONF:-}}"
CONF_DIR="${ES_PATH_CONF:-$ES_HOME/config}"
YML="$CONF_DIR/elasticsearch.yml"
[[ -f "$YML" ]] || die "Config file not found: $YML"
PID_FILE="${R_PID_FILE:-$ES_HOME/elasticsearch.pid}"
SERVICE_NAME=""
if has_systemd; then SERVICE_NAME="$(find_service "$ES_HOME" "$R_SERVICE_NAME")"; fi

info "Install: $ES_HOME"
info "Config:  $YML"
info "Service: ${SERVICE_NAME:-none}"
mkdir -p "$(dirname "$RECORD_FILE")"
env_set "$RECORD_FILE" ES_HOME "$ES_HOME"

CHANGED=false          # anything that needs a restart to take effect
HEAP_FILE="$CONF_DIR/jvm.options.d/heap.options"

# reconf_yml KEY [scalar|list|bare]
#   scalar: written as-is        list: "a","b"        bare: master, data
reconf_yml() {
  local key="$1" kind="${2:-scalar}" cur shown answer val
  cur="$(yml_get "$YML" "$key")"
  shown="$cur"
  if [[ "$kind" != scalar && -n "$cur" ]]; then shown="$(list_to_csv "$cur")"; fi
  ask answer "$key" "$shown"
  [[ "$answer" == "$shown" ]] && return 0
  if [[ "$answer" == "-" ]]; then
    yml_unset "$YML" "$key"; info "removed $key"
  else
    case "$kind" in
      list) val="$(quoted_list "$answer")" ;;
      bare) val="$(bare_list "$answer")" ;;
      *)    val="$answer" ;;
    esac
    yml_set "$YML" "$key" "$val"; info "$key: $val"
  fi
  CHANGED=true
}

# --------------------------------------------------- 2. elasticsearch.yml ----

OLD_DATA="$(yml_get "$YML" path.data)"; OLD_DATA="${OLD_DATA:-$ES_HOME/data}"
NEW_DATA="$OLD_DATA"

section "Node & cluster settings (elasticsearch.yml)"
if confirm "Change elasticsearch.yml settings?" "n"; then
  info "Enter keeps the current value, a new value replaces it, '-' removes the setting."
  info "node.roles / discovery.seed_hosts / cluster.initial_master_nodes: comma separated."
  info "xpack.security.* is handled in the separate Security section below."
  cp -p "$YML" "$YML.bak.$(date +%Y%m%d%H%M%S)"
  info "Backed up the current file next to it (elasticsearch.yml.bak.*)."
  reconf_yml cluster.name
  reconf_yml node.name
  reconf_yml node.roles bare
  reconf_yml path.data
  reconf_yml path.logs
  reconf_yml network.host
  reconf_yml http.port
  reconf_yml transport.port
  reconf_yml discovery.seed_hosts list
  reconf_yml cluster.initial_master_nodes list
  reconf_yml discovery.type
  reconf_yml bootstrap.memory_lock
  NEW_DATA="$(yml_get "$YML" path.data)"; NEW_DATA="${NEW_DATA:-$ES_HOME/data}"
  for k in path.data path.logs; do
    v="$(yml_get "$YML" "$k")"
    rk="PATH_$(printf '%s' "${k#path.}" | tr a-z A-Z)"
    if [[ -n "$v" ]]; then env_set "$RECORD_FILE" "$rk" "$v"; else kv_unset "$RECORD_FILE" "$rk" "="; fi
  done
fi

# -------------------------------------------------------- 2a. discovery ----
# Catches the "default discovery settings are unsuitable" bootstrap failure.
if es_discovery_check "$YML"; then $ES_DISCOVERY_FIXED && CHANGED=true; fi

# ---------------------------------------------------------- 2b. security ----

SEC_NEW=false          # security was switched on in this run -> set passwords after restart
CERT_DIR="$CONF_DIR/certs"

section "Security (authentication + TLS)"
SEC_ENABLED="$(yml_get "$YML" xpack.security.enabled)"
info "xpack.security.enabled:            ${SEC_ENABLED:-<unset>}"
info "xpack.security.transport.ssl:      $(yml_get "$YML" xpack.security.transport.ssl.enabled)"
info "xpack.security.http.ssl:           $(yml_get "$YML" xpack.security.http.ssl.enabled)"
[[ -d "$CERT_DIR" ]] && info "Certificates directory:            $CERT_DIR"

if [[ "$SEC_ENABLED" == "true" ]]; then
  info "Security is already enabled. Re-running this section replaces the TLS settings."
fi
info "Enabling security needs a restart. In a multi-node cluster enable it on ALL nodes"
info "with certificates signed by the SAME CA, otherwise the nodes cannot talk to each other."
if confirm "Enable / reconfigure security?" "n"; then
  ES_PATH_CONF="$CONF_DIR"; export ES_PATH_CONF
  ask SEC_SRC "Certificates: generate new (CA + node cert) or use existing PKCS#12 file (generate/existing)" "generate"
  P12=""; P12_PASS=""
  case "$SEC_SRC" in
    existing)
      ask P12 "Path to the node certificate (.p12, contains cert + key + CA)" ""
      [[ -f "$P12" ]] || die "File not found: $P12"
      ask_secret P12_PASS "Password of that file"
      ;;
    generate)
      command -v unzip >/dev/null 2>&1 || true
      DEF_HOST="$(hostname -f 2>/dev/null || hostname)"
      NH="$(yml_get "$YML" network.host)"
      DEF_IP="127.0.0.1"
      # every address of this host: the CLI tools connect to the publish address, so it must be in the cert
      for ip in $(hostname -I 2>/dev/null || true) "$NH"; do
        [[ "$ip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ && "$ip" != "0.0.0.0" && ",$DEF_IP," != *",$ip,"* ]] && DEF_IP="$DEF_IP,$ip"
      done
      ask CERT_NAME "Node name for the certificate" "$(yml_get "$YML" node.name || true)"
      CERT_NAME="${CERT_NAME:-${DEF_HOST%%.*}}"
      ask CERT_DNS "DNS names (comma separated)" "$DEF_HOST,localhost"
      ask CERT_IPS "IP addresses (comma separated)" "$DEF_IP"
      ask CERT_DAYS "Certificate validity in days" "3650"
      ask_secret P12_PASS "Password to protect the node certificate"
      mkdir -p "$CERT_DIR"; chmod 700 "$CERT_DIR"
      CA_P12="$CERT_DIR/elastic-stack-ca.p12"
      CT="$ES_HOME/bin/elasticsearch-certutil"
      if [[ -f "$CA_P12" ]]; then
        info "Reusing existing CA: $CA_P12 (blank CA password)"
      else
        "$CT" ca --silent --days "$CERT_DAYS" --out "$CA_P12" --pass "" >/dev/null
        info "Created CA: $CA_P12 (copy it to other nodes to issue their certs; keep it private)"
      fi
      NODE_P12="$CERT_DIR/$CERT_NAME.p12"
      [[ -f "$NODE_P12" ]] && mv -f "$NODE_P12" "$NODE_P12.bak.$(date +%Y%m%d%H%M%S)"
      args=(cert --silent --ca "$CA_P12" --ca-pass "" --days "$CERT_DAYS" --name "$CERT_NAME" --out "$NODE_P12" --pass "$P12_PASS")
      [[ -n "$CERT_DNS" ]] && args+=(--dns "$CERT_DNS")
      [[ -n "$CERT_IPS" ]] && args+=(--ip "$CERT_IPS")
      "$CT" "${args[@]}" >/dev/null
      chmod 600 "$NODE_P12" "$CA_P12"
      P12="$NODE_P12"
      info "Created node certificate: $NODE_P12"
      ;;
    *) die "Unknown choice '$SEC_SRC'." ;;
  esac

  ask_yes_https="y"
  confirm "Also enable HTTPS on the REST layer (port $(yml_get "$YML" http.port || true))? Recommended" "y" || ask_yes_https="n"

  cp -p "$YML" "$YML.bak.$(date +%Y%m%d%H%M%S)"
  KS="$ES_HOME/bin/elasticsearch-keystore"
  [[ -f "$CONF_DIR/elasticsearch.keystore" ]] || "$KS" create >/dev/null 2>&1 || true
  # P12 inside the config dir is stored relative to it
  P12_REF="$P12"
  [[ "$P12" == "$CONF_DIR/"* ]] && P12_REF="${P12#"$CONF_DIR"/}"
  if [[ "$P12" != "$CONF_DIR/"* ]]; then
    mkdir -p "$CERT_DIR"; cp -p "$P12" "$CERT_DIR/"
    chmod 600 "$CERT_DIR/$(basename "$P12")"
    P12_REF="certs/$(basename "$P12")"
  fi

  yml_set "$YML" xpack.security.enabled true
  yml_set "$YML" xpack.security.transport.ssl.enabled true
  yml_set "$YML" xpack.security.transport.ssl.verification_mode certificate
  yml_set "$YML" xpack.security.transport.ssl.keystore.path "$P12_REF"
  yml_set "$YML" xpack.security.transport.ssl.truststore.path "$P12_REF"
  scopes=(transport)
  if [[ "$ask_yes_https" == "y" ]]; then
    yml_set "$YML" xpack.security.http.ssl.enabled true
    yml_set "$YML" xpack.security.http.ssl.keystore.path "$P12_REF"
    scopes+=(http)
  else
    yml_set "$YML" xpack.security.http.ssl.enabled false
    yml_unset "$YML" xpack.security.http.ssl.keystore.path
  fi
  for sc in "${scopes[@]}"; do
    for kind in keystore truststore; do
      [[ "$sc" == http && $kind == truststore ]] && continue
      key="xpack.security.$sc.ssl.$kind.secure_password"
      "$KS" remove "$key" >/dev/null 2>&1 || true
      if [[ -n "$P12_PASS" ]]; then
        printf '%s' "$P12_PASS" | "$KS" add -x -f "$key" >/dev/null
      fi
    done
  done
  info "Wrote xpack.security.* settings to $YML"
  [[ -n "$P12_PASS" ]] && info "Certificate password stored in the Elasticsearch keystore."
  SEC_HTTPS="$ask_yes_https"
  SEC_NEW=true
  CHANGED=true
fi

# ------------------------------------------------------------ 3. JVM heap ----

section "JVM heap"
HEAP_CUR=""
[[ -f "$HEAP_FILE" ]] && HEAP_CUR="$(sed -n 's/^-Xmx//p' "$HEAP_FILE" | head -n1)"
if confirm "Change the JVM heap size?" "n"; then
  info "Set Xms and Xmx to the same value, e.g. 4g. '-' removes the override (automatic sizing)."
  ask HEAP "Heap size" "$HEAP_CUR"
  if [[ "$HEAP" != "$HEAP_CUR" ]]; then
    if [[ "$HEAP" == "-" ]]; then
      rm -f "$HEAP_FILE"; info "Removed $HEAP_FILE"
    else
      mkdir -p "$(dirname "$HEAP_FILE")"
      printf -- '-Xms%s\n-Xmx%s\n' "$HEAP" "$HEAP" > "$HEAP_FILE"
      info "Wrote $HEAP_FILE"
    fi
    CHANGED=true
  fi
fi

# -------------------------------------------------- 4. system settings ----

section "System settings (require sudo)"
UNIT_STALE=false
if confirm "Change vm.max_map_count / ulimits?" "n"; then
  command -v sudo >/dev/null 2>&1 || die "sudo not available."
  CUR_MAP="${R_MAX_MAP_COUNT:-$(sysctl -n vm.max_map_count 2>/dev/null || echo 262144)}"
  ask MAX_MAP_COUNT "vm.max_map_count" "$CUR_MAP"
  ask NOFILE "nofile limit" "${R_NOFILE:-65535}"
  ask NPROC "nproc limit" "${R_NPROC:-4096}"
  MEMLOCK_DEFAULT="$R_MEMLOCK"
  [[ "$(yml_get "$YML" bootstrap.memory_lock)" == "true" && -z "$MEMLOCK_DEFAULT" ]] && MEMLOCK_DEFAULT="unlimited"
  ask MEMLOCK "memlock limit" "$MEMLOCK_DEFAULT"
  if confirm "Apply with sudo?" "y"; then
    [[ -n "$MAX_MAP_COUNT" ]] && apply_sysctl "$MAX_MAP_COUNT" /etc/sysctl.d/99-elasticsearch.conf
    apply_limits /etc/security/limits.d/99-elasticsearch.conf "$USER" "$NOFILE" "$NPROC" "$MEMLOCK"
    for pair in MAX_MAP_COUNT:"$MAX_MAP_COUNT" NOFILE:"$NOFILE" NPROC:"$NPROC" MEMLOCK:"$MEMLOCK"; do
      [[ -n "${pair#*:}" ]] && env_set "$RECORD_FILE" "${pair%%:*}" "${pair#*:}"
    done
    env_set "$RECORD_FILE" SYSCTL_FILE /etc/sysctl.d/99-elasticsearch.conf
    env_set "$RECORD_FILE" LIMITS_FILE /etc/security/limits.d/99-elasticsearch.conf
    info "Limits apply to new login sessions (log out/in or reboot) for manually started nodes."
    UNIT_STALE=true
    CHANGED=true
  fi
fi

# ------------------------------------------------- 5. auto-start service ----

section "Auto-start service (systemd)"
ES_JAVA_HOME="${ES_JAVA_HOME:-}"; ES_TMPDIR="${ES_TMPDIR:-}"
for v in ES_PATH_CONF ES_JAVA_HOME ES_TMPDIR; do [[ -n "${!v}" ]] && export "$v"; done

unit_limits() { # sets U_NOFILE U_NPROC U_MEMLOCK from record
  U_NOFILE="${R_NOFILE:-65535}"; U_NPROC="${R_NPROC:-4096}"; U_MEMLOCK="$R_MEMLOCK"
  [[ -n "${NOFILE:-}" ]] && U_NOFILE="$NOFILE"
  [[ -n "${NPROC:-}" ]] && U_NPROC="$NPROC"
  [[ -n "${MEMLOCK:-}" ]] && U_MEMLOCK="$MEMLOCK"
  [[ "$(yml_get "$YML" bootstrap.memory_lock)" == "true" ]] && U_MEMLOCK="unlimited"
  return 0
}

if [[ -n "$SERVICE_NAME" && $UNIT_STALE == true ]]; then
  if confirm "Limits changed. Regenerate the '$SERVICE_NAME' unit so it picks them up?" "y"; then
    unit_limits
    write_systemd_unit "$SERVICE_NAME" "$ES_HOME" "$USER" "$U_NOFILE" "$U_NPROC" "$U_MEMLOCK"
    info "Regenerated /etc/systemd/system/$SERVICE_NAME.service"
  fi
fi

if has_systemd && confirm "Change the auto-start service?" "n"; then
  command -v sudo >/dev/null 2>&1 || die "sudo not available."
  info "Current service: ${SERVICE_NAME:-none}"
  info "enable  = create/refresh the unit and start at boot"
  info "disable = keep the unit but do not start at boot"
  info "remove  = disable and delete the unit"
  ask SVC_ACTION "Action (enable/disable/remove)" "enable"
  case "$SVC_ACTION" in
    enable)
      ask SVC_NAME "Service name" "${SERVICE_NAME:-elasticsearch}"
      unit_limits
      write_systemd_unit "$SVC_NAME" "$ES_HOME" "$USER" "$U_NOFILE" "$U_NPROC" "$U_MEMLOCK"
      sudo systemctl enable "$SVC_NAME"
      SERVICE_NAME="$SVC_NAME"
      env_set "$RECORD_FILE" SERVICE_NAME "$SERVICE_NAME"
      info "Enabled $SERVICE_NAME at boot."
      CHANGED=true ;;
    disable)
      [[ -n "$SERVICE_NAME" ]] || die "No service found for this install."
      sudo systemctl disable "$SERVICE_NAME"
      info "Disabled $SERVICE_NAME at boot (unit kept)." ;;
    remove)
      [[ -n "$SERVICE_NAME" ]] || die "No service found for this install."
      sudo systemctl disable "$SERVICE_NAME" 2>/dev/null || true
      sudo rm -f -- "/etc/systemd/system/$SERVICE_NAME.service"
      sudo systemctl daemon-reload
      info "Removed $SERVICE_NAME."
      kv_unset "$RECORD_FILE" SERVICE_NAME "="
      SERVICE_NAME="" ;;
    *) info "Unknown action '$SVC_ACTION'; skipped." ;;
  esac
fi

# ------------------------------------------------------------ 6. apply ----

section "Apply changes"
SVC_ACTIVE=false
if [[ -n "$SERVICE_NAME" ]] && systemctl is-active --quiet "$SERVICE_NAME" 2>/dev/null; then SVC_ACTIVE=true; fi
PIDS="$(find_es_pids "$ES_HOME" "$PID_FILE")"
RUNNING=false
[[ -n "${PIDS// /}" ]] && RUNNING=true

MOVE_DATA=false
if [[ "$OLD_DATA" != "$NEW_DATA" && -d "$OLD_DATA" ]]; then
  info "path.data changed: existing data is still in $OLD_DATA."
  confirm "Move it to $NEW_DATA? (Elasticsearch will be stopped first)" "y" && MOVE_DATA=true
fi

if ! $CHANGED && ! $MOVE_DATA; then
  info "No changes made."
  exit 0
fi

DO_STOP=false
if $RUNNING; then
  if confirm "Elasticsearch is running. Restart it now to apply the changes?" "y"; then
    DO_STOP=true
  else
    info "Changes take effect the next time Elasticsearch restarts."
    $SEC_NEW && info "After restarting, set passwords: $ES_HOME/bin/elasticsearch-reset-password -u elastic -a -b --url ${SEC_URL:-https://localhost:9200}"
    $MOVE_DATA && info "Data was NOT moved (node still running). Move $OLD_DATA to $NEW_DATA after stopping it."
    exit 0
  fi
fi

if $DO_STOP; then
  if $SVC_ACTIVE; then sudo systemctl stop "$SERVICE_NAME"; fi
  stop_pids "$(find_es_pids "$ES_HOME" "$PID_FILE")"
fi

if $MOVE_DATA; then
  if [[ -e "$NEW_DATA" && -n "$(ls -A "$NEW_DATA" 2>/dev/null || true)" ]]; then
    info "$NEW_DATA is not empty; data NOT moved."
  else
    mkdir -p "$(dirname "$NEW_DATA")"
    rmdir "$NEW_DATA" 2>/dev/null || true
    mv -- "$OLD_DATA" "$NEW_DATA" && info "Moved data to $NEW_DATA"
  fi
fi

if $DO_STOP; then
  if $SVC_ACTIVE; then
    sudo systemctl start "$SERVICE_NAME"
    info "Restarted service $SERVICE_NAME."
  else
    (cd "$ES_HOME" && ./bin/elasticsearch -d -p "$PID_FILE")
    info "Restarted in background (PID file: $PID_FILE)."
  fi
else
  START="cd $ES_HOME && ./bin/elasticsearch"
  [[ -n "$SERVICE_NAME" ]] && START="sudo systemctl start $SERVICE_NAME"
  info "Elasticsearch is not running. Start it with: $START"
fi

if $SEC_NEW; then
  section "Set passwords (security was enabled)"
  PORT="$(yml_get "$YML" http.port)"; PORT="${PORT:-9200}"
  SCHEME=http; [[ "${SEC_HTTPS:-n}" == "y" ]] && SCHEME=https
  SEC_URL="$SCHEME://localhost:$PORT"
  if [[ -z "$(find_es_pids "$ES_HOME" "$PID_FILE")" ]] && ! { [[ -n "$SERVICE_NAME" ]] && systemctl is-active --quiet "$SERVICE_NAME" 2>/dev/null; }; then
    info "Elasticsearch is not running. After starting it, run:"
    info "  $ES_HOME/bin/elasticsearch-reset-password -u elastic -a -b --url ${SEC_URL:-https://localhost:9200}"
  else
    info "Waiting for Elasticsearch on port $PORT ..."
    UP=false
    if [[ "$SCHEME" == https ]]; then
      wait_for_https "$PORT" 90 && UP=true
    else
      for _ in $(seq 30); do
        curl -s -o /dev/null --max-time 3 "http://localhost:$PORT" && { UP=true; break; }
        sleep 3
      done
    fi
    if $UP; then
      if confirm "Reset the 'elastic' (and 'kibana_system') passwords now and print them?" "y"; then
        for u in elastic kibana_system; do
          out="$("$ES_HOME/bin/elasticsearch-reset-password" -u "$u" -a -b -s --url "$SCHEME://localhost:$PORT" 2>&1)" \
            && info "$u password: $(printf '%s' "$out" | tail -n1)" \
            || info "Could not reset $u: $out"
        done
      fi
    else
      info "Node did not answer in time. Later run: $ES_HOME/bin/elasticsearch-reset-password -u elastic -a -b --url ${SEC_URL:-https://localhost:9200}"
    fi
  fi
  info "Clients (Kibana, Beats, Logstash) must now use credentials$( [[ "$SCHEME" == https ]] && echo ' and trust the CA' )."
  [[ "$SCHEME" == https ]] && info "CA to trust: extract with: openssl pkcs12 -in ${CERT_DIR}/elastic-stack-ca.p12 -nokeys -passin pass: -out ca.crt"
  info "Update Kibana with: kibana/reconfigure/linux.sh (https hosts, kibana_system user + keystore password, CA)."
  info "Other nodes: copy $CERT_DIR/elastic-stack-ca.p12 there and run this section on each (same CA)."
fi

section "Done"
