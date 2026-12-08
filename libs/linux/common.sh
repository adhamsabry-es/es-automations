#!/usr/bin/env bash
#
# Shared helpers for the Linux automation scripts in this repo.
# Meant to be sourced, not executed:
#
#   source libs/linux/common.sh
#
# Scripts run through `curl ... | bash` have no local checkout, so they fetch
# this file instead (see the loader at the top of elasticsearch/install/linux.sh).
#
# Globals:
#   ASSUME_YES   "true" makes ask/confirm return defaults without prompting.

ASSUME_YES="${ASSUME_YES:-false}"

# ------------------------------------------------------------------ output ----

section() { printf '\n==== %s ====\n' "$1"; }
info()    { printf '  %s\n' "$1"; }
die()     { printf 'ERROR: %s\n' "$1" >&2; exit 1; }

# ------------------------------------------------------------------ prompts ----
# Prompts read from /dev/tty because with `curl | bash` stdin is the script
# itself. Without a terminal (cron, CI) we fall back to defaults.

if ! $ASSUME_YES && ! { : </dev/tty; } 2>/dev/null; then
  ASSUME_YES=true
  printf 'No terminal available; using defaults for all prompts.\n' >&2
fi

# ask VAR "Prompt" [default]
# Stores the answer in VAR. Empty default + empty answer => VAR is empty.
ask() {
  local var="$1" prompt="$2" default="${3:-}" reply=""
  if $ASSUME_YES; then
    reply="$default"
  else
    if [[ -n "$default" ]]; then
      read -r -p "$prompt [$default]: " reply </dev/tty || true
    else
      read -r -p "$prompt (blank = skip): " reply </dev/tty || true
    fi
    reply="${reply:-$default}"
  fi
  printf -v "$var" '%s' "$reply"
}

# confirm "Question" [y|n]   -> exit status 0 for yes
confirm() {
  local q="$1" default="${2:-n}" reply=""
  if $ASSUME_YES; then
    reply="$default"
  else
    read -r -p "$q [$default]: " reply </dev/tty || true
    reply="${reply:-$default}"
  fi
  [[ "$reply" =~ ^[Yy] ]]
}

# ------------------------------------------------------------ list helpers ----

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

# ---------------------------------------------------------------- preflight ----

require_linux() {
  [[ "$(uname -s)" == "Linux" ]] || die "This script is for Linux only."
}

require_non_root() {
  [[ $EUID -ne 0 ]] || die "Do not run this script as root. Run as a regular user (sudo is requested only when needed)."
}

# require_tools wget tar ...
require_tools() {
  local tool
  for tool in "$@"; do
    command -v "$tool" >/dev/null 2>&1 || die "'$tool' is required but not installed."
  done
}

# Prints the architecture in Elastic's naming: x86_64 or aarch64.
detect_arch() {
  case "$(uname -m)" in
    x86_64)        echo "x86_64" ;;
    aarch64|arm64) echo "aarch64" ;;
    *) die "Unsupported architecture: $(uname -m)" ;;
  esac
}

# sha_check FILE.sha512 -> verifies a SHA-512 checksum file
sha_check() {
  if command -v shasum >/dev/null 2>&1; then shasum -a 512 -c "$1"
  elif command -v sha512sum >/dev/null 2>&1; then sha512sum -c "$1"
  else die "Neither shasum nor sha512sum found; cannot verify download."; fi
}

# ------------------------------------------------------- key/value files ----
# Helpers for "key: value" (elasticsearch.yml) and "KEY=value" (env) files.
# Only uncommented lines starting at column 0 are considered.

# kv_get FILE KEY SEP -> value of the last matching line (leading blanks trimmed)
kv_get() {
  [[ -f "$1" ]] || return 0
  awk -v k="$2$3" 'index($0, k) == 1 { v = substr($0, length(k) + 1); sub(/^[ \t]+/, "", v); r = v; f = 1 } END { if (f) print r }' "$1"
}

# kv_set FILE KEY VALUE SEP -> replace the first match (dropping duplicates) or append
kv_set() {
  local file="$1" key="$2" val="$3" sep="$4" line tmp
  line="$key$sep$val"
  [[ "$sep" == ":" ]] && line="$key: $val"
  mkdir -p "$(dirname "$file")"
  touch "$file"
  tmp="$(mktemp)"
  KV_LINE="$line" awk -v k="$key$sep" '
    index($0, k) == 1 { if (!d) { print ENVIRON["KV_LINE"]; d = 1 } ; next }
    { print }
    END { if (!d) print ENVIRON["KV_LINE"] }' "$file" > "$tmp"
  cat "$tmp" > "$file"; rm -f "$tmp"
}

# kv_unset FILE KEY SEP -> delete every matching line
kv_unset() {
  [[ -f "$1" ]] || return 0
  local tmp; tmp="$(mktemp)"
  awk -v k="$2$3" 'index($0, k) != 1' "$1" > "$tmp"
  cat "$tmp" > "$1"; rm -f "$tmp"
}

# yml_get strips one pair of surrounding quotes from scalar values.
yml_get() {
  local v; v="$(kv_get "$1" "$2" ":")"
  if [[ "$v" =~ ^\"(.*)\"$ || "$v" =~ ^\'(.*)\'$ ]]; then v="${BASH_REMATCH[1]}"; fi
  printf '%s' "$v"
}
yml_set()   { kv_set "$1" "$2" "$3" ":"; }
yml_unset() { kv_unset "$1" "$2" ":"; }
env_get()   { kv_get "$1" "$2" "="; }
env_set()   { kv_set "$1" "$2" "$3" "="; }

# '[ "a", "b" ]' or '[ a, b ]' -> a,b
list_to_csv() { printf '%s' "$1" | tr -d '[]"'"'"' '; }

# read_install_record FILE -> sets R_<KEY> for each KEY=value line
read_install_record() {
  [[ -f "$1" ]] || return 0
  local line key val
  while IFS= read -r line; do
    key="${line%%=*}"; val="${line#*=}"
    [[ "$key" =~ ^[A-Z_]+$ ]] && printf -v "R_$key" '%s' "$val"
  done < "$1"
  return 0
}

# ------------------------------------------------------------- processes ----

# pid_file_pid FILE HOME -> the PID in FILE, only if that process runs from HOME
# (guards against stale PID files whose PID was reused by another program).
pid_file_pid() {
  local pid; pid="$(cat "$1" 2>/dev/null || true)"
  [[ "$pid" =~ ^[0-9]+$ && -r "/proc/$pid/cmdline" ]] || return 0
  if tr '\0' ' ' < "/proc/$pid/cmdline" 2>/dev/null | grep -qF -- "$2"; then echo "$pid"; fi
}

# find_es_pids ES_HOME [PID_FILE] -> space separated PIDs of running nodes
find_es_pids() {
  local pids="" pf="${2:-}"
  [[ -n "$pf" && -f "$pf" ]] && pids="$(pid_file_pid "$pf" "$1")"
  pids="$pids"$'\n'"$(pgrep -u "$USER" -f -- "-Des.path.home=$1" 2>/dev/null || true)"
  printf '%s\n' "$pids" | grep -E '^[0-9]+$' | sort -u | tr '\n' ' ' || true
}

pids_alive() { local p; for p in $1; do kill -0 "$p" 2>/dev/null && return 0; done; return 1; }

# stop_pids "PIDS" -> SIGTERM, wait up to 30s, then offer SIGKILL
stop_pids() {
  local pids="$1" i
  [[ -n "${pids// /}" ]] || return 0
  # shellcheck disable=SC2086
  kill $pids 2>/dev/null || true
  for i in $(seq 1 30); do
    pids_alive "$pids" || return 0
    sleep 1
  done
  if confirm "Still running after 30s. Force kill (SIGKILL)?" "y"; then
    # shellcheck disable=SC2086
    kill -9 $pids 2>/dev/null || true
  fi
}

# ---------------------------------------------------------------- systemd ----

has_systemd() { command -v systemctl >/dev/null 2>&1 && [[ -d /run/systemd/system ]]; }

# find_service ES_HOME [NAME] -> prints the unit name belonging to ES_HOME, if any
find_service() {
  local home="$1" name="${2:-}" cand
  for cand in "$name" elasticsearch; do
    [[ -n "$cand" && -f "/etc/systemd/system/$cand.service" ]] || continue
    if grep -qF "ES_HOME=$home" "/etc/systemd/system/$cand.service" 2>/dev/null; then
      printf '%s' "$cand"; return 0
    fi
  done
  return 0
}

# write_systemd_unit NAME ES_HOME RUN_USER NOFILE NPROC MEMLOCK
# Reads optional ES_PATH_CONF, ES_JAVA_HOME, ES_TMPDIR and ES_EXEC_ARGS (extra
# arguments appended to ExecStart) from the environment.
# The unit sets its own limits (limits.d is ignored by systemd services).
write_systemd_unit() {
  local name="$1" home="$2" user="$3" nofile="${4:-65535}" nproc="${5:-4096}" memlock="${6:-}"
  local unit="/etc/systemd/system/$name.service" tmp group
  group="$(id -gn "$user")"
  tmp="$(mktemp)"
  {
    echo "[Unit]"
    echo "Description=Elasticsearch ($home)"
    echo "Documentation=https://www.elastic.co/docs"
    echo "Wants=network-online.target"
    echo "After=network-online.target"
    echo ""
    echo "[Service]"
    echo "Type=simple"
    echo "User=$user"
    echo "Group=$group"
    echo "WorkingDirectory=$home"
    echo "Environment=\"ES_HOME=$home\""
    [[ -n "${ES_PATH_CONF:-}" ]] && echo "Environment=\"ES_PATH_CONF=$ES_PATH_CONF\""
    [[ -n "${ES_JAVA_HOME:-}" ]] && echo "Environment=\"ES_JAVA_HOME=$ES_JAVA_HOME\""
    [[ -n "${ES_TMPDIR:-}" ]]    && echo "Environment=\"ES_TMPDIR=$ES_TMPDIR\""
    echo "ExecStart=$home/bin/elasticsearch${ES_EXEC_ARGS:+ $ES_EXEC_ARGS}"
    echo "StandardOutput=journal"
    echo "StandardError=inherit"
    echo "LimitNOFILE=$nofile"
    echo "LimitNPROC=$nproc"
    echo "LimitAS=infinity"
    echo "LimitFSIZE=infinity"
    [[ -n "$memlock" ]] && echo "LimitMEMLOCK=${memlock/unlimited/infinity}"
    echo "TimeoutStartSec=180"
    echo "TimeoutStopSec=120"
    echo "KillMode=process"
    echo "KillSignal=SIGTERM"
    echo "SendSIGKILL=no"
    echo "SuccessExitStatus=143"
    echo ""
    echo "[Install]"
    echo "WantedBy=multi-user.target"
  } > "$tmp"
  sudo install -m 0644 "$tmp" "$unit"
  rm -f "$tmp"
  sudo systemctl daemon-reload
}

# ------------------------------------------------------- system settings ----

# apply_sysctl VALUE FILE -> persist and apply vm.max_map_count
apply_sysctl() {
  echo "vm.max_map_count=$1" | sudo tee "$2" >/dev/null
  sudo sysctl -w vm.max_map_count="$1"
}

# apply_limits FILE USER NOFILE NPROC MEMLOCK -> write a limits.d file (blank = skip)
apply_limits() {
  {
    [[ -n "$3" ]] && printf '%s - nofile %s\n' "$2" "$3"
    [[ -n "$4" ]] && printf '%s - nproc %s\n' "$2" "$4"
    [[ -n "$5" ]] && printf '%s - memlock %s\n' "$2" "$5"
    true
  } | sudo tee "$1" >/dev/null
}


# ================================================================== products ==
# Generic building blocks shared by the Kibana, Logstash, Beats and Elastic
# Agent scripts. Each product keeps a small record file,
# ~/.local/state/es-automations/<product>.env, with these keys:
#   HOME INSTALL_DIR ARCHIVE PID_FILE LOG_FILE START_CMD ENV RUN_USER
#   NOFILE NPROC SERVICE_NAME
# START_CMD and ENV are space separated, so install paths must not contain spaces.

state_dir()      { echo "${XDG_STATE_HOME:-$HOME/.local/state}/es-automations"; }
product_record() { echo "$(state_dir)/$1.env"; }

require_no_spaces() { [[ "$1" != *" "* ]] || die "Paths with spaces are not supported: $1"; }

# safe_path_check PATH -> refuses system directories and $HOME
safe_path_check() {
  local p="$1"
  [[ -n "$p" && "$p" == /* ]] || return 1
  case "$p" in /|/home|/root|/etc|/usr|/var|/opt|/tmp|"$HOME"|"$HOME"/) return 1 ;; esac
  return 0
}

# Hidden prompt (secrets). Blank = skip. ask_secret VAR "Prompt"
ask_secret() {
  local var="$1" prompt="$2" reply=""
  if ! $ASSUME_YES; then
    read -r -s -p "$prompt (hidden, blank = skip): " reply </dev/tty || true
    echo >/dev/tty
  fi
  printf -v "$var" '%s' "$reply"
}

# ensure_archive URL INSTALL_DIR HOME_DIR -> download+verify+extract unless HOME_DIR exists
ensure_archive() {
  local url="$1" dir="$2" home="$3" file
  file="$(basename "$url")"
  if [[ -d "$home" ]]; then
    confirm "$home already exists. Reuse it and skip download?" "y" || die "Remove or rename $home and re-run."
    return 0
  fi
  mkdir -p "$dir"
  ( cd "$dir"
    wget -c "$url"
    wget -c "$url.sha512"
    sha_check "$file.sha512"
    tar -xzf "$file" )
  info "Extracted to $home"
}

# yml_drop_block FILE KEY -> remove an active "KEY:" block and its indented body
yml_drop_block() {
  [[ -f "$1" ]] || return 0
  local tmp; tmp="$(mktemp)"
  awk -v k="$2:" '
    skip && ($0 ~ /^[ \t]/ || $0 ~ /^[ \t]*$/) { next }
    { skip = 0 }
    index($0, k) == 1 { r = substr($0, length(k) + 1); if (r ~ /^[ \t]*(#.*)?$/) { skip = 1; next } }
    { print }' "$1" > "$tmp"
  cat "$tmp" > "$1"; rm -f "$tmp"
}

# ------------------------------------------------------- systemd (generic) ----

# find_unit_for HOME NAME... -> first unit file that was generated for HOME
find_unit_for() {
  local home="$1" cand; shift
  for cand in "$@"; do
    [[ -n "$cand" && -f "/etc/systemd/system/$cand.service" ]] || continue
    if grep -qF "es-automations-home=$home" "/etc/systemd/system/$cand.service" 2>/dev/null; then
      printf '%s' "$cand"; return 0
    fi
  done
  return 0
}

# write_simple_unit NAME DESCRIPTION WORKDIR USER EXECSTART [EXTRA_LINE...]
write_simple_unit() {
  local name="$1" desc="$2" wd="$3" user="$4" exec="$5" tmp group line
  shift 5
  group="$(id -gn "$user")"
  tmp="$(mktemp)"
  {
    echo "# es-automations-home=$wd"
    echo "[Unit]"
    echo "Description=$desc"
    echo "Wants=network-online.target"
    echo "After=network-online.target"
    echo ""
    echo "[Service]"
    echo "Type=simple"
    echo "User=$user"
    echo "Group=$group"
    echo "WorkingDirectory=$wd"
    echo "ExecStart=$exec"
    echo "Restart=on-failure"
    echo "RestartSec=5"
    for line in "$@"; do echo "$line"; done
    echo ""
    echo "[Install]"
    echo "WantedBy=multi-user.target"
  } > "$tmp"
  sudo install -m 0644 "$tmp" "/etc/systemd/system/$name.service"
  rm -f "$tmp"
  sudo systemctl daemon-reload
}

# product_write_unit RECORD NAME DESCRIPTION -> unit built from the record
product_write_unit() {
  local rec="$1" name="$2" desc="$3" home cmd envs user nofile nproc kv extra=()
  home="$(env_get "$rec" HOME)"; cmd="$(env_get "$rec" START_CMD)"; envs="$(env_get "$rec" ENV)"
  user="$(env_get "$rec" RUN_USER)"; user="${user:-$USER}"
  nofile="$(env_get "$rec" NOFILE)"; nproc="$(env_get "$rec" NPROC)"
  [[ -n "$cmd" ]] || die "No start command recorded in $rec; cannot create a service."
  for kv in $envs; do extra+=("Environment=\"$kv\""); done
  extra+=("LimitNOFILE=${nofile:-65535}" "LimitNPROC=${nproc:-4096}")
  write_simple_unit "$name" "$desc" "$home" "$user" "$cmd" "${extra[@]}"
}

# product_start_bg RECORD -> start detached from the record, logging to LOG_FILE
product_start_bg() {
  local rec="$1" home cmd envs pidf logf
  home="$(env_get "$rec" HOME)"; cmd="$(env_get "$rec" START_CMD)"; envs="$(env_get "$rec" ENV)"
  pidf="$(env_get "$rec" PID_FILE)"; logf="$(env_get "$rec" LOG_FILE)"
  [[ -n "$cmd" ]] || die "No start command recorded in $rec."
  mkdir -p "$(dirname "$logf")" "$(dirname "$pidf")"
  # shellcheck disable=SC2086
  ( cd "$home" && env $envs nohup $cmd >>"$logf" 2>&1 & echo $! > "$pidf" )
}

# find_pids_by_pattern HOME PID_FILE REGEX_WITH_@HOME@
find_pids_by_pattern() {
  local pat="${3//@HOME@/$1}" pids=""
  [[ -f "$2" ]] && pids="$(pid_file_pid "$2" "$1")"
  pids="$pids"$'\n'"$(pgrep -u "$USER" -f -- "$pat" 2>/dev/null || true)"
  printf '%s\n' "$pids" | grep -E '^[0-9]+$' | sort -u | tr '\n' ' ' || true
}

# finish_install RECORD LABEL DEFAULT_SERVICE_NAME [HINT]
# Offers the systemd service, then starts the product. Reads RUN_USER from the record.
finish_install() {
  local rec="$1" label="$2" default_svc="$3" hint="${4:-}" svc="" mode user home cmd envs want
  user="$(env_get "$rec" RUN_USER)"; user="${user:-$USER}"
  home="$(env_get "$rec" HOME)"; cmd="$(env_get "$rec" START_CMD)"; envs="$(env_get "$rec" ENV)"

  section "Auto-start service (systemd)"
  if has_systemd; then
    info "Creates a systemd unit so $label starts automatically at boot (needs sudo)."
    want=false
    if [[ "$user" == "root" ]]; then
      info "$label needs root privileges here, so it runs as a systemd service."
      want=true
    elif confirm "Start $label automatically at boot?" "n"; then
      want=true
    fi
    if $want; then
      command -v sudo >/dev/null 2>&1 || die "sudo not available; cannot create the service."
      ask svc "Service name" "$default_svc"
      product_write_unit "$rec" "$svc" "$label ($home)"
      sudo systemctl enable "$svc"
      env_set "$rec" SERVICE_NAME "$svc"
      info "Created /etc/systemd/system/$svc.service and enabled it at boot."
    fi
  else
    info "systemd not detected; skipping auto-start service."
  fi

  section "Start $label"
  if [[ -n "$svc" ]]; then
    if confirm "Start the '$svc' service now?" "y"; then
      sudo systemctl start "$svc"
      info "Started. It will also start automatically at boot."
    else
      info "Start later with: sudo systemctl start $svc"
    fi
    info "Status: systemctl status $svc      Logs: journalctl -u $svc -f"
  elif [[ "$user" == "root" ]]; then
    info "Start it manually with: cd $home && sudo env $envs $cmd"
  elif confirm "Start $label now?" "y"; then
    ask mode "Run mode (foreground/background)" "foreground"
    if [[ "$mode" == "background" ]]; then
      product_start_bg "$rec"
      info "Started in background. PID file: $(env_get "$rec" PID_FILE)  Log: $(env_get "$rec" LOG_FILE)"
      info "Stop with: kill \$(cat $(env_get "$rec" PID_FILE))"
    else
      info "Running in foreground (Ctrl+C stops it)."
      cd "$home"
      # shellcheck disable=SC2086
      exec env $envs $cmd
    fi
  else
    info "Start later with: cd $home && $cmd"
  fi
  [[ -n "$hint" ]] && info "$hint"
  return 0
}

# --------------------------------------------------------- locate / stop ----
# Engines read U_* variables:
#   U_PRODUCT  record name (e.g. kibana)      U_LABEL  display name
#   U_GLOB     install dir glob in $PWD       U_BIN    executable relative to home
#   U_PGREP    regex for the process, with @HOME@ for the home directory
#   U_CONF U_DATA U_LOGS  space separated top-level paths relative to home (uninstall)

# locate_product -> sets P_REC P_HOME P_PID_FILE P_SERVICE and R_* from the record
locate_product() {
  local default=""
  P_REC="$(product_record "$U_PRODUCT")"
  R_HOME="" R_INSTALL_DIR="" R_ARCHIVE="" R_PID_FILE="" R_SERVICE_NAME=""
  read_install_record "$P_REC"
  [[ -f "$P_REC" ]] && info "Found install record: $P_REC"
  default="$R_HOME"
  if [[ -z "$default" ]]; then
    # shellcheck disable=SC2086
    default="$(ls -d "$PWD"/$U_GLOB/ 2>/dev/null | sort -V | tail -n1 || true)"
    default="${default%/}"
  fi
  ask P_HOME "$U_LABEL home directory" "$default"
  [[ -n "$P_HOME" ]] || die "No installation directory given."
  P_HOME="$(cd "$P_HOME" 2>/dev/null && pwd)" || die "Directory not found."
  [[ -x "$P_HOME/$U_BIN" ]] || die "$P_HOME does not look like a $U_LABEL install (no $U_BIN)."
  P_PID_FILE="${R_PID_FILE:-$P_HOME/$U_PRODUCT.pid}"
  P_SERVICE=""
  if has_systemd; then P_SERVICE="$(find_unit_for "$P_HOME" "$R_SERVICE_NAME" "$U_PRODUCT")"; fi
  return 0
}

# stop_product -> stops the service (if active) and any process; asks first
stop_product() {
  local pids
  if [[ -n "$P_SERVICE" ]] && systemctl is-active --quiet "$P_SERVICE" 2>/dev/null; then
    confirm "Stop the '$P_SERVICE' service now?" "y" || die "$U_LABEL must be stopped first."
    sudo systemctl stop "$P_SERVICE"
  fi
  pids="$(find_pids_by_pattern "$P_HOME" "$P_PID_FILE" "$U_PGREP")"
  if [[ -n "${pids// /}" ]]; then
    info "Running process(es): $pids"
    confirm "Stop $U_LABEL now?" "y" || die "$U_LABEL must be stopped first."
    stop_pids "$pids"
  else
    info "No running $U_LABEL process found."
  fi
}

# uninstall_product -> full interactive uninstall driven by U_* variables
uninstall_product() {
  require_linux; require_non_root
  section "Locate installation"
  locate_product
  safe_path_check "$P_HOME" || die "Refusing to remove $P_HOME."
  info "Install: $P_HOME"

  section "Stop $U_LABEL"
  stop_product

  section "What to remove"
  info "Data, logs and config are kept unless you say yes."
  local del_data=false del_logs=false del_conf=false del_archive=false del_service=false
  confirm "Delete DATA ($U_DATA)?" "n" && del_data=true
  confirm "Delete LOGS ($U_LOGS)?" "n" && del_logs=true
  confirm "Delete CONFIG ($U_CONF)?" "n" && del_conf=true
  local adir="${R_INSTALL_DIR:-$(dirname "$P_HOME")}" aname="${R_ARCHIVE:-}"
  if [[ -n "$aname" && ( -f "$adir/$aname" || -f "$adir/$aname.sha512" ) ]]; then
    confirm "Delete downloaded archive ($adir/$aname and .sha512)?" "y" && del_archive=true
  fi
  if [[ -n "$P_SERVICE" ]]; then
    confirm "Remove the '$P_SERVICE' systemd service (disable at boot and delete the unit file)?" "y" && del_service=true
  fi

  section "Summary"
  info "Will remove program files in $P_HOME"
  $del_data && info "Will DELETE data:   $U_DATA"
  $del_logs && info "Will DELETE logs:   $U_LOGS"
  $del_conf && info "Will DELETE config: $U_CONF"
  $del_archive && info "Will delete archive: $adir/$aname"
  $del_service && info "Will remove systemd service: $P_SERVICE"
  confirm "Proceed?" "n" || { info "Aborted. Nothing was removed."; exit 0; }

  section "Removing"
  # Everything at the top level of the install dir goes, except what was kept.
  local keep=() rel entry k kept
  $del_data || for rel in $U_DATA; do keep+=("$P_HOME/$rel"); done
  $del_logs || for rel in $U_LOGS; do keep+=("$P_HOME/$rel"); done
  $del_conf || for rel in $U_CONF; do keep+=("$P_HOME/$rel"); done
  shopt -s dotglob nullglob
  for entry in "${P_HOME:?}"/*; do
    kept=false
    for k in ${keep[@]+"${keep[@]}"}; do
      [[ "$k" == "$entry" ]] && kept=true
    done
    if ! $kept; then rm -rf -- "${entry:?}"; info "Removed $entry"; fi
  done
  shopt -u dotglob nullglob
  if rmdir "$P_HOME" 2>/dev/null; then info "Removed $P_HOME"; else info "Kept $P_HOME (contains preserved data/logs/config)"; fi

  if $del_archive; then
    rm -f -- "${adir:?}/${aname:?}" "${adir:?}/${aname:?}.sha512"
    info "Removed archive"
  fi
  if $del_service; then
    sudo systemctl disable "$P_SERVICE" 2>/dev/null || true
    sudo rm -f -- "/etc/systemd/system/${P_SERVICE:?}.service"
    sudo systemctl daemon-reload
    info "Removed systemd service $P_SERVICE"
  fi
  if [[ ! -d "$P_HOME" && -f "$P_REC" ]]; then rm -f -- "$P_REC"; info "Removed install record $P_REC"; fi
  section "Done"
}

# reconfigure_product -> interactive reconfigure driven by U_* variables plus:
#   U_CONF_FILE  config file relative to home
#   U_KEYS       array of "key|scalar", "key|list" or "key|bare"
#   U_SECRETS    array of "label|keystore-name" (needs product_secret_add NAME VALUE)
#   optional functions: heap_get, heap_set VALUE (label in U_HEAP_LABEL), extra_reconfigure
reconfigure_product() {
  require_linux; require_non_root
  section "Locate installation"
  locate_product
  local yml="$P_HOME/$U_CONF_FILE"
  [[ -f "$yml" ]] || die "Config file not found: $yml"
  info "Install: $P_HOME"
  info "Config:  $yml"
  info "Service: ${P_SERVICE:-none}"
  mkdir -p "$(dirname "$P_REC")"
  env_set "$P_REC" HOME "$P_HOME"
  local changed=false item key kind cur shown answer val

  section "Settings ($U_CONF_FILE)"
  if confirm "Change $U_CONF_FILE settings?" "n"; then
    info "Enter keeps the current value, a new value replaces it, '-' removes the setting."
    info "List values (hosts, tags, ...) are comma separated."
    cp -p "$yml" "$yml.bak.$(date +%Y%m%d%H%M%S)"
    info "Backed up the current file next to it ($U_CONF_FILE.bak.*)."
    for item in "${U_KEYS[@]}"; do
      key="${item%%|*}"; kind="${item#*|}"
      cur="$(yml_get "$yml" "$key")"; shown="$cur"
      if [[ "$kind" != scalar && -n "$cur" ]]; then shown="$(list_to_csv "$cur")"; fi
      ask answer "$key" "$shown"
      [[ "$answer" == "$shown" ]] && continue
      if [[ "$answer" == "-" ]]; then
        yml_unset "$yml" "$key"; info "removed $key"
      else
        case "$kind" in
          list) val="$(quoted_list "$answer")" ;;
          bare) val="$(bare_list "$answer")" ;;
          *)    val="$answer" ;;
        esac
        yml_set "$yml" "$key" "$val"; info "$key: $val"
      fi
      changed=true
    done
  fi

  if [[ ${#U_SECRETS[@]} -gt 0 ]]; then
    section "Credentials"
    if confirm "Change stored credentials (secrets)?" "n"; then
      local label name
      for item in "${U_SECRETS[@]}"; do
        label="${item%%|*}"; name="${item#*|}"
        ask_secret answer "$label (Enter keeps current)"
        if [[ -n "$answer" ]]; then product_secret_add "$name" "$answer"; info "Updated $label"; changed=true; fi
      done
    fi
  fi

  if declare -F heap_get >/dev/null; then
    section "Memory"
    cur="$(heap_get)"
    if confirm "Change ${U_HEAP_LABEL:-memory} settings?" "n"; then
      ask answer "${U_HEAP_LABEL:-Memory}  ('-' removes the override)" "$cur"
      if [[ "$answer" != "$cur" ]]; then
        if [[ "$answer" == "-" ]]; then heap_set ""; else heap_set "$answer"; fi
        changed=true
      fi
    fi
  fi

  if declare -F extra_reconfigure >/dev/null; then
    if extra_reconfigure; then changed=true; fi
  fi

  section "Auto-start service (systemd)"
  if has_systemd && confirm "Change the auto-start service?" "n"; then
    command -v sudo >/dev/null 2>&1 || die "sudo not available."
    local action svc_name
    info "Current service: ${P_SERVICE:-none}"
    info "enable = create/refresh the unit and start at boot;  disable = keep the unit, no start at boot;  remove = delete the unit"
    ask action "Action (enable/disable/remove)" "enable"
    case "$action" in
      enable)
        ask svc_name "Service name" "${P_SERVICE:-$U_PRODUCT}"
        product_write_unit "$P_REC" "$svc_name" "$U_LABEL ($P_HOME)"
        sudo systemctl enable "$svc_name"
        P_SERVICE="$svc_name"; env_set "$P_REC" SERVICE_NAME "$svc_name"
        info "Enabled $svc_name at boot."; changed=true ;;
      disable)
        [[ -n "$P_SERVICE" ]] || die "No service found for this install."
        sudo systemctl disable "$P_SERVICE"; info "Disabled $P_SERVICE at boot (unit kept)." ;;
      remove)
        [[ -n "$P_SERVICE" ]] || die "No service found for this install."
        sudo systemctl disable "$P_SERVICE" 2>/dev/null || true
        sudo rm -f -- "/etc/systemd/system/${P_SERVICE:?}.service"; sudo systemctl daemon-reload
        kv_unset "$P_REC" SERVICE_NAME "="; info "Removed $P_SERVICE."; P_SERVICE="" ;;
      *) info "Unknown action '$action'; skipped." ;;
    esac
  fi

  section "Apply changes"
  if ! $changed; then info "No changes made."; return 0; fi
  local svc_active=false pids
  if [[ -n "$P_SERVICE" ]] && systemctl is-active --quiet "$P_SERVICE" 2>/dev/null; then svc_active=true; fi
  pids="$(find_pids_by_pattern "$P_HOME" "$P_PID_FILE" "$U_PGREP")"
  if [[ -z "${pids// /}" ]]; then
    if [[ -n "$P_SERVICE" ]]; then info "$U_LABEL is not running. Start it with: sudo systemctl start $P_SERVICE"
    else info "$U_LABEL is not running. Start it with: cd $P_HOME && $(env_get "$P_REC" START_CMD)"; fi
    return 0
  fi
  if confirm "$U_LABEL is running. Restart it now to apply the changes?" "y"; then
    if $svc_active; then sudo systemctl stop "$P_SERVICE"; fi
    stop_pids "$(find_pids_by_pattern "$P_HOME" "$P_PID_FILE" "$U_PGREP")"
    if $svc_active; then sudo systemctl start "$P_SERVICE"; info "Restarted service $P_SERVICE."
    elif [[ -n "$(env_get "$P_REC" START_CMD)" ]]; then product_start_bg "$P_REC"; info "Restarted in background (log: $(env_get "$P_REC" LOG_FILE))."
    else info "Start it again manually."; fi
  else
    info "Changes take effect the next time $U_LABEL restarts."
  fi
  section "Done"
}

# ----------------------------------------------------------- Kibana helpers ----

# kibana_keystore_add HOME NAME VALUE -> store a (string) secret in kibana.keystore
kibana_keystore_add() {
  local home="$1" name="$2" value="$3" json
  # The keystore JSON-parses input; quoting keeps numeric-looking passwords strings.
  json="\"$(printf '%s' "$value" | sed 's/\\/\\\\/g; s/"/\\"/g')\""
  (
    cd "$home"
    [[ -f config/kibana.keystore ]] || ./bin/kibana-keystore create
    ./bin/kibana-keystore remove "$name" >/dev/null 2>&1 || true
    printf '%s' "$json" | ./bin/kibana-keystore add "$name" --stdin
  )
}

# kibana_heap_get HOME / kibana_heap_set HOME MB  (config/node.options; "" removes)
kibana_heap_get() { sed -n 's/^--max-old-space-size=//p' "$1/config/node.options" 2>/dev/null | head -n1 || true; }
kibana_heap_set() {
  local f="$1/config/node.options" tmp; tmp="$(mktemp)"
  touch "$f"
  grep -v '^--max-old-space-size=' "$f" > "$tmp" || true
  [[ -n "$2" ]] && echo "--max-old-space-size=$2" >> "$tmp"
  cat "$tmp" > "$f"; rm -f "$tmp"
}

# --------------------------------------------------------- Logstash helpers ----

# logstash_heap_get HOME / logstash_heap_set HOME SIZE  (config/jvm.options; "" = 1g)
logstash_heap_get() { sed -n 's/^-Xmx//p' "$1/config/jvm.options" 2>/dev/null | head -n1 || true; }
logstash_heap_set() {
  local f="$1/config/jvm.options" tmp size="${2:-1g}"; tmp="$(mktemp)"
  awk -v v="$size" '/^-Xms/ { print "-Xms" v; next } /^-Xmx/ { print "-Xmx" v; next } { print }' "$f" > "$tmp"
  cat "$tmp" > "$f"; rm -f "$tmp"
}

# -------------------------------------------------------- Elastic Agent helpers ----

# set_sudo -> SUDO="" when root, "sudo" otherwise
set_sudo() {
  if [[ $EUID -eq 0 ]]; then SUDO=""; else
    command -v sudo >/dev/null 2>&1 || die "sudo is required (or run as root)."
    SUDO="sudo"
  fi
}

# agent_collect_flags MODE(fleet|fleet-server|standalone)
# Prompts for connection options; fills AGENT_FLAGS (array) and AGENT_SHOW (masked text).
AGENT_FLAGS=(); AGENT_SHOW=""
_aflag() { # NAME VALUE [secret]
  [[ -n "$2" ]] || return 0
  AGENT_FLAGS+=("$1=$2")
  if [[ "${3:-}" == secret ]]; then AGENT_SHOW+=" $1=********"; else AGENT_SHOW+=" $1=$2"; fi
}
_abool() { AGENT_FLAGS+=("$1"); AGENT_SHOW+=" $1"; }

agent_collect_flags() {
  local mode="$1" url token ca pin tags proxy es svc policy port esca esfp fhost cert key
  AGENT_FLAGS=(); AGENT_SHOW=""
  case "$mode" in
    fleet)
      ask url "Fleet Server URL (e.g. https://fleet.example.com:8220)" ""
      ask_secret token "Enrollment token (from Fleet > Agents > Add agent)"
      [[ -n "$url" && -n "$token" ]] || die "Fleet Server URL and enrollment token are required."
      ask ca "Certificate authorities file(s), comma separated" ""
      ask pin "CA sha256 hash pin(s), comma separated" ""
      ask tags "Tags, comma separated" ""
      ask proxy "Proxy URL" ""
      _aflag --url "$url"; _aflag --enrollment-token "$token" secret
      _aflag --certificate-authorities "$ca"; _aflag --ca-sha256 "$pin"
      _aflag --tag "$tags"; _aflag --proxy-url "$proxy"
      if confirm "Skip TLS certificate verification (--insecure, testing only)?" "n"; then _abool --insecure; fi
      ;;
    fleet-server)
      ask es "Elasticsearch URL (--fleet-server-es)" "https://localhost:9200"
      ask_secret svc "Fleet Server service token"
      [[ -n "$es" && -n "$svc" ]] || die "Elasticsearch URL and a Fleet Server service token are required."
      ask policy "Fleet Server policy ID" ""
      ask port "Fleet Server port" "8220"
      ask fhost "Fleet Server host to bind (--fleet-server-host)" ""
      ask esca "Elasticsearch CA file (--fleet-server-es-ca)" ""
      ask esfp "Elasticsearch CA trusted fingerprint" ""
      ask cert "Fleet Server TLS certificate file" ""
      ask key "Fleet Server TLS certificate key file" ""
      ask url "Fleet Server URL agents use (--url, needed with custom certificates)" ""
      _aflag --fleet-server-es "$es"; _aflag --fleet-server-service-token "$svc" secret
      _aflag --fleet-server-policy "$policy"; _aflag --fleet-server-port "$port"
      _aflag --fleet-server-host "$fhost"; _aflag --fleet-server-es-ca "$esca"
      _aflag --fleet-server-es-ca-trusted-fingerprint "$esfp"
      _aflag --fleet-server-cert "$cert"; _aflag --fleet-server-cert-key "$key"
      _aflag --url "$url"
      ;;
    standalone) : ;;
    *) die "Unknown mode: $mode" ;;
  esac
}

# ----------------------------------------------- Elasticsearch cluster helpers ----

# es_api METHOD PATH [JSON_BODY]
# Uses ES_API_URL, ES_API_USER, ES_API_PASS and ES_API_CACERT (blank = skip TLS
# verification). Credentials go through curl's stdin config, not the command line.
es_api() {
  local method="$1" path="$2" body="${3:-}" user pass
  local args=(-sS --max-time 30 -X "$method")
  if [[ -n "${ES_API_CACERT:-}" ]]; then args+=(--cacert "$ES_API_CACERT"); else args+=(-k); fi
  if [[ -n "$body" ]]; then args+=(-H 'Content-Type: application/json' -d "$body"); fi
  user="$(printf '%s' "${ES_API_USER:-}" | sed 's/\\/\\\\/g; s/"/\\"/g')"
  pass="$(printf '%s' "${ES_API_PASS:-}" | sed 's/\\/\\\\/g; s/"/\\"/g')"
  printf 'user = "%s:%s"\n' "$user" "$pass" | curl -K - "${args[@]}" "${ES_API_URL:?}$path"
}

# wait_for_https PORT SECONDS -> 0 once https://localhost:PORT answers (any HTTP status)
wait_for_https() {
  local i code
  for ((i = 0; i < $2; i += 3)); do
    code="$(curl -sk -o /dev/null -w '%{http_code}' --max-time 3 "https://localhost:$1" 2>/dev/null || true)"
    [[ "$code" =~ ^[1-5][0-9][0-9]$ ]] && return 0
    sleep 3
  done
  return 1
}

# check_enrollment_token TOKEN LOCAL_VERSION
# Decodes the token (base64 JSON), warns on a version mismatch and checks that the
# existing node(s) in it are reachable from this machine.
check_enrollment_token() {
  local json ver addrs a code reachable=false
  json="$(printf '%s' "$1" | base64 -d 2>/dev/null || true)"
  if [[ "$json" != *'"adr"'* ]]; then
    info "WARNING: could not decode the enrollment token; it may be invalid or truncated."
    return 0
  fi
  ver="$(printf '%s' "$json" | sed -n 's/.*"ver":"\([^"]*\)".*/\1/p')"
  if [[ -n "$ver" && "$ver" != "$2" ]]; then
    info "WARNING: the token comes from a $ver cluster but you are installing $2. Use matching versions."
  fi
  addrs="$(printf '%s' "$json" | grep -o '"adr":\[[^]]*\]' | grep -oE '[A-Za-z0-9._-]+:[0-9]+' || true)"
  for a in $addrs; do
    code="$(curl -sk -o /dev/null -w '%{http_code}' --max-time 5 "https://$a" 2>/dev/null || true)"
    if [[ "$code" =~ ^[1-5][0-9][0-9]$ ]]; then
      reachable=true; info "Reached existing node $a (HTTP $code)."
    else
      info "Cannot reach $a from this machine."
    fi
  done
  if ! $reachable; then
    info "WARNING: no node listed in the token is reachable. Check firewall rules / network routes (HTTP port 9200)."
    confirm "Continue anyway?" "n" || die "Aborted. Fix connectivity, create a fresh token and re-run."
  fi
  return 0
}

# es_drain_node NODE_NAME -> exclude the node from shard allocation and wait until
# no shard remains on it (ES_DRAIN_TIMEOUT seconds, default 1800). Needs es_api vars.
es_drain_node() {
  local name="$1" waited=0 out left
  local limit="${ES_DRAIN_TIMEOUT:-1800}"
  es_api POST /_flush >/dev/null 2>&1 || true
  out="$(es_api PUT /_cluster/settings "{\"persistent\":{\"cluster.routing.allocation.exclude._name\":\"$name\"}}" 2>&1 || true)"
  if [[ "$out" != *'"acknowledged":true'* ]]; then
    info "Could not set the allocation exclusion: $out"
    return 1
  fi
  info "Excluded '$name' from shard allocation; waiting for its shards to relocate..."
  while :; do
    out="$(es_api GET "/_cat/shards?h=node" 2>&1 || true)"
    if [[ "$out" == *'"error"'* ]]; then info "Cluster API error: $out"; return 1; fi
    left="$(printf '%s\n' "$out" | awk -v n="$name" '$1 == n' | wc -l | tr -d ' ')"
    info "Shards still on '$name': $left"
    [[ "$left" == "0" ]] && return 0
    if (( waited >= limit )); then info "Timed out after ${limit}s."; return 1; fi
    sleep 10; waited=$((waited + 10))
  done
}
