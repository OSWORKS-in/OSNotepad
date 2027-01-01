#!/bin/bash
# Tests the macOS installer in dist/ on a GitHub-hosted Mac: OSNotepad must go on
# when its backend stops by itself, open again after a crash, and install an update.
#
# Runs after scripts/build-macos.sh, in the "macOS build" and "Release" jobs:
#
#   1. install, open OSNotepad and wait until its backend answers;
#   2. stop the backend, first with a stop signal, then by force. Each time the same
#      window gets a new backend on the same port, and the log says why the old one
#      stopped;
#   3. the full log cannot be read without an OSNotepad Admin;
#   4. go on stopping it: after three restarts within five minutes OSNotepad gives
#      up and shows its error message, and does not start a fourth;
#   5. end the window by force: it opens again. Told to close, it stays closed;
#   6. install an update with the program behind the Update button
#      (scripts/make-test-update.mjs): not while OSNotepad is open, and never a
#      changed installer. The window that asks for the password cannot be tested here.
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
log="/Library/Application Support/OSNotepad/logs/stops.log"

step() { printf '\n==> %s\n' "$1"; }

# The program of the window, and not the copy of it that waits for a crash.
window() {
  pgrep -lf "^$app/Contents/MacOS/" | grep -v -e ' --watch=' | cut -d ' ' -f 1 || true
}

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

step "Reading the log without a password"
encrypted="${log%stops.log}notepad.elog"
sudo test -s "$encrypted" || fail "$encrypted is missing or empty."
if sudo grep -qaF -e backend -e warning "$encrypted"; then fail "$encrypted can be read."; fi
ok "the other log is there, and cannot be read"
printf 'nobody\nwrong\n' | sudo osnotepad logs >/tmp/shown.txt 2>/tmp/said.txt && fail "It was shown without an Admin."
grep -qF "has not been set up yet" /tmp/shown.txt /tmp/said.txt || fail "osnotepad logs did not answer: $(cat /tmp/said.txt)"
ok "osnotepad logs runs, and shows nothing without an Admin"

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

step "Closing it"
closed() { ! pgrep -f "^$app/" >/dev/null; }
# Longer than the time after which it opens again when it crashed.
stays_closed() {
  wait_until 30 closed || fail "OSNotepad did not close."
  sleep 8
  closed || fail "OSNotepad opened again after it was told to close."
  ok "it closes, and stays closed"
}
kill "$first_window"
stays_closed

step "Ending the window by force"
old=
open -a "$app"
wait_until 120 new_backend || fail "The backend did not start."
first_window=$(window)
old=$new
kill -KILL "$first_window"
wait_until 60 new_backend || fail "OSNotepad did not open again."
case "$(window)" in
  "$first_window" | '' | *[!0-9]*) fail "Expected one new window program, found '$(window)'." ;;
esac
wait_until 10 answers "$port" || fail "The new backend does not answer."
ok "OSNotepad opened again, with a new backend"

step "Making an update for this test"
test_update="${RUNNER_TEMP:?}/osnotepad-update"
node "$root/scripts/make-test-update.mjs" "$test_update" || fail "The test update could not be made."
update() {
  sudo "$test_update/osnotepad-updater" install --find "$test_update/$1" >/tmp/updated.txt 2>&1
}
said() { grep -qF "$1" /tmp/updated.txt || fail "The updater did not say '$1': $(cat /tmp/updated.txt)"; }

step "Installing the update"
if update updates; then fail "It was installed while OSNotepad was open."; fi
said "Close OSNotepad for every user of this Mac first."
ok "not while OSNotepad is open"
kill "$(window)"
stays_closed
if update updates-bad; then fail "A changed installer was installed."; fi
said "did not pass the safety check"
ok "a changed installer is refused"
installed_at() { stat -f %c "$app/Contents/MacOS"/*; }
before=$(installed_at)
update updates || fail "The update was not installed: $(cat /tmp/updated.txt)"
[ "$(installed_at)" != "$before" ] || fail "The updater installed nothing."
ok "the update is installed"
if sudo osnotepad update >/tmp/updated.txt 2>&1; then fail "osnotepad update installed something."; fi
grep -qF -e "No new version is waiting" -e "Updating is not set up" /tmp/updated.txt ||
  fail "osnotepad update did not answer: $(cat /tmp/updated.txt)"
ok "osnotepad update runs, and has nothing to install"
old=
open -a "$app"
wait_until 120 new_backend || fail "The backend did not start after the update."
wait_until 10 answers "$port" || fail "The backend does not answer after the update."
ok "OSNotepad works after the update"
kill "$(window)"

printf '\nOSNotepad goes on when its backend stops, opens again after a crash, and can be updated.\n'
