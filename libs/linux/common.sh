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
    tar -xzf "$file" 2> >(grep -v "Ignoring unknown extended header keyword" >&2 || true) )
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

# ------------------------------------------------- Kibana HTTPS (server.ssl) ----

# kibana_gen_selfsigned HOME CN SANS_CSV -> config/certs/kibana.{crt,key}; sets KB_CERT KB_KEY
kibana_gen_selfsigned() {
  local home="$1" cn="$2" sans="$3" san="" item cfg dir="$1/config/certs"
  local -a items
  command -v openssl >/dev/null 2>&1 || die "openssl is required to generate a certificate."
  IFS=',' read -ra items <<<"$sans"
  for item in "${items[@]}"; do
    item="$(echo "$item" | xargs)"
    [[ -n "$item" ]] || continue
    if [[ "$item" =~ ^[0-9.]+$ || "$item" == *:* ]]; then san+="${san:+,}IP:$item"; else san+="${san:+,}DNS:$item"; fi
  done
  [[ -n "$san" ]] || san="DNS:localhost"
  mkdir -p "$dir"
  cfg="$(mktemp)"
  printf '[req]\ndistinguished_name=dn\nx509_extensions=v3\nprompt=no\n[dn]\nCN=%s\n[v3]\nsubjectAltName=%s\n' "$cn" "$san" > "$cfg"
  ( umask 077
    openssl req -x509 -newkey rsa:2048 -nodes -days 365 -config "$cfg" \
      -keyout "$dir/kibana.key" -out "$dir/kibana.crt" >/dev/null 2>&1 ) \
    || { rm -f "$cfg"; die "openssl failed to generate the certificate."; }
  rm -f "$cfg"
  chmod 600 "$dir/kibana.key"
  KB_CERT="$dir/kibana.crt"; KB_KEY="$dir/kibana.key"
  info "Generated a self-signed certificate (valid 365 days, SAN: $san): $KB_CERT"
}

# kibana_enable_https HOME CERT KEY SECRET
# KEY empty => CERT is a PKCS#12 keystore (it cannot be combined with PEM settings).
# SECRET (optional) is the key passphrase / keystore password; stored in the Kibana keystore.
kibana_enable_https() {
  local home="$1" cert="$2" key="$3" secret="$4" conf="$1/config/kibana.yml"
  yml_unset "$conf" server.ssl.certificate
  yml_unset "$conf" server.ssl.key
  yml_unset "$conf" server.ssl.keystore.path
  if [[ -n "$key" ]]; then
    yml_set "$conf" server.ssl.certificate "\"$cert\""
    yml_set "$conf" server.ssl.key "\"$key\""
    [[ -n "$secret" ]] && kibana_keystore_add "$home" server.ssl.keyPassphrase "$secret"
  else
    yml_set "$conf" server.ssl.keystore.path "\"$cert\""
    [[ -n "$secret" ]] && kibana_keystore_add "$home" server.ssl.keystore.password "$secret"
  fi
  yml_set "$conf" server.ssl.enabled true
  return 0
}

# kibana_https_setup HOME MODE(existing|self-signed|disable) -> prompts and applies
kibana_https_setup() {
  local home="$1" mode="$2" conf="$1/config/kibana.yml" cert key="" secret sans
  case "$mode" in
    existing)
      ask cert "Certificate file (PEM, or a PKCS#12 .p12/.pfx keystore)" ""
      [[ -n "$cert" && -r "$cert" ]] || die "Certificate file not found or not readable: ${cert:-<empty>}"
      cert="$(cd "$(dirname "$cert")" && pwd)/$(basename "$cert")"
      case "$cert" in
        *.p12|*.pfx) ;;
        *) ask key "Private key file (PEM)" ""
           [[ -n "$key" && -r "$key" ]] || die "Key file not found or not readable: ${key:-<empty>}"
           key="$(cd "$(dirname "$key")" && pwd)/$(basename "$key")" ;;
      esac
      ask_secret secret "Key passphrase / keystore password (only if protected)"
      kibana_enable_https "$home" "$cert" "$key" "$secret"
      info "HTTPS enabled with $cert. The Kibana user must be able to read these files."
      ;;
    self-signed)
      ask sans "Hostnames / IPs for the certificate (comma separated)" "$(hostname -f 2>/dev/null || hostname -s),localhost,127.0.0.1"
      kibana_gen_selfsigned "$home" "${sans%%,*}" "$sans"
      kibana_enable_https "$home" "$KB_CERT" "$KB_KEY" ""
      info "HTTPS enabled (testing only: browsers will warn about the self-signed certificate)."
      ;;
    disable)
      yml_set "$conf" server.ssl.enabled false
      info "HTTPS disabled (certificate settings are kept in kibana.yml)."
      ;;
    *) die "Unknown HTTPS mode '$mode' (use existing, self-signed or disable)." ;;
  esac
}

# ------------------------------------- Kibana: several instances / load balancer ----
# Settings that must be identical on every Kibana of one cluster (flat "key: value" lines):
#   the three encryption keys, xpack.security.authc.*, xpack.security.session.*,
#   xpack.encryptedSavedObjects.keyRotation.*, and xpack.security.cookieName.
KB_KEYS="xpack.security.encryptionKey xpack.encryptedSavedObjects.encryptionKey xpack.reporting.encryptionKey"
KB_SYNC_RE='^xpack\.(security\.(encryptionKey|cookieName|session\.|authc\.)|encryptedSavedObjects\.(encryptionKey|keyRotation\.)|reporting\.encryptionKey)[A-Za-z0-9_.]*:'

# kibana_sync_lines HOME -> the shared-setting lines currently in kibana.yml
kibana_sync_lines() { grep -E "$KB_SYNC_RE" "$1/config/kibana.yml" 2>/dev/null || true; }

# kibana_apply_sync_lines HOME [strict] -- reads "key: value" lines on stdin and writes them
# to kibana.yml. With "strict", warns about any of the three keys missing from the input.
kibana_apply_sync_lines() {
  local conf="$1/config/kibana.yml" strict="${2:-}" line key val seen=" "
  while IFS= read -r line; do
    [[ "$line" =~ ^(xpack\.[A-Za-z0-9_.]+):[[:space:]]*(.*)$ ]] || continue
    key="${BASH_REMATCH[1]}"; val="${BASH_REMATCH[2]}"
    case " $KB_KEYS " in
      *" $key "*)
        [[ "${#val}" -ge 32 ]] || die "$key is shorter than 32 characters; Kibana requires at least 32."
        seen+="$key " ;;
    esac
    yml_set "$conf" "$key" "$val"
  done
  if [[ -n "$strict" ]]; then
    for key in $KB_KEYS; do
      [[ "$seen" == *" $key "* ]] || info "WARNING: $key was not provided; this host keeps its own value."
    done
  fi
  return 0
}

# kibana_keys_present HOME -> 0 if any encryption key is already in kibana.yml
kibana_keys_present() {
  local k
  for k in $KB_KEYS; do [[ -n "$(yml_get "$1/config/kibana.yml" "$k")" ]] && return 0; done
  return 1
}

# kibana_keys_setup HOME MODE(generate|paste|ssh|show)
kibana_keys_setup() {
  local home="$1" mode="$2" k v target remote out rc=0 body nested
  KB_KEYS_CHANGED=true
  case "$mode" in
    generate)
      # Only generates keys that are not configured yet.
      kibana_apply_sync_lines "$home" < <( cd "$home" && { ./bin/kibana-encryption-keys generate -q 2>/dev/null || true; } | { grep -E '^xpack\.' || true; } )
      info "Keys written to kibana.yml. Back them up and copy the SAME keys to every other Kibana instance."
      ;;
    paste)
      info "Paste the keys from an existing instance (input hidden, at least 32 characters). Blank keeps this host's value."
      if kibana_keys_present "$home"; then
        confirm "This host already has keys; replacing them makes objects encrypted with the old keys unreadable. Continue?" "y" || { KB_KEYS_CHANGED=false; return 0; }
      fi
      for k in $KB_KEYS; do
        ask_secret v "$k"
        if [[ -n "$v" ]]; then
          [[ "${#v}" -ge 32 ]] || die "$k must be at least 32 characters."
          yml_set "$home/config/kibana.yml" "$k" "$v"
        fi
      done
      ;;
    ssh)
      command -v ssh >/dev/null 2>&1 || die "ssh is not installed."
      ask target "Existing Kibana host (user@host)" ""
      [[ -n "$target" ]] || die "No host given."
      ask remote "Path of kibana.yml on that host" "$home/config/kibana.yml"
      info "Reading the shared settings from $target (you may be asked for an ssh password)..."
      out="$(ssh "$target" "grep -E '$KB_SYNC_RE' '$remote'; echo '@@NESTED@@'; grep -E '^xpack(\\.security|\\.encryptedSavedObjects|\\.reporting)?:[[:space:]]*\$' '$remote'" 2>&1)" || rc=$?
      [[ "$rc" -ne 255 ]] || die "ssh to $target failed: $out"
      body="${out%%@@NESTED@@*}"; nested="${out#*@@NESTED@@}"
      [[ "$body" == *"xpack."* ]] || die "No encryption keys found in $remote on $target."
      if [[ -n "${nested//[[:space:]]/}" ]]; then
        info "WARNING: the source uses nested YAML (xpack: / xpack.security:) for some settings. Only flat 'key: value'"
        info "lines are copied; copy nested xpack.security.authc / session blocks by hand."
      fi
      if kibana_keys_present "$home"; then
        confirm "This host already has keys; replacing them makes objects encrypted with the old keys unreadable. Continue?" "y" || { KB_KEYS_CHANGED=false; return 0; }
      fi
      kibana_apply_sync_lines "$home" strict <<<"$body"
      info "Copied the shared settings from $target."
      ;;
    show)
      info "These are secrets. Add them to every other Kibana instance of this cluster:"
      KB_KEYS_CHANGED=false
      confirm "Print them to the terminal?" "n" || return 0
      kibana_sync_lines "$home"
      ;;
    *) die "Unknown mode '$mode' (use generate, paste, ssh or show)." ;;
  esac
}

# kibana_lb_setup HOME -> publicBaseUrl (required), server.host, cookieName, hints
kibana_lb_setup() {
  local home="$1" conf="$1/config/kibana.yml" pub="" cur host cookie nhosts scheme port
  cur="$(yml_get "$conf" server.publicBaseUrl)"
  info "server.publicBaseUrl: the URL users type (the load balancer). It must be identical on every instance."
  while [[ ! "$pub" =~ ^https?://[^/]+ ]]; do
    ask pub "server.publicBaseUrl (e.g. https://kibana.example.com)" "$cur"
    [[ "$pub" =~ ^https?://[^/]+ ]] || info "It must start with http:// or https:// and include the host."
    $ASSUME_YES && break
  done
  pub="${pub%/}"
  [[ -n "$pub" ]] && yml_set "$conf" server.publicBaseUrl "\"$pub\""

  cur="$(yml_get "$conf" server.host)"
  case "$cur" in ""|localhost|127.*|::1) cur="0.0.0.0" ;; esac
  info "server.host: must be reachable by the load balancer (0.0.0.0 or this host's IP)."
  ask host "server.host" "$cur"
  [[ -n "$host" ]] && yml_set "$conf" server.host "\"$host\""

  cur="$(yml_get "$conf" xpack.security.cookieName)"
  info "xpack.security.cookieName: the same value on every instance of this cluster; use a different value per cluster"
  info "if you open several load-balanced Kibana clusters in one browser. Blank = Kibana's default."
  ask cookie "xpack.security.cookieName" "$cur"
  [[ -n "$cookie" ]] && yml_set "$conf" xpack.security.cookieName "$cookie"

  nhosts="$(list_to_csv "$(yml_get "$conf" elasticsearch.hosts)" | tr ',' '\n' | grep -c . || true)"
  if [[ "$nhosts" -eq 0 ]]; then
    info "NOTE: elasticsearch.hosts is not set (Kibana defaults to http://localhost:9200). Set it to all your nodes."
  elif [[ "$nhosts" -eq 1 ]]; then
    info "NOTE: only one Elasticsearch host is configured. List all nodes in elasticsearch.hosts so Kibana can fail over."
  fi
  scheme="http"; [[ "$(yml_get "$conf" server.ssl.enabled)" == "true" ]] && scheme="https"
  port="$(yml_get "$conf" server.port)"; port="${port:-5601}"
  info "Load balancer health check: $scheme://<this-host>:$port/api/status"
  info "Reminder: every instance must run the same Kibana version and share the same encryption keys / auth settings."
  return 0
}

# es_discovery_check ELASTICSEARCH_YML
# A non-loopback network.host turns on the bootstrap checks, which refuse to start a node
# without discovery settings. Offers to add them. Sets ES_DISCOVERY_FIXED=true when it did.
ES_DISCOVERY_FIXED=false
es_discovery_check() {
  local yml="$1" host name roles choice
  host="$(yml_get "$yml" network.host)"
  [[ -n "$host" ]] || host="$(yml_get "$yml" http.host)"
  case "$host" in ""|_local_|localhost|127.*|::1|"[::1]"|_loopback_) return 0 ;; esac
  [[ -n "$(yml_get "$yml" discovery.seed_hosts)" || -n "$(yml_get "$yml" discovery.seed_providers)" \
     || -n "$(yml_get "$yml" cluster.initial_master_nodes)" || -n "$(yml_get "$yml" discovery.type)" ]] && return 0
  info "WARNING: network.host is $host but no discovery settings are configured."
  info "Elasticsearch will REFUSE to start (bootstrap check: discovery configuration)."
  name="$(yml_get "$yml" node.name)"
  roles="$(yml_get "$yml" node.roles)"
  [[ -n "$roles" && "$roles" != *data* ]] && info "Note: node.roles is $roles (no data role); a single-node setup needs master+data."
  info "  single-node : standalone node (discovery.type: single-node)"
  info "  bootstrap   : first node of a new multi-node cluster (cluster.initial_master_nodes = this node)"
  info "  skip        : leave as is"
  ask choice "Fix now (single-node/bootstrap/skip)" "single-node"
  case "$choice" in
    single-node) yml_set "$yml" discovery.type single-node ;;
    bootstrap)
      [[ -n "$name" ]] || { ask name "node.name (needed for cluster.initial_master_nodes)" "$(hostname -s)"; yml_set "$yml" node.name "$name"; }
      yml_set "$yml" cluster.initial_master_nodes "[\"$name\"]"
      info "Other nodes should set discovery.seed_hosts to this node's address." ;;
    *) return 0 ;;
  esac
  ES_DISCOVERY_FIXED=true
  info "Added discovery settings to $yml"
}
