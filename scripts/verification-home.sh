#!/usr/bin/env bash
# Source after compilation, before a command-line check starts Foundation.
# The caller owns a private mktemp directory and its EXIT trap.
prepare_verification_home() {
  local root
  root="$(cd -P -- "$1" && pwd -P)" || return 1
  mkdir -p "$root/home/.config" "$root/home/.local/share" "$root/home/.cache" || return 1
  export HOME="$root/home" CFFIXED_USER_HOME="$root/home"
  export XDG_CONFIG_HOME="$root/home/.config" XDG_DATA_HOME="$root/home/.local/share" XDG_CACHE_HOME="$root/home/.cache"
}
