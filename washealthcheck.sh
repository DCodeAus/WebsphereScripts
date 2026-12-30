#!/bin/bash
#
# =============================================================================
# washealthcheck.sh
# =============================================================================
#
# WHAT THIS SCRIPT DOES (in plain terms)
# ---------------------------------------------------------------------------
# When systemd restarts a WebSphere JVM, it only knows that the startup
# command ran and the process is alive. It does NOT know whether WebSphere
# actually finished starting every application without errors. So you can
# have a "successful" systemd restart while the real application is broken.
#
# This script checks the things systemd can't see, in four steps, and by
# default prints a short checklist plus one big OK / NOT OK result -
# designed to be read at a glance during a busy deploy window, without
# having to scroll through a log:
#   1. Ask WebSphere itself (serverStatus.sh) whether the server process
#      state is STARTED.
#   2. Watch the SystemOut.log file for the line WebSphere prints when it's
#      truly ready ("open for e-business"), check it isn't a DEGRADED
#      version of that line (e.g. "...with issues"), and check for error
#      messages that showed up while we were waiting.
#   3. Ask WebSphere (via a small wsadmin script) whether each application
#      is individually STARTED - a server can be "up" while one app inside
#      it failed.
#   4. (Optional) Actually call a real web address (URL) for any app that
#      has one, to catch problems that only show up when code actually
#      runs, not just when it starts up.
#
# If all of that is good, the script prints a green "OK" banner and exits
# with code 0. If anything is wrong or times out, it prints a red "NOT OK"
# banner listing exactly what failed, and exits with code 1.
#
# HOW TO RUN IT (typical use: SSH to the box right after a restart, run this)
# ---------------------------------------------------------------------------
#   1. Restart your server as normal:      systemctl restart <your-unit>
#   2. Immediately run this script:        ./washealthcheck.sh
#   3. Read the banner at the bottom. Green OK = safe. Red NOT OK = stop
#      and look at the "Failures:" list right above it.
#   4. (Automation) check the exit code:   echo $?
#          0 = healthy, 1 = failed, 2 = script/config problem
#
# WALKED AWAY AND CAME BACK?
# ---------------------------------------------------------------------------
# Every run automatically saves its full output to a result file (see
# RESULT_LOG below), overwritten each time. If you ran this on one box,
# switched to another SSH session to do something else, and came back
# later, you don't need to have kept that first terminal open - just run:
#   ./washealthcheck.sh --status
# from any session on the SAME box, and it prints the last run's result
# instantly (no checks re-run) and exits with that run's exit code.
#
# Optional command-line flags (all optional - defaults come from the config
# file described below):
#   -c FILE               use a specific config file instead of the default
#   --apps "App1 App2"    only check these applications (space separated)
#   -v, --verbose          also print the full detailed trace (timestamps,
#                          every sub-step) - useful when digging into a
#                          failure, noisy for a quick glance
#   --no-color             plain text output, no ANSI colors (useful when
#                          piping output to a file, or a terminal that
#                          doesn't support color)
#   --status               print the last saved result and exit - runs no
#                          checks at all (see WALKED AWAY above)
#   --syslog               also write the result to the system log
#   --alert-webhook URL    also POST the result to a webhook (e.g. Slack) on failure
#   --alert-email ADDRESS  also email the result to this address on failure
#
# For the full walkthrough (with examples and troubleshooting), see
# HOWTO.md in this same folder. For technical reference, see README.md.
#
# AT A GLANCE
# ---------------------------------------------------------------------------
#   What you need first: a config file (washealthcheck.conf, or one made by
#                        discover-setup.sh), read access to SystemOut.log,
#                        and WebSphere admin credentials if admin security
#                        is on.
#   What it asks:        nothing. It never prompts, so it is safe to run
#                        from cron, Ansible or a CI pipeline.
#   What it produces:    a checklist and an OK / NOT OK banner on screen,
#                        the same output saved to RESULT_LOG (for --status),
#                        and an exit code: 0 healthy, 1 failed, 2 setup problem.
#   What to do next:     OK means the restart is good. NOT OK means read the
#                        "Failures:" list, then re-run with -v for the detail.
#
# CONFIGURATION
# ---------------------------------------------------------------------------
# All the environment-specific settings (paths, server name, credentials,
# timeouts, etc.) live in washealthcheck.conf, NOT in this file. That way
# you never have to edit this script itself - just the config file. Copy
# washealthcheck.conf.example to washealthcheck.conf and edit the copy
# (see README.md / HOWTO.md).
# =============================================================================


# "set -u" tells bash to stop immediately if we ever try to use a variable
# that was never set (a typo, or a missing config value). This catches
# mistakes early instead of silently doing the wrong thing.
set -u


# -----------------------------------------------------------------------------
# STEP 0: Work out where this script lives, and read the config file
# -----------------------------------------------------------------------------

# Figure out the folder this script is running from, so we can find
# washealthcheck.conf and check_apps.py next to it, no matter where you
# call the script from.
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Default location of the config file. Can be overridden with -c below.
CONF_FILE="${SCRIPT_DIR}/washealthcheck.conf"

# These hold values from command-line flags, if any were given. They start
# empty/false and only get filled in by the argument parsing loop below.
CLI_APP_LIST=""
CLI_SYSLOG=""
CLI_WEBHOOK=""
CLI_EMAIL=""
VERBOSE="false"
STATUS_MODE="false"

# COLOR_MODE has three states: "auto" (default - use color only if stdout
# is a real terminal), "on" (always use color), "off" (never use color).
# Start from "auto", then let environment variables adjust it using two
# conventions other CLI tools already use (so CI systems can just set an
# env var in their pipeline config, no flag needed):
#   NO_COLOR    - https://no-color.org - any non-empty value means "off"
#   FORCE_COLOR - common convention (npm, many CLIs) - any value other
#                 than "0" or empty means "on"
# A --color/--no-color command-line flag (parsed below) always wins over
# both of these, since it's the most specific/explicit source.
COLOR_MODE="auto"
if [ -n "${NO_COLOR:-}" ]; then
  COLOR_MODE="off"
fi
if [ -n "${FORCE_COLOR:-}" ] && [ "${FORCE_COLOR:-}" != "0" ]; then
  COLOR_MODE="on"
fi

# Prints a usage message and exits. Called when arguments are wrong.
usage() {
  cat >&2 <<'USAGE'
Usage: washealthcheck.sh [options]

  -c FILE               use a specific config file instead of the default
  --apps "App1 App2"    only check these applications (space separated)
  -v, --verbose          also print the full detailed trace
  --color                 force ANSI colors on, even when not a real
                         terminal (e.g. Azure Pipelines / most CI log
                         viewers do render color, but this script can't
                         tell that on its own - see README.md)
  --no-color             force colors off
  --status               don't run any checks - just print the result of
                         the last run for this server and exit with its
                         exit code. Use this after switching away to
                         another SSH session and coming back later.
  --syslog               also write the result to the system log
  --alert-webhook URL    also POST the result to a webhook on failure
  --alert-email ADDR     also email the result to this address on failure
  -h, --help, -?         show this help text
USAGE
  exit 2
}

# Read command-line arguments one at a time. "$#" is "how many arguments
# are left"; "$1" is "the next one"; "shift" moves to the next one.
while [ $# -gt 0 ]; do
  case "$1" in
    -c)
      # -c takes the NEXT argument as the config file path, so consume 2.
      CONF_FILE="$2"
      shift 2
      ;;
    --apps)
      CLI_APP_LIST="$2"
      shift 2
      ;;
    -v|--verbose)
      VERBOSE="true"
      shift
      ;;
    --color)
      COLOR_MODE="on"
      shift
      ;;
    --no-color)
      COLOR_MODE="off"
      shift
      ;;
    --status)
      STATUS_MODE="true"
      shift
      ;;
    --syslog)
      # This flag doesn't take a value, so only consume 1 argument.
      CLI_SYSLOG="true"
      shift
      ;;
    --alert-webhook)
      CLI_WEBHOOK="$2"
      shift 2
      ;;
    --alert-email)
      CLI_EMAIL="$2"
      shift 2
      ;;
    -h|--help|-\?)
      # "-\?" is escaped so bash treats "?" as a literal question mark
      # here, not as a wildcard matching any single character.
      usage
      ;;
    *)
      echo "Unknown argument: $1" >&2
      usage
      ;;
  esac
done

# Make sure the config file actually exists before we try to load it.
if [ ! -f "$CONF_FILE" ]; then
  echo "Config file not found: $CONF_FILE" >&2
  echo "(Did you copy washealthcheck.conf.example to washealthcheck.conf and edit it?)" >&2
  exit 2
fi

# SMOKE_TEST_URLS is a list (an "array" in bash terms). We set it to an
# empty list here FIRST, so that if you're using an older config file that
# was written before this feature existed, the script still works instead
# of crashing when "set -u" notices the variable is missing. Same idea for
# WSADMIN_TIMEOUT, added later than the rest of the settings.
SMOKE_TEST_URLS=()
WSADMIN_TIMEOUT="${WSADMIN_TIMEOUT:-60}"
FAILURE_ACTION_MESSAGE="${FAILURE_ACTION_MESSAGE:-Investigate the failures below before treating this restart as healthy.}"

# "source" runs the config file as if its contents were typed right here.
# That's how all the WAS_HOME, SERVER_NAME, timeout, etc. variables get set.
# shellcheck source=washealthcheck.conf.example
source "$CONF_FILE"

# If any command-line flags were given, they override the config file's
# values. "[ -n "$X" ]" means "X is not empty".
[ -n "$CLI_APP_LIST" ] && APP_LIST="$CLI_APP_LIST"
[ -n "$CLI_SYSLOG" ] && ENABLE_SYSLOG="true"
if [ -n "$CLI_WEBHOOK" ]; then
  ENABLE_ALERT_WEBHOOK="true"
  ALERT_WEBHOOK_URL="$CLI_WEBHOOK"
fi
if [ -n "$CLI_EMAIL" ]; then
  ENABLE_ALERT_EMAIL="true"
  ALERT_EMAIL_TO="$CLI_EMAIL"
fi

# RESULT_LOG is where this run's full output gets saved, so you can check
# it later from a different SSH session with "--status" instead of having
# to keep this terminal open and watch it live. It's named after the
# server so multiple servers checked from the same folder don't overwrite
# each other's result. ":=" only sets it if the config file didn't already
# set a custom RESULT_LOG itself.
: "${RESULT_LOG:=${SCRIPT_DIR}/last-result-${SERVER_NAME}.log}"

# --status: skip every check and just show what the last run found. Exits
# with that run's exit code, so this works in automation too (e.g. "did
# the health check I kicked off earlier ever finish, and did it pass?").
if [ "$STATUS_MODE" = "true" ]; then
  if [ ! -f "$RESULT_LOG" ]; then
    echo "No previous result found for $SERVER_NAME (expected at $RESULT_LOG)." >&2
    echo "Run the health check first (without --status) after your next restart." >&2
    exit 2
  fi
  cat "$RESULT_LOG"
  last_exit="$(grep -o 'EXIT_CODE=[0-9]*' "$RESULT_LOG" | tail -n 1 | cut -d= -f2)"
  if [ -z "$last_exit" ]; then
    # File exists but doesn't look like a complete run (e.g. it was
    # interrupted mid-check) - treat that as "don't trust this", not OK.
    echo "" >&2
    echo "(Warning: this result file doesn't have a recorded exit code - the run may not have finished.)" >&2
    exit 1
  fi
  exit "$last_exit"
fi

# Make sure the folder for RESULT_LOG exists, then send everything this
# script prints from here on to BOTH the terminal and that file at the
# same time, so a normal run is automatically saved without you having to
# remember to redirect it yourself. This happens AFTER the color check
# further down would normally run, so we work out color settings first
# and only start duplicating output afterwards - see the comment there.
mkdir -p "$(dirname "$RESULT_LOG")" 2>/dev/null

# These two lists collect results as the script runs:
#   FAILURES     - one entry per problem found (used for the final verdict)
#   STATUS_LINES - one entry per application checked (just for the summary count)
FAILURES=()
STATUS_LINES=()


# -----------------------------------------------------------------------------
# Output helpers: colors, checklist rows, verbose-only trace lines
# -----------------------------------------------------------------------------

# Decide whether to actually use color, based on COLOR_MODE (set above
# from NO_COLOR/FORCE_COLOR env vars, then possibly overridden by
# --color/--no-color). "auto" is the only case that still needs to check
# whether stdout is a real terminal - "on"/"off" are explicit and skip
# that check entirely. This matters in CI systems like Azure Pipelines:
# stdout there is captured into a log stream, not a real terminal, so
# "auto" naturally comes out as "off" even though Azure's own log viewer
# can render ANSI color perfectly well - use --color (or FORCE_COLOR=1
# in the pipeline's env) there if you want the color to show up.
case "$COLOR_MODE" in
  on)  use_color="true" ;;
  off) use_color="false" ;;
  *)   if [ -t 1 ]; then use_color="true"; else use_color="false"; fi ;;
esac

# "$'...'" here makes bash turn \033 into a real ESC byte once, right
# now, rather than a literal backslash - that's why we don't need
# "echo -e" anywhere below.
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

# From here on, duplicate everything this script prints to BOTH the
# terminal (as normal) AND to RESULT_LOG, using "tee". We do this AFTER
# deciding on colors above (which checks whether the terminal you're
# actually typing into is a real terminal) rather than before, because
# once output is running through tee, this script's own idea of "am I
# writing to a terminal" would otherwise become "no" (it's writing to a
# pipe to tee), which would wrongly turn color off even when you're
# watching it live. This way colors still work live, AND the same run
# gets saved to disk automatically - so "--status" from another SSH
# session later just reads that file, no need to keep this session open
# or remember to redirect output yourself.
exec > >(tee "$RESULT_LOG") 2>&1

# Verbose-only trace line, timestamped. Only prints anything when -v/--verbose
# was given - otherwise it's silent, keeping default output short.
debug() {
  if [ "$VERBOSE" = "true" ]; then
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*"
  fi
}

# Record a failure. Always recorded (so the final banner/summary is always
# accurate); only printed immediately in verbose mode, since the checklist
# row and the "Failures:" list at the end cover it for everyone else.
fail() {
  FAILURES+=("$1")
  debug "FAIL: $1"
}

# Print one checklist row. Always visible, regardless of --verbose - this
# is the main thing a person reads at a glance.
#   $1 = step label, e.g. "1/4"
#   $2 = short description
#   $3 = result: OK | FAILED | SKIPPED
#   $4 = optional extra detail, e.g. "15s" or "3 apps"
print_check() {
  step_label="$1"
  desc="$2"
  result="$3"
  detail="${4:-}"

  case "$result" in
    OK)      color="$C_GREEN" ;;
    SKIPPED) color="$C_YELLOW" ;;
    *)       color="$C_RED" ;;
  esac

  if [ -n "$detail" ]; then
    printf "  [%s] %-34s %s%-7s%s (%s)\n" "$step_label" "$desc" "$color" "$result" "$C_RESET" "$detail"
  else
    printf "  [%s] %-34s %s%-7s%s\n" "$step_label" "$desc" "$color" "$result" "$C_RESET"
  fi
}

# Run a command with a hard time limit, if the "timeout" command is
# available (standard on RHEL6+). This stops a single stuck call (e.g. a
# hung wsadmin connection) from freezing the whole script indefinitely -
# nobody wants to sit staring at a frozen terminal wondering if it's
# still working.
HAVE_TIMEOUT="false"
if command -v timeout >/dev/null 2>&1; then
  HAVE_TIMEOUT="true"
fi

run_with_timeout() {
  secs="$1"
  shift
  if [ "$HAVE_TIMEOUT" = "true" ]; then
    timeout "$secs" "$@"
  else
    "$@"
  fi
}


echo "${C_BOLD}WebSphere restart health check - ${SERVER_NAME}${C_RESET}"
echo "Started: $(date '+%Y-%m-%d %H:%M:%S')"
echo ""


# -----------------------------------------------------------------------------
# Sanity checks - make sure the tools we need actually exist before we start
# -----------------------------------------------------------------------------

if [ ! -x "$SERVERSTATUS_BIN" ]; then
  echo "serverStatus.sh not found/executable: $SERVERSTATUS_BIN" >&2
  exit 2
fi
if [ ! -x "$WSADMIN_BIN" ]; then
  echo "wsadmin.sh not found/executable: $WSADMIN_BIN" >&2
  exit 2
fi

# Before we start waiting, remember how many lines are already in
# SystemOut.log. Every later check for new log messages will only look at
# lines ADDED after this point, so we never accidentally match something
# left over from a previous restart.
if [ -f "$SYSTEMOUT_LOG" ]; then
  START_LINE=$(wc -l < "$SYSTEMOUT_LOG" 2>/dev/null || echo 0)
else
  START_LINE=0
fi
debug "Baseline SystemOut.log line count: $START_LINE"


# -----------------------------------------------------------------------------
# CHECK 1: Ask WebSphere's own serverStatus.sh whether the server is STARTED
# -----------------------------------------------------------------------------
# We call serverStatus.sh repeatedly (a "polling loop") because right after
# a restart the server usually isn't STARTED yet - we keep checking every
# few seconds until it is, or until we give up after SERVERSTATUS_TIMEOUT
# seconds. Each individual call is capped at 30s by run_with_timeout, so a
# single hung call can't block the whole script past its own timeout.

debug "Waiting up to ${SERVERSTATUS_TIMEOUT}s for serverStatus.sh to report STARTED..."

elapsed=0
server_started="false"
status_output=""

while [ "$elapsed" -lt "$SERVERSTATUS_TIMEOUT" ]; do
  # Run serverStatus.sh and capture everything it prints (both normal
  # output and error output, via "2>&1").
  status_output="$(run_with_timeout 30 "$SERVERSTATUS_BIN" "$SERVER_NAME" 2>&1)"

  # grep -q searches for text quietly (no output, just a pass/fail result).
  if echo "$status_output" | grep -q "is STARTED"; then
    server_started="true"
    break
  fi

  sleep "$POLL_INTERVAL"
  elapsed=$((elapsed + POLL_INTERVAL))
done

if [ "$server_started" = "true" ]; then
  debug "serverStatus.sh: $SERVER_NAME is STARTED (after ${elapsed}s)"
  print_check "1/4" "Server process state" "OK" "${elapsed}s"
else
  fail "serverStatus.sh did not report STARTED within ${SERVERSTATUS_TIMEOUT}s. Last output: $status_output"
  print_check "1/4" "Server process state" "FAILED" "timeout after ${elapsed}s"
fi


# -----------------------------------------------------------------------------
# CHECK 2: Wait for "open for e-business" in the log, and scan for errors
# -----------------------------------------------------------------------------
# This is the real "is the application actually ready" signal. WebSphere
# prints a specific line (containing "WSVR0001I" and "open for e-business")
# once every part of the server has finished starting.
#
# IMPORTANT: "open for e-business" on its own is NOT enough. WebSphere can
# also log a DEGRADED version of that same line - e.g.
# "open for e-business with issues" - meaning the server considers itself
# started, but something didn't come up cleanly. This was the exact
# original problem this script was written to catch: systemd sees a
# successful restart, and a naive log check would see "open for
# e-business" and also call it healthy, but the server is telling you
# right there in the log that it isn't. So this check looks at the WHOLE
# matching line, not just whether it contains "open for e-business", and
# separately checks that line for the degraded-start wording
# (OPEN_FOR_BUSINESS_ISSUES_PATTERN, set in the config file).

debug "Waiting up to ${OPEN_FOR_BUSINESS_TIMEOUT}s for 'open for e-business' in SystemOut.log..."

check2_before=${#FAILURES[@]}
elapsed=0
ofb_found="false"
ofb_line=""

while [ "$elapsed" -lt "$OPEN_FOR_BUSINESS_TIMEOUT" ]; do
  # "tail -n +N" prints the file starting from line N onward - this is how
  # we only look at lines added since START_LINE (i.e. since this restart).
  # We capture the actual matching line (not just a yes/no) so we can
  # inspect its wording below.
  if [ -f "$SYSTEMOUT_LOG" ]; then
    match="$(tail -n +$((START_LINE + 1)) "$SYSTEMOUT_LOG" | grep "WSVR0001I.*open for e-business" | tail -n 1)"
    if [ -n "$match" ]; then
      ofb_found="true"
      ofb_line="$match"
      break
    fi
  fi
  sleep "$POLL_INTERVAL"
  elapsed=$((elapsed + POLL_INTERVAL))
done

if [ "$ofb_found" = "true" ]; then
  # grep -qi means "search case-insensitively, no output, just pass/fail".
  if echo "$ofb_line" | grep -qi "$OPEN_FOR_BUSINESS_ISSUES_PATTERN"; then
    fail "Server reported open for e-business WITH ISSUES (after ${elapsed}s): $ofb_line"
  else
    debug "SystemOut.log: clean open for e-business confirmed (after ${elapsed}s): $ofb_line"
  fi
else
  fail "'open for e-business' not seen in SystemOut.log within ${OPEN_FOR_BUSINESS_TIMEOUT}s"
fi

# Now look at that same "new lines only" section of the log for anything
# that matches our list of error keywords (ERROR_GREP_PATTERN, set in the
# config file). grep -E means "use extended regex", which lets the config
# file list several patterns separated by "|" (meaning "or").
error_lines=""
if [ -f "$SYSTEMOUT_LOG" ]; then
  error_lines="$(tail -n +$((START_LINE + 1)) "$SYSTEMOUT_LOG" | grep -E "$ERROR_GREP_PATTERN")"

  if [ -n "$error_lines" ]; then
    error_count=$(echo "$error_lines" | wc -l)
    fail "$error_count error-pattern line(s) found in SystemOut.log during startup window"
  else
    debug "No error-pattern lines found in the startup window"
  fi
fi

if [ "${#FAILURES[@]}" -gt "$check2_before" ]; then
  print_check "2/4" "Open for e-business (clean)" "FAILED" "${elapsed}s"
else
  print_check "2/4" "Open for e-business (clean)" "OK" "${elapsed}s"
fi

# Always show the actual error lines when there are any - this is the
# detail a person needs immediately, not something to hide behind -v.
if [ -n "$error_lines" ]; then
  echo "        ${C_YELLOW}--- matching error lines ---${C_RESET}"
  echo "$error_lines" | sed 's/^/        /'
  echo "        ${C_YELLOW}--- end ---${C_RESET}"
fi


# -----------------------------------------------------------------------------
# CHECK 3: Ask wsadmin whether each application is individually STARTED
# -----------------------------------------------------------------------------
# A server can report STARTED and still have one specific application that
# failed. wsadmin.sh runs check_apps.py (a small script written in Jython,
# WebSphere's built-in scripting language) which asks WebSphere directly.
# The whole call is capped at WSADMIN_TIMEOUT seconds (config file,
# default 60) so a connectivity problem can't hang the script forever.

check3_before=${#FAILURES[@]}
check3_start=$SECONDS

# Build up the list of arguments we'll pass to wsadmin.sh. In bash, a
# "( ... )" after "VAR=" creates an array (a list of separate values), and
# "VAR+=( ... )" appends more items to it. We use an array here instead of
# one long string so that spaces inside values (like a password) can't
# accidentally get split into the wrong place.
WSADMIN_ARGS=(-lang jython -conntype "$WSADMIN_CONN_TYPE" -host "$WSADMIN_HOST" -port "$WSADMIN_PORT")

# Only add login details if admin security is turned on for this server.
if [ "${SECURITY_ENABLED:-true}" = "true" ]; then
  if [ -n "${WSADMIN_PROPS_FILE:-}" ]; then
    # Preferred: a properties file (kept private with file permissions)
    # instead of a plain-text password on the command line.
    WSADMIN_ARGS+=(-p "$WSADMIN_PROPS_FILE")
  elif [ -n "${WSADMIN_USER:-}" ] && [ -n "${WSADMIN_PASS:-}" ]; then
    WSADMIN_ARGS+=(-user "$WSADMIN_USER" -password "$WSADMIN_PASS")
  fi
fi

# Tell wsadmin.sh to run our helper script, and pass it the server name.
WSADMIN_ARGS+=(-f "${SCRIPT_DIR}/check_apps.py" "$SERVER_NAME")

# APP_LIST (from the config file) is a plain string like "App1 App2".
# Turning it into an array (APP_LIST_ARR) splits it on spaces, so each app
# name becomes its own separate argument to check_apps.py.
# shellcheck disable=SC2206
APP_LIST_ARR=($APP_LIST)
# Only append if there's actually something in the array. On some bash
# versions (including the one on RHEL6), expanding "${ARR[@]}" for a
# completely empty array trips "set -u"'s unbound-variable check even
# though the array itself is defined - this sidesteps that.
if [ "${#APP_LIST_ARR[@]}" -gt 0 ]; then
  WSADMIN_ARGS+=("${APP_LIST_ARR[@]}")
fi

# Run wsadmin.sh with all the arguments we built above, and capture
# everything it prints plus its exit code ("$?").
app_output="$(run_with_timeout "$WSADMIN_TIMEOUT" "$WSADMIN_BIN" "${WSADMIN_ARGS[@]}" 2>&1)"
app_rc=$?

app_count=0
if [ "$app_rc" -ne 0 ] || echo "$app_output" | grep -q "APPSTATUS_FATAL"; then
  fail "wsadmin app-state check failed to run cleanly (exit $app_rc). Output: $app_output"
else
  # check_apps.py prints one line per application, formatted like:
  #   APPSTATUS:MyAppName:STARTED
  # We read that output one line at a time and pull out the app name and
  # its state using "cut" (cuts a line into fields by a delimiter, here ":").
  while IFS= read -r line; do
    case "$line" in
      APPSTATUS:*)
        app_name="$(echo "$line" | cut -d: -f2)"
        app_state="$(echo "$line" | cut -d: -f3-)"
        STATUS_LINES+=("$app_name: $app_state")
        app_count=$((app_count + 1))
        if [ "$app_state" != "STARTED" ]; then
          fail "Application '$app_name' is not STARTED (state: $app_state)"
        else
          debug "Application '$app_name': STARTED"
        fi
        ;;
    esac
  done <<< "$app_output"
fi

check3_elapsed=$((SECONDS - check3_start))
if [ "${#FAILURES[@]}" -gt "$check3_before" ]; then
  print_check "3/4" "Application states" "FAILED" "${check3_elapsed}s"
else
  print_check "3/4" "Application states" "OK" "${app_count} app(s), ${check3_elapsed}s"
fi


# -----------------------------------------------------------------------------
# CHECK 4 (optional): Smoke test real HTTP endpoints
# -----------------------------------------------------------------------------
# Checks 1-3 only look at whether things STARTED. Some problems (for
# example, a library version mismatch between the environment an app was
# tested in and the one it's deployed to) only cause an error the first
# time a particular piece of code actually runs - which might not happen
# until a real user hits it. If you list a URL here, this step calls it
# right now, so a lazy failure like that gets caught before you and your
# team consider the restart successful.
#
# This step only runs at all if SMOKE_TEST_URLS (set in the config file)
# has at least one entry in it. Apps with no web address to call can just
# be left out - there is nothing wrong with running zero smoke tests.

check4_before=${#FAILURES[@]}
check4_start=$SECONDS

if [ "${#SMOKE_TEST_URLS[@]}" -gt 0 ]; then
  debug "Running ${#SMOKE_TEST_URLS[@]} smoke test(s)..."

  for entry in "${SMOKE_TEST_URLS[@]}"; do
    # Each entry is either just a URL, e.g.:
    #   https://localhost:9443/app1/health
    # or a URL plus some text we expect to see in the response, separated
    # by "|", e.g.:
    #   https://localhost:9443/app2/ping|OK
    #
    # "cut -d'|' -f1" takes everything before the first "|" (the URL).
    # "cut -d'|' -f2-" takes everything after it (the expected text).
    url="$(echo "$entry" | cut -d'|' -f1)"
    if echo "$entry" | grep -q '|'; then
      expected_str="$(echo "$entry" | cut -d'|' -f2-)"
    else
      expected_str=""
    fi

    # mktemp creates a temporary, unique file to hold the response body
    # from curl, so we can search it for expected_str if we need to.
    body_file="$(mktemp)"

    # curl calls the URL:
    #   -s               silent (no progress bar)
    #   -o "$body_file"  save the response body to our temp file
    #   -w '%{http_code}' print just the HTTP status code (e.g. 200) afterwards
    #   -m "$SMOKE_TEST_TIMEOUT"  give up after this many seconds
    #   $SMOKE_TEST_CURL_OPTS    any extra options from the config file (e.g. -k)
    # shellcheck disable=SC2086
    http_code="$(curl -s -o "$body_file" -w '%{http_code}' -m "$SMOKE_TEST_TIMEOUT" $SMOKE_TEST_CURL_OPTS "$url" 2>/dev/null)"
    curl_rc=$?

    if [ "$curl_rc" -ne 0 ]; then
      fail "Smoke test unreachable: $url (curl exit $curl_rc)"
    elif [ "$http_code" != "$SMOKE_TEST_EXPECTED_STATUS" ]; then
      fail "Smoke test bad status: $url returned HTTP $http_code (expected $SMOKE_TEST_EXPECTED_STATUS)"
    elif [ -n "$expected_str" ] && ! grep -q -F "$expected_str" "$body_file"; then
      # -F means "search for this as plain text", not as a regex pattern.
      fail "Smoke test body mismatch: $url did not contain '$expected_str'"
    else
      debug "Smoke test OK: $url"
    fi

    # Clean up the temp file now that we're done with it.
    rm -f "$body_file"
  done

  check4_elapsed=$((SECONDS - check4_start))
  if [ "${#FAILURES[@]}" -gt "$check4_before" ]; then
    print_check "4/4" "Smoke tests" "FAILED" "${check4_elapsed}s"
  else
    print_check "4/4" "Smoke tests" "OK" "${#SMOKE_TEST_URLS[@]} url(s), ${check4_elapsed}s"
  fi
else
  debug "No smoke test URLs configured - skipping (fine for apps with no HTTP endpoint)"
  print_check "4/4" "Smoke tests" "SKIPPED" "no URLs configured"
fi


# -----------------------------------------------------------------------------
# Final banner, summary, and optional notifications
# -----------------------------------------------------------------------------
# "${#FAILURES[@]}" means "how many items are in the FAILURES list".

echo ""

if [ "${#FAILURES[@]}" -eq 0 ]; then
  SUMMARY="OK: $SERVER_NAME is open for e-business with no detected errors (${#STATUS_LINES[@]} app(s) checked)."
  RESULT=0
  echo "${C_GREEN}${C_BOLD}============================================================${C_RESET}"
  echo "${C_GREEN}${C_BOLD}  OK - $SERVER_NAME is genuinely open for e-business${C_RESET}"
  echo "${C_GREEN}${C_BOLD}============================================================${C_RESET}"
else
  SUMMARY="FAILED: $SERVER_NAME restart health check found ${#FAILURES[@]} issue(s): $(printf '%s; ' "${FAILURES[@]}")"
  RESULT=1
  echo "${C_RED}${C_BOLD}============================================================${C_RESET}"
  echo "${C_RED}${C_BOLD}  NOT OK - $SERVER_NAME has issues, do not consider this${C_RESET}"
  echo "${C_RED}${C_BOLD}  restart healthy${C_RESET}"
  echo "${C_RED}${C_BOLD}============================================================${C_RESET}"
  if [ -n "$FAILURE_ACTION_MESSAGE" ]; then
    echo "${C_YELLOW}${C_BOLD}  ACTION: ${FAILURE_ACTION_MESSAGE}${C_RESET}"
    echo "${C_RED}${C_BOLD}============================================================${C_RESET}"
  fi
  echo ""
  echo "${C_BOLD}Failures:${C_RESET}"
  for f in "${FAILURES[@]}"; do
    echo "  - $f"
  done
fi
echo ""

# This line is deliberately plain (no color codes) so it's easy to grep
# back out of RESULT_LOG later - "--status" reads this to know both what
# to print AND what exit code to reuse.
echo "RUN_COMPLETE: EXIT_CODE=${RESULT} TIMESTAMP=$(date '+%Y-%m-%d %H:%M:%S')"

# These next three notification methods are all OFF by default. Turn them
# on in washealthcheck.conf (or with the matching command-line flag) if
# you want them. The script's exit code (0 or 1) works on its own even
# with all of these left off - that's the main way other tools/scripts
# should check the result.

if [ "${ENABLE_SYSLOG:-false}" = "true" ]; then
  # "logger" writes a message to the system log (visible via journalctl
  # or /var/log/messages, depending on your setup).
  logger -t "${SYSLOG_TAG:-washealthcheck}" "$SUMMARY"
fi

if [ "$RESULT" -ne 0 ]; then
  if [ "${ENABLE_ALERT_WEBHOOK:-false}" = "true" ] && [ -n "${ALERT_WEBHOOK_URL:-}" ]; then
    # Build a small JSON message and POST it to the webhook URL. The "sed"
    # command just escapes any quote marks in the summary so the JSON
    # stays valid.
    payload=$(printf '{"text":"%s"}' "$(echo "$SUMMARY" | sed 's/"/\\"/g')")
    curl -s -m 10 -X POST -H 'Content-Type: application/json' -d "$payload" "$ALERT_WEBHOOK_URL" >/dev/null 2>&1
  fi
  if [ "${ENABLE_ALERT_EMAIL:-false}" = "true" ] && [ -n "${ALERT_EMAIL_TO:-}" ]; then
    echo "$SUMMARY" | mail -s "WebSphere health check FAILED: $SERVER_NAME" -r "${ALERT_EMAIL_FROM:-washealthcheck}" "$ALERT_EMAIL_TO" 2>/dev/null
  fi
fi

# Exit with 0 (success) if everything passed, or 1 (failure) otherwise.
# This is the main thing to check when calling this script from another
# tool: "if washealthcheck.sh; then ... else ... fi", or "echo $?" by hand.
exit "$RESULT"
