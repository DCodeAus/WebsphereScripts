#!/bin/bash
#
# =============================================================================
# washealthcheck-all.sh
# =============================================================================
#
# WHAT THIS SCRIPT DOES (in plain terms)
# -----------------------------------------------------------------------------
# washealthcheck.sh checks ONE JVM, using ONE config file. Some boxes only
# ever run one JVM - on those, just use washealthcheck.sh directly. Other
# boxes run several JVMs side by side (several WebSphere servers sharing
# the same machine), and after a restart you want to check all of them
# with one command, not run washealthcheck.sh by hand once per JVM.
#
# That's what this script is: a thin wrapper. For every config file it
# finds, it runs washealthcheck.sh against that config, one at a time (or
# all at once with --parallel), then prints a short rollup table at the
# end - one line per JVM - plus a single overall OK / NOT OK banner for
# the whole box.
#
# It works exactly the same whether there's 1 config file or 20 - there's
# nothing special to configure for "just one JVM" vs "many". If a box
# only ever has one JVM, running this script and washealthcheck.sh
# directly give the same result; this one just also works when there's
# more than one.
#
# AT A GLANCE
# -----------------------------------------------------------------------------
#   What you need first: one .conf file per JVM, plus washealthcheck.sh and
#                        check_apps.py in the same folder as this script.
#   What it asks:        nothing; it never prompts.
#   What it produces:    each JVM's own checklist, then a rollup table and one
#                        overall banner. Exit code 0 only if every JVM passed.
#   What to do next:     for any FAILED row, scroll up to that JVM's section
#                        to see why.
#
# HOW TO RUN IT
# -----------------------------------------------------------------------------
#   1. Have one config file per JVM on this box (see washealthcheck.conf.example
#      and README.md/HOWTO.md for how to set those up - this script doesn't
#      change any of that, it just runs washealthcheck.sh once per config).
#   2. Put them all in the same folder (next to this script, by default -
#      see --conf-dir below to use somewhere else), each ending in ".conf".
#   3. Run:
#        ./washealthcheck-all.sh
#   4. Read the rollup table and banner at the bottom. Full detail for
#      each JVM is printed above it, in case something needs digging into.
#
# Command-line flags:
#   --conf-dir DIR         look for *.conf files in DIR instead of the
#                          folder this script is in
#   [conf1 conf2 ...]      instead of auto-discovering, check exactly
#                          these config files (any non-flag argument is
#                          treated as a config file path)
#   --parallel              check every JVM at the same time instead of
#                          one after another - much faster on a box with
#                          many JVMs, at the cost of interleaved-by-JVM
#                          (not interleaved-by-line) output ordering
#   -v, --verbose           passed through to washealthcheck.sh for every
#                          JVM - full detailed trace instead of just the
#                          checklist
#   --color                 force ANSI colors on, even without a real
#                          terminal (e.g. an Azure Pipelines / CI log
#                          viewer - see README.md)
#   --no-color              force colors off
#   --status                don't run any checks - just show the last
#                          saved result for every JVM (see
#                          "Checking results from another session" in
#                          README.md - this is the multi-JVM version of
#                          washealthcheck.sh's own --status flag)
#   -h, --help, -?          show this help text
#
# This script does not touch washealthcheck.sh's own per-JVM notification
# settings (ENABLE_SYSLOG / ENABLE_ALERT_WEBHOOK / ENABLE_ALERT_EMAIL) -
# those still work exactly as configured in each JVM's own config file,
# independently, whether you run that JVM through this wrapper or
# directly through washealthcheck.sh.
# =============================================================================

set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WASHEALTHCHECK="${SCRIPT_DIR}/washealthcheck.sh"

CONF_DIR="$SCRIPT_DIR"
CONF_FILES=()
PASSTHROUGH_ARGS=()
PARALLEL="false"

# See washealthcheck.sh for the full explanation - same tri-state
# auto/on/off, same NO_COLOR/FORCE_COLOR env var convention, so a CI
# pipeline can force color on for both scripts consistently.
COLOR_MODE="auto"
if [ -n "${NO_COLOR:-}" ]; then
  COLOR_MODE="off"
fi
if [ -n "${FORCE_COLOR:-}" ] && [ "${FORCE_COLOR:-}" != "0" ]; then
  COLOR_MODE="on"
fi

usage() {
  cat >&2 <<'USAGE'
Usage: washealthcheck-all.sh [options] [conf_file ...]

  --conf-dir DIR         look for *.conf files here (default: this
                         script's own folder)
  conf_file ...           check exactly these config files instead of
                         auto-discovering
  --parallel              check every JVM at the same time instead of
                         one after another
  -v, --verbose           full detailed trace for every JVM checked
  --color                 force ANSI colors on, even without a real
                         terminal
  --no-color              force colors off
  --status                show the last saved result for every JVM,
                         without running any checks
  -h, --help, -?          show this help text
USAGE
  exit 2
}

while [ $# -gt 0 ]; do
  case "$1" in
    --conf-dir)
      CONF_DIR="$2"
      shift 2
      ;;
    --parallel)
      PARALLEL="true"
      shift
      ;;
    -v|--verbose)
      PASSTHROUGH_ARGS+=(--verbose)
      shift
      ;;
    --color)
      COLOR_MODE="on"
      PASSTHROUGH_ARGS+=(--color)
      shift
      ;;
    --no-color)
      COLOR_MODE="off"
      PASSTHROUGH_ARGS+=(--no-color)
      shift
      ;;
    --status)
      PASSTHROUGH_ARGS+=(--status)
      shift
      ;;
    -h|--help|-\?)
      usage
      ;;
    -*)
      echo "Unknown argument: $1" >&2
      usage
      ;;
    *)
      # Anything that isn't a recognized flag is treated as a config file
      # path, so you can list exactly which JVMs to check instead of
      # auto-discovering every *.conf in a folder.
      CONF_FILES+=("$1")
      shift
      ;;
  esac
done

if [ ! -x "$WASHEALTHCHECK" ]; then
  echo "washealthcheck.sh not found/executable next to this script: $WASHEALTHCHECK" >&2
  exit 2
fi

# If no specific config files were named on the command line, look for
# every "*.conf" file in CONF_DIR. (Note: the tracked template is named
# "washealthcheck.conf.example", which does NOT end in ".conf" - so it's
# never picked up here by accident.)
if [ "${#CONF_FILES[@]}" -eq 0 ]; then
  for f in "$CONF_DIR"/*.conf; do
    [ -f "$f" ] && CONF_FILES+=("$f")
  done
fi

if [ "${#CONF_FILES[@]}" -eq 0 ]; then
  echo "No config files found in $CONF_DIR (looking for *.conf)." >&2
  echo "Either put one *.conf file per JVM there, pass --conf-dir, or" >&2
  echo "list config files directly: ./washealthcheck-all.sh server1.conf server2.conf" >&2
  exit 2
fi

# Same color-decision approach as washealthcheck.sh - see the comments
# there for why. Only used for the rollup table and banner this script
# prints itself; washealthcheck.sh decides its own coloring separately
# for the per-JVM output it produces (COLOR_MODE is passed through via
# --color/--no-color above, and FORCE_COLOR/NO_COLOR env vars are
# inherited by the child process automatically either way).
case "$COLOR_MODE" in
  on)  use_color="true" ;;
  off) use_color="false" ;;
  *)   if [ -t 1 ]; then use_color="true"; else use_color="false"; fi ;;
esac

if [ "$use_color" = "true" ]; then
  C_RESET=$'\033[0m'
  C_BOLD=$'\033[1m'
  C_GREEN=$'\033[1;32m'
  C_RED=$'\033[1;31m'
  C_YELLOW=$'\033[1;33m'
else
  C_RESET=""
  C_BOLD=""
  C_GREEN=""
  C_RED=""
  C_YELLOW=""
fi

# Pulls SERVER_NAME out of a config file for display purposes, without
# fully "source"-ing it (sourcing several config files one after another
# in the same shell could leak leftover variables between them - a
# plain text search avoids that entirely). Falls back to the file name
# if SERVER_NAME can't be found, so the rollup table is never blank.
server_name_of() {
  conf_path="$1"
  name="$(sed -n 's/^SERVER_NAME="\([^"]*\)".*/\1/p' "$conf_path" | head -n 1)"
  if [ -z "$name" ]; then
    name="(unknown - $(basename "$conf_path"))"
  fi
  echo "$name"
}

echo "${C_BOLD}WebSphere restart health check - ${#CONF_FILES[@]} JVM(s) on this box${C_RESET}"
echo ""

# These three arrays track one entry per JVM checked, in the same order
# as CONF_FILES, so the rollup table at the end can line them up.
RESULT_CODES=()
SERVER_NAMES=()

if [ "$PARALLEL" = "true" ]; then
  # Launch every JVM's check at the same time in the background, each
  # writing its output to its own temporary file so they don't get
  # jumbled together on screen. Much faster when there are many JVMs,
  # since you're not waiting for each one's full timeout in sequence.
  PIDS=()
  OUT_FILES=()

  for conf in "${CONF_FILES[@]}"; do
    out_file="$(mktemp)"
    OUT_FILES+=("$out_file")
    # Build the call's argument list fresh each time, only appending
    # PASSTHROUGH_ARGS if it actually has something in it. On some bash
    # versions (including RHEL6's), expanding "${ARR[@]}" for a
    # completely empty array trips "set -u"'s unbound-variable check
    # even though the array itself is defined - same issue fixed
    # earlier for APP_LIST_ARR in washealthcheck.sh.
    call_args=(-c "$conf")
    if [ "${#PASSTHROUGH_ARGS[@]}" -gt 0 ]; then
      call_args+=("${PASSTHROUGH_ARGS[@]}")
    fi
    "$WASHEALTHCHECK" "${call_args[@]}" > "$out_file" 2>&1 &
    PIDS+=("$!")
  done

  # Wait for each one in turn and print its saved output once it's done.
  # "wait PID" gives back that specific process's exit code, even though
  # they were all started in parallel above.
  for i in "${!PIDS[@]}"; do
    wait "${PIDS[$i]}"
    RESULT_CODES+=("$?")
    cat "${OUT_FILES[$i]}"
    rm -f "${OUT_FILES[$i]}"
    echo ""
    SERVER_NAMES+=("$(server_name_of "${CONF_FILES[$i]}")")
  done
else
  # Default: one JVM at a time, in order. Slower on a box with many
  # JVMs, but output stays in a simple top-to-bottom order and nothing
  # runs concurrently, which is easier to reason about if something goes
  # wrong.
  for conf in "${CONF_FILES[@]}"; do
    call_args=(-c "$conf")
    if [ "${#PASSTHROUGH_ARGS[@]}" -gt 0 ]; then
      call_args+=("${PASSTHROUGH_ARGS[@]}")
    fi
    "$WASHEALTHCHECK" "${call_args[@]}"
    RESULT_CODES+=("$?")
    SERVER_NAMES+=("$(server_name_of "$conf")")
    echo ""
  done
fi

# -----------------------------------------------------------------------------
# Rollup: one line per JVM, then a single banner for the whole box
# -----------------------------------------------------------------------------

echo "${C_BOLD}============================================================${C_RESET}"
echo "${C_BOLD}  Rollup: ${#CONF_FILES[@]} JVM(s) checked${C_RESET}"
echo "${C_BOLD}============================================================${C_RESET}"

overall_result=0
for i in "${!CONF_FILES[@]}"; do
  rc="${RESULT_CODES[$i]}"
  name="${SERVER_NAMES[$i]}"

  if [ "$rc" -eq 0 ]; then
    printf "  %-34s %sOK%s\n" "$name" "$C_GREEN" "$C_RESET"
  else
    printf "  %-34s %sFAILED%s\n" "$name" "$C_RED" "$C_RESET"
    overall_result=1
  fi
done

echo ""
if [ "$overall_result" -eq 0 ]; then
  echo "${C_GREEN}${C_BOLD}============================================================${C_RESET}"
  echo "${C_GREEN}${C_BOLD}  OK - all ${#CONF_FILES[@]} JVM(s) on this box are healthy${C_RESET}"
  echo "${C_GREEN}${C_BOLD}============================================================${C_RESET}"
else
  echo "${C_RED}${C_BOLD}============================================================${C_RESET}"
  echo "${C_RED}${C_BOLD}  NOT OK - one or more JVMs on this box have issues${C_RESET}"
  echo "${C_RED}${C_BOLD}  (see the FAILED row(s) above, and the detail higher up)${C_RESET}"
  echo "${C_RED}${C_BOLD}============================================================${C_RESET}"
  echo "${C_YELLOW}${C_BOLD}  ACTION: Investigate the failed JVM(s) before treating this${C_RESET}"
  echo "${C_YELLOW}${C_BOLD}  restart as healthy.${C_RESET}"
  echo "${C_RED}${C_BOLD}============================================================${C_RESET}"
fi

# Exit 0 only if every single JVM passed. Any failure (or config/script
# error, which washealthcheck.sh reports as exit code 2) counts as an
# overall failure here.
exit "$overall_result"
