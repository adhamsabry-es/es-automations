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
