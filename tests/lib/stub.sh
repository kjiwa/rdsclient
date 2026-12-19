#!/bin/sh

# stub_log_call <name> [argv...]
# Appends a "=== name ===" section with one argument per line to $STUB_LOG.
stub_log_call() {
  [ -n "${STUB_LOG:-}" ] || return 0
  _stub_log_call_name="$1"
  shift
  {
    printf '=== %s ===\n' "$_stub_log_call_name"
    for _stub_log_call_arg in "$@"; do
      printf '%s\n' "$_stub_log_call_arg"
    done
  } >>"$STUB_LOG"
}
