#!/bin/bash
# Tests the macOS installer in dist/ on a GitHub-hosted Mac: OSNotepad must go on
# when its backend stops by itself.
#
# Runs after scripts/build-macos.sh, in the "macOS build" and "Release" jobs:
#
#   1. install, open OSNotepad and wait until its backend answers;
#   2. stop the backend, first with a stop signal, then by force. Each time the same
#      window gets a new backend on the same port, and the log says why the old one
#      stopped;
#   3. go on stopping it: after three restarts within five minutes OSNotepad gives
#      up and shows its error message, and does not start a fourth.
#
# It stops at the first check that fails, and the job fails with it.
#
# Only for GitHub's own Macs, which are deleted after the job: it installs OSNotepad
# and stops its programs. It refuses to run anywhere else.
set -euo pipefail

if [ "${GITHUB_ACTIONS:-}" != true ] || [ "${RUNNER_ENVIRONMENT:-}" != github-hosted ]; then
  echo "ERROR: This test installs OSNotepad and stops it by force. It runs only on GitHub's own Macs." >&2
  exit 1
fi

root=$(cd "$(dirname "$0")/.." && pwd)
app=/Applications/OSNotepad.app
log="/Library/Application Support/OSNotepad/logs/notepad.log"

step() { printf '\n==> %s\n' "$1"; }

window() { pgrep -f "^$app/Contents/MacOS/" || true; }

# The Erlang program itself, not the small programs it starts.
backend() { pgrep -f "^$app/Contents/Resources/.*/beam\.smp" || true; }

# The port a backend listens on. Nothing while it starts.
port_of() {
  sudo lsof -nP -a -p "$1" -iTCP -sTCP:LISTEN -Fn 2>/dev/null | sed -n 's/^n127\.0\.0\.1://p' | head -n 1
}

# Does it answer on this port? It refuses everything but its own window, so also us.
answers() {
  [ "$(curl -s -o /dev/null -m 5 -w '%{http_code}' "http://127.0.0.1:$1/")" = 403 ]
}

log_has() { sudo grep -qF "$1" "$log" 2>/dev/null; }

fail() {
  printf '\n::error::%s\n' "$1"
  echo "Running from $app:"
  ps -axo pid,ppid,etime,command | grep -F "$app/" | grep -vF 'grep' | cut -c1-200 || true
  echo "End of $log:"
  sudo tail -n 60 "$log" || true
  exit 1
}

ok() { echo "    ok: $1"; }

# Runs a command every half second until it works, for at most $1 seconds.
wait_until() {
  local end=$((SECONDS + $1))
  shift
  until "$@"; do
    [ "$SECONDS" -lt "$end" ] || return 1
    sleep 0.5
  done
}

# One backend that is not the one with process id $old. Sets $new and $port.
old=
new_backend() {
  new=$(backend)
  case "$new" in '' | *[!0-9]*) return 1 ;; esac
  [ "$new" != "$old" ] || return 1
  port=$(port_of "$new")
  [ -n "$port" ]
}

# Stops the backend with signal $1 and waits for the next one.
stop_backend() {
  local before=$port
  old=$new
  sudo kill "-$1" "$old"
  wait_until 60 new_backend || fail "No new backend after signal $1."
  ok "a new backend runs"
  [ "$(window)" = "$first_window" ] || fail "The window is not the same one."
  ok "the window is still the same one"
  [ "$port" = "$before" ] || fail "The new backend has port $port, not $before."
  ok "the new backend has the same port"
  wait_until 10 answers "$port" || fail "The new backend does not answer."
  ok "it answers, and only its own window may use it"
}

step "Installing OSNotepad"
set -- "$root"/dist/osnotepad_*.pkg
[ $# -eq 1 ] && [ -f "$1" ] || fail "Expected one installer in dist."
sudo installer -pkg "$1" -target /

step "Opening it"
open -a "$app"
wait_until 120 new_backend || fail "The backend did not start."
first_window=$(window)
case "$first_window" in '' | *[!0-9]*) fail "Expected one window program, found '$first_window'." ;; esac
wait_until 10 answers "$port" || fail "The backend does not answer."
ok "OSNotepad is open and its backend answers"

step "Stopping the backend with a stop signal"
stop_backend TERM
wait_until 10 log_has "the backend stops: the system or another program told it to" ||
  fail "The log does not say that the backend was told to stop."
wait_until 10 log_has "the backend before this one stopped (exit status: 0)" ||
  fail "The log does not say how the backend ended."
ok "the log says why"

step "Stopping the backend by force"
stop_backend KILL
wait_until 10 log_has "the backend before this one stopped (signal: 9" ||
  fail "The log does not say that the backend was stopped by force."
ok "the log says why"

step "Stopping it more often than OSNotepad starts it again"
stop_backend KILL
sudo kill -KILL "$new"
sleep 15
[ -z "$(backend)" ] || fail "OSNotepad started its backend a fourth time."
ok "it was not started again"
[ "$(window)" = "$first_window" ] || fail "OSNotepad closed without its error message."
ok "OSNotepad is still there, with its error message"

kill "$first_window"
printf '\nOSNotepad goes on when its backend stops, and gives up when it keeps stopping.\n'
