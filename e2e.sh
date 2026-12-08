#!/bin/bash
# End to end against the running daemon: speaks a sentence into an M4A, sends it as a signed Index webhook, and checks
# that the transcript was pasted into a fresh TextEdit document and the clipboard was restored.
# Leaves its evidence in build/e2e/ (request, response, pasted text, result).
set -eu
cd "$(dirname "$0")"
. ./.env
url=${1:-http://localhost:${PORT:-8788}}
out=build/e2e; rm -rf "$out"; mkdir -p "$out"
phrase="The quick brown fox jumps over the lazy dog"
say -o "$out/audio.m4a" --data-format=aac "$phrase"

send() { # $1 = test flag (true|false)
  boundary=e2e$RANDOM$RANDOM
  {
    printf -- "--%s\r\nContent-Disposition: form-data; name=\"recordedAt\"\r\n\r\n%s\r\n" "$boundary" "$(date +%s)000"
    if [ "$1" = true ]; then
      printf -- "--%s\r\nContent-Disposition: form-data; name=\"test\"\r\n\r\ntrue\r\n" "$boundary"
    else
      printf -- "--%s\r\nContent-Disposition: form-data; name=\"audio\"; filename=\"r.m4a\"\r\nContent-Type: audio/mp4\r\n\r\n" "$boundary"
      cat "$out/audio.m4a"; printf "\r\n"
    fi
    printf -- "--%s--\r\n" "$boundary"
  } > "$out/body"
  ts=$(date +%s); delivery=$(uuidgen); test01=$([ "$1" = true ] && echo 1 || echo 0)
  sig=$( { printf 'v1\n%s\n%s\nhold\n%s\n' "$ts" "$delivery" "$test01"; cat "$out/body"; } \
    | openssl dgst -sha256 -hmac "$WEBHOOK_SIGNING_SECRET" -r | cut -d' ' -f1)
  curl -sS -o "$out/response-$1.json" -w '%{http_code}' --max-time 90 "$url" \
    -H "Content-Type: multipart/form-data; boundary=$boundary" -H "X-Index-Webhook-Version: 1" \
    -H "X-Index-Timestamp: $ts" -H "X-Index-Delivery: $delivery" -H "X-Index-Trigger: hold" \
    -H "X-Index-Test: $1" -H "X-Index-Signature: $sig" --data-binary @"$out/body"
}

fail() { echo "FAIL: $*" | tee "$out/result"; exit 1; }

[ "$(send true)" = 200 ] || fail "test event: $(cat "$out/response-true.json")"
echo "test event ok: $(cat "$out/response-true.json")"

sentinel="clipboard-before-$RANDOM"
printf %s "$sentinel" | pbcopy
osascript -e 'tell application "TextEdit" to activate' -e 'tell application "TextEdit" to make new document' >/dev/null
sleep 1
code=$(send false)
sleep 1
osascript -e 'tell application "TextEdit" to get text of front document' > "$out/pasted.txt"
osascript -e 'tell application "TextEdit" to close front document saving no' >/dev/null
[ "$code" = 200 ] || fail "recording: $code $(cat "$out/response-false.json")"
echo "pasted: $(cat "$out/pasted.txt")"
grep -qi "lazy dog" "$out/pasted.txt" || fail "TextEdit doesn't contain the phrase"
[ "$(pbpaste)" = "$sentinel" ] || fail "clipboard not restored (got: $(pbpaste))"

# With the display asleep (as with the lid closed) the recording is discarded: nothing pasted, clipboard untouched.
pmset displaysleepnow; sleep 3
code=$(send false)
caffeinate -u -t 1
[ "$code" = 200 ] || fail "asleep: $code $(cat "$out/response-false.json")"
echo "asleep: $(cat "$out/response-false.json")"
grep -q '"discarded"' "$out/response-false.json" || fail "recording wasn't discarded while the display slept"
[ "$(pbpaste)" = "$sentinel" ] || fail "clipboard changed while the display slept (got: $(pbpaste))"
echo "PASS" | tee "$out/result"
