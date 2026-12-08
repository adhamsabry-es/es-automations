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

# find_es_pids ES_HOME [PID_FILE] -> space separated PIDs of running nodes
find_es_pids() {
  local pids="" pf="${2:-}"
  [[ -n "$pf" && -f "$pf" ]] && pids="$(cat "$pf" 2>/dev/null || true)"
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
# Reads optional ES_PATH_CONF, ES_JAVA_HOME, ES_TMPDIR from the environment.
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
    echo "ExecStart=$home/bin/elasticsearch"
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
