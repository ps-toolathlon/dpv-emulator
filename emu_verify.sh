#!/usr/bin/env bash
# emu_verify.sh — GitHub Actions (ubuntu-latest), Android emulator booted.
# v4 (i28149): v3 + на DPV-странице consent жмём «Send SMS» (тап по тексту),
#              снимаем что появилось (SMS-композер: номер/текст), пробуем «Send».
# v3 (i28086): обход Chrome FirstRun (--disable-fre + тап «Use without an account»),
#              дамп resolver'а активностей для https-URL + скриншоты/uiautomator-текст.
set -u

mkdir -p out
log() {
  echo "$(date -u +%H:%M:%S) $*" | tee -a out/emu.log
  if [ -n "${LOG_URL:-}" ]; then
    curl -s -m 10 -X POST --data-binary "$(date -u +%H:%M:%S) $*" "$LOG_URL" >/dev/null 2>&1 || true
  fi
}

log "start v3, SC=${SC:-} POLL_URL=${POLL_URL:-}"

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
adb shell pm list packages 2>/dev/null | grep -iE 'chrome|gms|gsf|vending' > out/pkgs_google.txt 2>&1 || true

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
import re
h = open('out/shorturl.html', encoding='utf-8', errors='ignore').read()
h2 = h.replace('\\u003d', '=').replace('\\u0026', '&').replace('\\u003c', '<').replace('\\u003e', '>').replace('\\/', '/')
m = re.search(r'intent://.*?end;', h2, re.S)
print(m.group(0) if m else '')
PY
)
printf '%s' "$INTENT" > out/intent.txt
log "intent_len=${#INTENT} intent_head=${INTENT:0:120}"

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

q() { python3 -c 'import shlex,sys;print(shlex.quote(sys.argv[1]))' "$1"; }

# ---------- discovery: кто в этом образе обрабатывает https-URL ----------
if [ -n "$HTTPS_URL" ]; then
  QURL=$(q "$HTTPS_URL")
  adb shell "cmd package query-activities --components -a android.intent.action.VIEW -d $QURL" > out/query_activities_components.txt 2>&1 || true
  adb shell "cmd package query-activities -a android.intent.action.VIEW -d $QURL" > out/query_activities.txt 2>&1 || true
  adb shell "cmd package resolve-activity --brief -a android.intent.action.VIEW -d $QURL" > out/resolve_activity.txt 2>&1 || true
  adb shell "cmd package query-activities --components -a android.intent.action.VIEW -c android.intent.category.BROWSABLE -d https://accounts.google.com/" > out/query_activities_google.txt 2>&1 || true
  adb shell dumpsys package com.google.android.gms > out/dumpsys_gms.txt 2>&1 || true
  grep -iE 'deeplink|aang|auth' out/dumpsys_gms.txt | head -100 > out/dumpsys_gms_auth.txt 2>&1 || true
  adb shell dumpsys package com.android.chrome 2>/dev/null | grep -iE 'versionName' | head -3 > out/chrome_version.txt 2>&1 || true
  log "query_act_components=$(tr '\n' '|' < out/query_activities_components.txt | cut -c1-600)"
  log "resolve_act=$(tr '\n' ' ' < out/resolve_activity.txt | cut -c1-300)"
  log "query_google=$(tr '\n' '|' < out/query_activities_google.txt | cut -c1-400)"
  log "gms_auth=$(tr '\n' '|' < out/dumpsys_gms_auth.txt | cut -c1-500)"
fi

focus_now() { adb shell dumpsys window 2>/dev/null | grep -E 'mCurrentFocus|mFocusedApp' | head -2 | tr -d '\r' | tr '\n' ' '; }

ui_texts() { # $1 tag
  adb shell uiautomator dump /sdcard/ui.xml >/dev/null 2>&1 || true
  adb shell cat /sdcard/ui.xml > "out/ui_$1.xml" 2>/dev/null || true
  grep -o 'text="[^"]*"' "out/ui_$1.xml" 2>/dev/null | sed 's/^text="//; s/"$//' | grep -v '^$' | head -60 > "out/uitext_$1.txt" || true
}

tap_text() { # $1 exact text
  adb shell uiautomator dump /sdcard/ui.xml >/dev/null 2>&1 || true
  adb shell cat /sdcard/ui.xml > out/ui_tap.xml 2>/dev/null || true
  coords=$(python3 - "$1" <<'PY'
import re, sys
needle = sys.argv[1]
s = open('out/ui_tap.xml', encoding='utf-8', errors='ignore').read()
for m in re.finditer(r'<node[^>]*?>', s):
    tag = m.group(0)
    tm = re.search(r'text="([^"]*)"', tag)
    if tm and tm.group(1) == needle:
        b = re.search(r'bounds="\[(\d+),(\d+)\]\[(\d+),(\d+)\]"', tag)
        if b:
            x1, y1, x2, y2 = map(int, b.groups())
            print((x1+x2)//2, (y1+y2)//2)
            break
PY
)
  if [ -n "$coords" ]; then
    adb shell input tap $coords
    log "TAP '$1' at $coords"
    return 0
  fi
  return 1
}

open_url() {
  adb shell "am start -W -a android.intent.action.VIEW -d $QURL -p com.android.chrome" > out/amstart_chrome.txt 2>&1 || true
  log "am[chrome]=$(tr '\n' ' ' < out/amstart_chrome.txt | cut -c1-300)"
}

if [ -n "$HTTPS_URL" ]; then
  # ---------- обход FirstRun Chrome: command-line флаги + debug-app ----------
  adb shell "echo 'chrome --disable-fre --no-default-browser-check --no-first-run' > /data/local/tmp/chrome-command-line" || true
  adb shell chmod 644 /data/local/tmp/chrome-command-line || true
  adb shell am set-debug-app --persistent com.android.chrome || true
  adb shell am force-stop com.android.chrome || true
  sleep 1
  log "chrome_cl=$(adb shell cat /data/local/tmp/chrome-command-line 2>/dev/null | tr -d '\r' | cut -c1-160)"

  open_url
  sleep 6
  log "focus_0=$(focus_now | cut -c1-200)"
  ui_texts 0
  log "ui_0=$(tr '\n' ';' < out/uitext_0.txt | cut -c1-300)"

  # тапаем кнопки FirstRun/sync по очереди (не больше 4 итераций)
  for k in 1 2 3 4; do
    tapped=0
    for label in "Use without an account" "No, thanks" "No thanks" "Skip" "Got it"; do
      if tap_text "$label"; then tapped=1; sleep 4; break; fi
    done
    if [ $tapped -eq 0 ]; then break; fi
    log "focus_k$k=$(focus_now | cut -c1-200)"
    ui_texts "$k"
    log "ui_k$k=$(tr '\n' ';' < out/uitext_$k.txt | cut -c1-300)"
  done

  # после FRE — повторно отдаём URL
  open_url
  sleep 6
  log "focus_after_reopen=$(focus_now | cut -c1-200)"
fi

# ---------- DPV consent: ждём «Send SMS» и жмём ----------
send_tapped=0
for w in 1 2 3 4 5 6 7 8 9 10 11 12; do
  ui_texts "pre$w"
  if grep -qx 'Send SMS' out/uitext_pre$w.txt 2>/dev/null; then
    log "consent_ui=$(tr '\n' ';' < out/uitext_pre$w.txt | cut -c1-400)"
    if tap_text "Send SMS"; then
      send_tapped=1
      log "tapped_send_sms=1"
      break
    fi
  fi
  sleep 3
done
if [ $send_tapped -eq 0 ]; then
  log "tapped_send_sms=0 ui=$(tr '\n' ';' < out/uitext_pre12.txt 2>/dev/null | cut -c1-400)"
fi
sleep 5
adb shell dumpsys window 2>/dev/null | grep -E 'mCurrentFocus|mFocusedApp' | head -2 | tr -d '\r' | tr '\n' ' ' > out/focus_after_sms.txt 2>&1 || true
log "focus_after_sms=$(cat out/focus_after_sms.txt 2>/dev/null | cut -c1-200)"
ui_texts after_sms
log "ui_after_sms=$(tr '\n' ';' < out/uitext_after_sms.txt 2>/dev/null | cut -c1-400)"
adb exec-out screencap -p > out/shot_after_sms.png 2>/dev/null || true
adb shell dumpsys activity activities > out/activity_after_sms.txt 2>&1 || true

# ---------- snapshots: 24 x 5 c ----------
sms_sent=0
for i in $(seq 1 24); do
  ts=$(date -u +%H:%M:%S)
  adb shell dumpsys window 2>/dev/null | grep -E 'mCurrentFocus|mFocusedApp' > out/focus_s$i.txt 2>&1 || true
  adb exec-out screencap -p > out/shot_s$i.png 2>/dev/null || true
  ui_texts "s$i"
  # если открылся SMS-композер — пробуем отправить кнопкой Send (один раз)
  if [ $sms_sent -eq 0 ]; then
    if grep -qx 'Send' out/uitext_s$i.txt 2>/dev/null || grep -qx 'Send message' out/uitext_s$i.txt 2>/dev/null; then
      if tap_text 'Send'; then sms_sent=1; log "tapped_sms_send=1 at s$i"; sleep 4; fi
    fi
  fi
  log "snap[$i] ts=$ts focus=$(head -1 out/focus_s$i.txt 2>/dev/null | tr -d '\r' | cut -c1-140) ui=$(tr '\n' ';' < out/uitext_s$i.txt 2>/dev/null | cut -c1-400)"
  sleep 5
done

for i in $(seq 1 24); do
  ts=$(date -u +%H:%M:%S)
  adb shell dumpsys window 2>/dev/null | grep -E 'mCurrentFocus|mFocusedApp' > out/focus_s$i.txt 2>&1 || true
  adb exec-out screencap -p > out/shot_s$i.png 2>/dev/null || true
  if [ $((i % 2)) -eq 1 ]; then
    ui_texts "s$i"
  fi
  log "snap[$i] ts=$ts focus=$(head -1 out/focus_s$i.txt 2>/dev/null | tr -d '\r' | cut -c1-140) ui=$(tr '\n' ';' < out/uitext_s$i.txt 2>/dev/null | cut -c1-260)"
  sleep 5
done

adb logcat -d -t 4000 > out/logcat.txt 2>&1 || true
adb shell dumpsys activity activities > out/activity_final.txt 2>&1 || true
ui_texts final
log "done"
