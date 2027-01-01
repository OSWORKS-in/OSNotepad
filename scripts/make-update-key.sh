#!/usr/bin/env bash
# Makes the key that signs OSNotepad's updates. Once, before the first release with
# the Update button. See docs/releasing.md.
#
#   scripts/make-update-key.sh <file for the secret key>
#   scripts/make-update-key.sh ~/osnotepad-update-key.pem
#
# The public half goes into packaging/update-key.pub: commit it. The secret half goes
# into the file you name, outside this project. Whoever has it can sign an update that
# every OSNotepad installs, so never commit, mail or upload it anywhere but GitHub's
# secrets.
#
#   --replace   also when there is a key already. OSNotepad that is installed today
#               knows only the old key: everyone must install the next version by hand.
#
# Needs openssl 3.
set -euo pipefail

replace=0
if [ "${1:-}" = --replace ]; then
  replace=1
  shift
fi
if [ $# -ne 1 ] || [ -z "$1" ] || [ "${1#-}" != "$1" ]; then
  sed -n '2,18p' "$0" | sed 's/^# \{0,1\}//' >&2
  exit 2
fi

fail() {
  echo "ERROR: $1" >&2
  exit 1
}

root=$(cd "$(dirname "$0")/.." && pwd -P)
public_file="$root/packaging/update-key.pub"
folder=$(cd "$(dirname "$1")" 2>/dev/null && pwd -P) || fail "The folder $(dirname "$1") does not exist."
secret_file="$folder/$(basename "$1")"

case "$secret_file" in
  "$root"/*) fail "Choose a place outside this project, so that the secret key is never committed." ;;
esac
[ ! -e "$secret_file" ] && [ ! -L "$secret_file" ] || fail "$secret_file exists already. Nothing was changed."
if [ "$replace" = 0 ] && grep -Eq '^[^#[:space:]]' "$public_file"; then
  fail "There is a key already in packaging/update-key.pub. Read about --replace in this script first."
fi

# Only this user can read it.
umask 077
openssl genpkey -algorithm ed25519 -out "$secret_file" || fail "openssl could not make the key."
# The last 32 bytes are the key itself.
public=$(openssl pkey -in "$secret_file" -pubout -outform DER | tail -c 32 | base64)

comments=$(grep '^#' "$public_file")
printf '%s\n%s\n' "$comments" "$public" >"$public_file"

cat <<TEXT
Done.

  Public key, commit it:     packaging/update-key.pub
  Secret key, keep it safe:  $secret_file

Next:
  1. On GitHub, in the repository that makes the releases: Settings → Environments →
     release → Add environment secret. Name: UPDATE_SIGNING_KEY. Value: everything in
     the secret key's file, with its first and last line.
  2. Copy the file to a USB drive that you lock away. GitHub never shows it again.
  3. Delete the file from this computer.
TEXT
