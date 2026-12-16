#!/usr/bin/env bash
# emu_verify.sh — run inside GitHub Actions (ubuntu-latest) while Android emulator is booted
set -u

mkdir -p out
log() {
  echo "$(date -u +%H:%M:%S) $*" | tee -a out/emu.log
  if [ -n "${LOG_URL:-}" ]; then
    curl -s -m 10 -X POST --data-binary "$(date -u +%H:%M:%S) $*" "$LOG_URL" >/dev/null 2>&1 || true
  fi
}

log "start, SC=${SC:-} POLL_URL=${POLL_URL:-}"

adb wait-for-device

# wait for boot_completed (max 15 min)
for i in $(seq 1 180); do
  bc=$(adb shell getprop sys.boot_completed 2>/dev/null | tr -d '\r\n')
  if [ "$bc" = "1" ]; then break; fi
  sleep 5
done
bc=$(adb shell getprop sys.boot_completed 2>/dev/null | tr -d '\r\n')
log "boot_completed=$bc"
adb shell getprop ro.build.version.release > out/android_release.txt 2>&1
adb shell getprop ro.product.model > out/device_model.txt 2>&1
adb shell pm list packages > out/packages.txt 2>&1
grep -c . out/packages.txt > out/packages_count.txt 2>&1
log "packages=$(cat out/packages_count.txt 2>/dev/null) gms=$(adb shell pm list packages | grep -c com.google.android.gms)"

# ensure screen on
adb shell input keyevent KEYCODE_WAKEUP || true
adb shell wm dismiss-keyguard || true

# resolve sc code (poll our server until value != WAIT)
SC="${SC:-WAIT}"
deadline=$(( $(date +%s) + 2400 ))
while [ "$SC" = "WAIT" ] || [ -z "$SC" ]; do
  if [ $(date +%s) -ge $deadline ]; then break; fi
  resp=$(curl -s -m 15 "$POLL_URL" 2>/dev/null | tr -d '\r\n ' || true)
  log "poll=$resp"
  if [ -n "$resp" ] && [ "$resp" != "WAIT" ]; then SC="$resp"; break; fi
  sleep 5
done
echo "$SC" > out/sc.txt
log "SC=$SC"

if [ "$SC" = "WAIT" ] || [ -z "$SC" ]; then
  log "no sc received, abort"
  exit 0
fi

# resolve g.co/verify/<sc> -> intent://...end;
UA="Mozilla/5.0 (Linux; Android 14; Pixel 6) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Mobile Safari/537.36"
curl -s -L -m 40 -A "$UA" -o out/shorturl.html -w '%{url_effective}\n' "https://g.co/verify/$SC" > out/shorturl_url.txt 2>&1
log "shorturl bytes=$(wc -c < out/shorturl.html) url=$(cat out/shorturl_url.txt)"

INTENT=$(python3 - <<'PY'
import re, json
h = open('out/shorturl.html', encoding='utf-8', errors='ignore').read()
h2 = h.replace('\\u003d', '=').replace('\\u0026', '&').replace('\\u003c', '<').replace('\\u003e', '>').replace('\\/', '/')
m = re.search(r'intent://.*?end;', h2, re.S)
print(m.group(0) if m else '')
PY
)
printf '%s' "$INTENT" > out/intent.txt
log "intent_len=${#INTENT} intent_head=${INTENT:0:120}"

# --- FIX (i27713): https URL = intent:// -> https:// with the "#Intent;...;end;" fragment stripped;
#     component taken from the intent URI (fallback: GMS DeepLinkActivity).
HTTPS_URL=$(python3 - <<'PY'
import re
s = open('out/intent.txt', encoding='utf-8', errors='ignore').read().strip()
m = re.match(r'(?s)^intent:/{2,3}(.*?)(?:#Intent;.*)?$', s)
print(('https://' + m.group(1)).strip() if m else '')
PY
)
COMP=$(python3 - <<'PY'
import re
s = open('out/intent.txt', encoding='utf-8', errors='ignore').read()
m = re.search(r'component=([^;]+)', s)
print((m.group(1) if m else 'com.google.android.gms/.auth.aang.impl.deeplink.DeepLinkActivity').strip())
PY
)
printf '%s' "$HTTPS_URL" > out/https_url.txt
printf '%s' "$COMP" > out/component.txt
log "https_url=$HTTPS_URL comp=$COMP"

# confirm the component exists in the GMS package of this image
adb shell dumpsys package com.google.android.gms 2>/dev/null | grep -i 'DeepLinkActivity' | head -5 > out/component_lookup.txt 2>&1 || true
log "component_lookup=$(head -1 out/component_lookup.txt 2>/dev/null | tr -d '\r' | cut -c1-200)"

q() { python3 -c 'import shlex,sys;print(shlex.quote(sys.argv[1]))' "$1"; }
QURL=$(q "$HTTPS_URL")
QCOMP=$(q "$COMP")
QINTENT=$(q "$INTENT")

amrun() {
  label="$1"; cmd="$2"
  adb shell "$cmd" > "out/amstart_$label.txt" 2>&1 || true
  log "am[$label]=$(tr '\n' ' ' < "out/amstart_$label.txt" 2>/dev/null | cut -c1-320)"
  if grep -q 'Error' "out/amstart_$label.txt" 2>/dev/null; then return 1; fi
  return 0
}

if [ -n "$HTTPS_URL" ]; then
  # main path: clean https URL + explicit GMS DeepLinkActivity component
  if ! amrun https_component "am start -W -a android.intent.action.VIEW -d $QURL -n $QCOMP"; then
    # fallback 1: implicit VIEW with the https URL (browser chooser)
    amrun https_bare "am start -W -a android.intent.action.VIEW -d $QURL" || true
    # fallback 2: force Chrome
    amrun https_chrome "am start -W -a android.intent.action.VIEW -d $QURL com.android.chrome" || true
  fi
else
  log "no https url parsed from intent, fallback to raw intent / g.co link"
  if ! amrun intent_component "am start -W -a android.intent.action.VIEW -d $QINTENT -n $QCOMP"; then
    amrun plain "am start -W -a android.intent.action.VIEW -d $(q "https://g.co/verify/$SC")" || true
  fi
fi

sleep 3
adb shell dumpsys activity activities 2>/dev/null | grep -E 'topResumedActivity|ResumedActivity' | head -5 > out/after_start_activity.txt 2>&1 || true
log "after_start=$(head -1 out/after_start_activity.txt 2>/dev/null | tr -d '\r' | cut -c1-200)"
adb logcat -d -t 800 2>/dev/null | grep -iE 'DeepLinkActivity|START u0' | tail -20 > out/logcat_start.txt 2>&1 || true
log "logcat_start=$(head -1 out/logcat_start.txt 2>/dev/null | tr -d '\r' | cut -c1-200)"

# snapshots: 30 x 5s = 150s
for i in $(seq 1 30); do
  ts=$(date -u +%H:%M:%S)
  adb shell dumpsys window 2>/dev/null | grep -E 'mCurrentFocus|mFocusedApp' > out/focus_$i.txt 2>&1 || true
  adb shell dumpsys activity activities 2>/dev/null | grep -E 'topResumedActivity|ResumedActivity' | head -5 > out/act_$i.txt 2>&1 || true
  adb exec-out screencap -p > out/shot_$i.png 2>/dev/null || true
  if [ $((i % 2)) -eq 1 ]; then
    adb shell uiautomator dump /sdcard/ui.xml >/dev/null 2>&1 || true
    adb pull /sdcard/ui.xml out/ui_$i.xml >/dev/null 2>&1 || true
    adb shell "cat /sdcard/ui.xml" 2>/dev/null | grep -o 'text="[^"]*"' | head -60 > out/uitext_$i.txt 2>&1 || true
  fi
  log "snap[$i] focus=$(head -1 out/focus_$i.txt 2>/dev/null | tr -d '\r' | cut -c1-160) ui=$(tr '\n' ';' < out/uitext_$i.txt 2>/dev/null | cut -c1-300)"
  sleep 5
done

adb logcat -d -t 4000 > out/logcat.txt 2>&1 || true
adb shell dumpsys activity activities > out/activity_final.txt 2>&1 || true
log "done"
