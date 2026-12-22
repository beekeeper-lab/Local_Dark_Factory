#!/usr/bin/env bash
# engine.sh — which inference engine a role runs on. Sourced, never run.
#
# One setting, FACTORY_ENGINE=ollama|magnitude, default ollama. Under magnitude a
# role moves only if roles.json gives it a `magnitude` block; the rest stay on
# Ollama, and every step prints which engine it used.

role_engine() { # role_engine <roles-file> <role>
  if [ "${FACTORY_ENGINE:-ollama}" = magnitude ] \
     && jq -e --arg r "$2" '.roles[$r].magnitude.model' "$1" >/dev/null 2>&1; then
    printf 'magnitude\n'
  else
    printf 'ollama\n'
  fi
}

magnitude_dir() { printf '%s\n' "${FACTORY_MAGNITUDE_DIR:-$HOME/workspace/LocalAI}"; }
magnitude_cli() { "$(magnitude_dir)/engines/magnitude/magnitude.sh" cli "$@"; }

# The API offers no content digest, so the weights file is hashed here. Cached on
# name, size and mtime: 29 GB is a minute of reading, once.
magnitude_digest() { # magnitude_digest <gguf-file-name>
  local f cache stamp
  f="$(magnitude_dir)/models/gguf/$1"
  [ -f "$f" ] || return 1
  cache="${XDG_CACHE_HOME:-$HOME/.cache}/factory-digests"
  mkdir -p "$cache" || return 1
  stamp="$cache/$1.$(stat -c '%s.%Y' "$f")"
  [ -s "$stamp" ] || sha256sum "$f" | cut -c1-12 > "$stamp"
  cat "$stamp"
}
