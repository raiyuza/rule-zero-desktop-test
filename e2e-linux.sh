#!/usr/bin/env bash
# Rule Zero desktop on Linux: end-to-end test of the AppImage's self-update (docs/plans/2026-12-09-desktop-0.3.md), the
# Linux twin of e2e-update.ps1. Runs on a fresh GitHub ubuntu runner (e2e.yml job e2e-linux) or any x64 Linux desktop where
# Rule Zero is not in use: it runs the AppImage from $E2E_WORK and uses the real ~/.config/Rule Zero (keep a copy if it matters).
#
#   E2E_REPO=owner/name E2E_FROM=0.3.94 E2E_TO=0.3.95 [E2E_MODE=Both|OnQuit|WhenReady|none]
#   [E2E_TAMPER_REPO=owner/name E2E_TAMPER_VERSION=0.3.96] [E2E_WORK=dir] [E2E_TIMEOUT=900] bash e2e-linux.sh
#
# Needs: curl, sha256sum, pgrep, a display ($DISPLAY, or Xvfb, which it starts on :99), libfuse2 for the AppImage. Ubuntu
# 24.04's AppArmor restriction on user namespaces stays as it is: the AppImage's launcher then starts the app without the
# sandbox, and the app says so (src/main/sandbox.ts).
# Per run: download vFROM's RuleZero-x86_64.AppImage (checked against SHA256SUMS.txt), start it with RZ_ENGINE=0 and
# RZ_UPDATE_REPO, and expect from the app's log: available vTO, signature ok, a delta download; then
#   WhenReady  RZ_UPDATE_INSTALL_WHEN_READY=1: the app quits by itself, the new AppImage replaces the file and starts
#   OnQuit     SIGTERM (a normal quit): the quit installs it the same way
# and after both: the file is vTO's (sha256 from the release), the new version runs ("Rule Zero desktop vTO" in the log).
# Tamper: start vTO against E2E_TAMPER_REPO (latest release vE2E_TAMPER_VERSION with a wrong .sig): "signature refused",
# the file unchanged, the app keeps running, the refused download not kept.
# Sandbox (E2E_SANDBOX=1, the default; vTO must be 0.3.96 or later): vTO logs "sandbox: on" when the launcher's probe
# (unshare -Ur true) works, and "sandbox: off (<reason>)" when it fails (forced with a failing unshare on PATH).
# Prints [PASS]/[FAIL]/[INFO] lines, writes $E2E_WORK/report.md and $E2E_WORK/desktop.log; exit 1 on any FAIL.
set -uo pipefail

REPO="${E2E_REPO:?E2E_REPO=owner/name}"
FROM="${E2E_FROM:?E2E_FROM=x.y.z}"
TO="${E2E_TO:?E2E_TO=x.y.z}"
MODE="${E2E_MODE:-Both}"
TAMPER_REPO="${E2E_TAMPER_REPO:-}"
TAMPER_VERSION="${E2E_TAMPER_VERSION:-}"
WORK="${E2E_WORK:-$PWD/e2e-linux-work}"
TIMEOUT="${E2E_TIMEOUT:-900}"
APPIMAGE_NAME="RuleZero-x86_64.AppImage"
APP="$WORK/app/$APPIMAGE_NAME"                         # where the "installed" AppImage lives; updates replace it in place
LOG="$HOME/.config/Rule Zero/logs/desktop.log"
CACHE="$HOME/.cache/rule-zero-desktop-updater"
for v in "$FROM" "$TO" ${TAMPER_VERSION:+"$TAMPER_VERSION"}; do
  [[ "$v" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "not a version: $v" >&2; exit 2; }
done
for r in "$REPO" ${TAMPER_REPO:+"$TAMPER_REPO"}; do
  [[ "$r" =~ ^[A-Za-z0-9-]+/[A-Za-z0-9._-]+$ ]] || { echo "not owner/name: $r" >&2; exit 2; }
done
mkdir -p "$WORK/app" "$WORK/dl"
: > "$WORK/report.md"
fails=0

ts() { date +%H:%M:%S; }
check() {   # check <label> <0|1 ok> <detail>
  local st=PASS; [ "$2" = 1 ] || { st=FAIL; fails=$((fails + 1)); }
  echo "$(ts) [$st] $1: $3"
  echo "- **$st** $1: \`${3//\`/\'}\`" >> "$WORK/report.md"
}
ok() { [ "$1" = 0 ] && echo 1 || echo 0; }   # a status as check's 1/0
info() { echo "$(ts) [INFO] $1: $2"; echo "- INFO $1: \`${2//\`/\'}\`" >> "$WORK/report.md"; }
section() { echo "$(ts) == $1"; printf '\n### %s\n\n' "$1" >> "$WORK/report.md"; }

asset() { printf 'https://github.com/%s/releases/download/v%s/%s' "$1" "$2" "$3"; }
fetch() { curl -fsSL --retry 3 -o "$3" "$(asset "$1" "$2" "$(basename "$3")")"; }
# sha256 of a release's AppImage, from its SHA256SUMS.txt
release_sha() {
  local d="$WORK/dl/$1-$2"; mkdir -p "$d"
  fetch "$1" "$2" "$d/SHA256SUMS.txt" || return 1
  sed -n "s/^\([0-9a-f]\{64\}\) [ *]$APPIMAGE_NAME\$/\1/p" "$d/SHA256SUMS.txt" | head -n 1
}
sha_of() { sha256sum "$1" 2>/dev/null | cut -d' ' -f1; }
main_pids() {   # the Electron main process(es) of the AppImage: its rule-zero binary without a --type= (helpers have one)
  local p
  for p in $(pgrep -f '/rule-zero( |$)' 2>/dev/null); do
    tr '\0' ' ' < "/proc/$p/cmdline" 2>/dev/null | grep -q -- '--type=' || echo "$p"
  done
}
app_running() { [ -n "$(main_pids)" ]; }
log_lines() { [ -f "$LOG" ] && tail -c +"$1" "$LOG" | tr -d '\r' || true; }
# wait_log <offset> <regex> <fail-regex or ''> <seconds>: prints the first matching line; status 0 found, 1 timed out, 2 failed
wait_log() {
  local off=$1 want=$2 bad=$3 until=$((SECONDS + $4)) l
  while [ $SECONDS -lt $until ]; do
    if [ -n "$bad" ] && l=$(log_lines "$off" | grep -E -m1 -- "$bad"); then echo "$l"; return 2; fi
    if l=$(log_lines "$off" | grep -E -m1 -- "$want"); then echo "$l"; return 0; fi
    sleep 2
  done
  return 1
}
log_end() { [ -f "$LOG" ] && echo $(( $(stat -c %s "$LOG") + 1 )) || echo 1; }
stop_app() {   # a normal quit (SIGTERM: Electron quits through app 'quit'); then wait up to 60 s for THOSE processes to end
  # (an update installed on quit relaunches the new version from the same path: a new pid, not the old one hanging)
  local p until=$((SECONDS + 60)) sent
  sent=$(main_pids)
  for p in $sent; do kill -TERM "$p" 2>/dev/null; done
  still() { for p in $sent; do [ -d "/proc/$p" ] && echo "$p"; done; }
  while [ -n "$(still)" ] && [ $SECONDS -lt $until ]; do sleep 1; done
  stopped_left=$(still | tr '\n' ' ')
  [ -z "$stopped_left" ]
}
start_app() {   # start_app <extra env...>: the AppImage in the background, its output in $WORK/app-<n>.out
  starts=$(( ${starts:-0} + 1 ))
  env RZ_ENGINE=0 "$@" "$APP" > "$WORK/app-$starts.out" 2>&1 &
}
install_from() {   # put vFROM's AppImage in place ("installing" an AppImage is having the file)
  cp "$WORK/dl/$APPIMAGE_NAME-$1" "$APP" && chmod +x "$APP"
}

# --- display ---------------------------------------------------------------------------------------------------------------
if [ -z "${DISPLAY:-}" ]; then
  Xvfb :99 -screen 0 1280x800x24 > "$WORK/xvfb.out" 2>&1 &
  export DISPLAY=:99
  sleep 2
fi

section "preflight"
if app_running; then
  check "preflight: no Rule Zero running" 0 "pids $(main_pids | tr '\n' ' ')"; exit 1
fi
check "preflight: no Rule Zero running" 1 none
info "preflight: display" "$DISPLAY; userns restricted: $(cat /proc/sys/kernel/apparmor_restrict_unprivileged_userns 2>/dev/null || echo n/a)"

section "download"
versions=("$FROM" "$TO"); [ "$MODE" = none ] && versions=("$TO")   # a tamper-only run starts from TO
for v in "${versions[@]}"; do
  f="$WORK/dl/$APPIMAGE_NAME-$v"
  want=$(release_sha "$REPO" "$v")
  if curl -fsSL --retry 3 -o "$f" "$(asset "$REPO" "$v" "$APPIMAGE_NAME")" && [ -n "$want" ] && [ "$(sha_of "$f")" = "$want" ]; then
    check "download v$v $APPIMAGE_NAME matches SHA256SUMS.txt" 1 "sha256 $want, $(stat -c %s "$f") bytes"
  else
    check "download v$v $APPIMAGE_NAME matches SHA256SUMS.txt" 0 "sha256 $(sha_of "$f") expected '${want}'"
  fi
done
TO_SHA=$(release_sha "$REPO" "$TO")
FROM_SHA=$(release_sha "$REPO" "$FROM")

if [ "$MODE" != none ]; then
section "feed"
yml="$WORK/dl/latest-linux.yml"
if curl -fsSL --retry 3 -o "$yml" "https://github.com/$REPO/releases/latest/download/latest-linux.yml"; then
  check "feed: the latest latest-linux.yml of $REPO is $TO" "$(grep -qxF "version: $TO" "$yml" && echo 1 || echo 0)" "$(grep '^version:' "$yml")"
  check "feed: it names $APPIMAGE_NAME with a blockmap (delta)" "$(grep -q "url: $APPIMAGE_NAME" "$yml" && grep -q blockMapSize "$yml" && echo 1 || echo 0)" "$(tr '\n' ' ' < "$yml" | cut -c1-200)"
else
  check "feed: latest-linux.yml of $REPO" 0 "not found"
fi
if curl -fsSL --retry 3 -o "$WORK/dl/$TO.sig" "$(asset "$REPO" "$TO" "$APPIMAGE_NAME.sig")"; then
  info "feed: .sig of v$TO" "$(cat "$WORK/dl/$TO.sig")"
else
  check "feed: v$TO has $APPIMAGE_NAME.sig" 0 "not found"
fi
fi

# --- one update run ---------------------------------------------------------------------------------------------------------
update_run() {   # update_run OnQuit|WhenReady
  local m=$1 L="update $1" off line rc t0
  section "$L"
  install_from "$FROM" && rm -rf "$CACHE"
  check "$L: installed v$FROM" "$([ "$(sha_of "$APP")" = "$FROM_SHA" ] && echo 1 || echo 0)" "$APP"
  off=$(log_end); t0=$SECONDS
  if [ "$m" = WhenReady ]; then start_app RZ_UPDATE_REPO="$REPO" RZ_UPDATE_INSTALL_WHEN_READY=1; else start_app RZ_UPDATE_REPO="$REPO"; fi
  line=$(wait_log "$off" "Rule Zero desktop $FROM " '' 120); check "$L: v$FROM starts" "$(ok $?)" "${line:-not seen (see app-$starts.out: $(tail -c 300 "$WORK/app-$starts.out" | tr '\n' ' '))}"
  line=$(wait_log "$off" "update: on, " "update: off, " 120); check "$L: self-update is on" "$(ok $?)" "${line:-not seen}"
  line=$(wait_log "$off" "update: available $TO " "update: (error|check failed)" "$TIMEOUT"); check "$L: available v$TO" "$(ok $?)" "${line:-not seen}"
  line=$(wait_log "$off" "update: signature ok for $APPIMAGE_NAME $TO" "update: (signature refused|signature check failed|error)" "$TIMEOUT"); rc=$?
  check "$L: our signature check passes ($((SECONDS - t0)) s)" "$(ok $rc)" "${line:-not seen}"
  line=$(wait_log "$off" "update: downloaded $TO " '' 30)
  check "$L: downloaded as a delta" "$(grep -q '(delta' <<< "$line" && echo 1 || echo 0)" "${line:-not seen}; $(log_lines "$off" | grep -E -m1 'Cannot download differentially' || true)"
  if [ "$m" = OnQuit ]; then
    stop_app; check "$L: the app quits on SIGTERM within 60 s" "$(ok $?)" "${stopped_left:+still running: $stopped_left}"
  fi
  line=$(wait_log "$off" "update: (test hook RZ_UPDATE_INSTALL_WHEN_READY: installing now|installing $TO)" '' 120)
  check "$L: it installs" "$(ok $?)" "${line:-not seen}"
  line=$(wait_log "$off" "Rule Zero desktop $TO " '' 180)
  check "$L: v$TO starts again by itself" "$(ok $?)" "${line:-not seen within 180 s}"
  check "$L: the AppImage is v$TO's, at the same path" "$([ "$(sha_of "$APP")" = "$TO_SHA" ] && echo 1 || echo 0)" "sha256 $(sha_of "$APP") expected $TO_SHA"
  check "$L: no other AppImage left next to it" "$([ "$(ls "$WORK/app" | wc -l)" = 1 ] && echo 1 || echo 0)" "$(ls "$WORK/app" | tr '\n' ' ')"
  sleep 5; stop_app; check "$L: the new version quits within 60 s" "$(ok $?)" "${stopped_left:+still running: $stopped_left}"
}

case "$MODE" in
  Both) update_run OnQuit; update_run WhenReady ;;
  OnQuit|WhenReady) update_run "$MODE" ;;
  none) ;;
  *) echo "E2E_MODE must be Both, OnQuit, WhenReady or none" >&2; exit 2 ;;
esac

# --- sandbox ----------------------------------------------------------------------------------------------------------------
# The AppImage's launcher (AppRun) decides: it adds --no-sandbox only when `unshare -Ur true` fails (Ubuntu 24.04's AppArmor
# restriction where it is enforced). So the app must say what that probe says here; and with a failing unshare first on
# PATH (the launcher's own fallback, as on a blocking Ubuntu desktop) it must say "off" with the reason.
RESTRICT=/proc/sys/kernel/apparmor_restrict_unprivileged_userns
sandbox_start() {   # sandbox_start <label> <expected regex> [PATH]: start vTO, check its sandbox line, quit it
  local off line
  off=$(log_end); start_app RZ_UPDATE_REPO="$REPO" PATH="${3:-$PATH}"
  line=$(wait_log "$off" "Rule Zero desktop $TO " '' 120); check "$1: v$TO starts" "$(ok $?)" "${line:-not seen (see app-$starts.out)}"
  line=$(wait_log "$off" "sandbox: (on|off)" '' 30)
  check "$1: the app says $2" "$(grep -qE -- "$2" <<< "$line" && echo 1 || echo 0)" "${line:-no sandbox line}"
  stop_app; check "$1: it quits within 60 s" "$(ok $?)" "${stopped_left:+still running: $stopped_left}"
}
if [ "${E2E_SANDBOX:-1}" = 1 ]; then
  section "sandbox"
  install_from "$TO" && rm -rf "$CACHE"
  restricted=$(cat "$RESTRICT" 2>/dev/null || echo n/a)
  if unshare -Ur true 2>/dev/null; then probe=works; else probe=fails; fi
  info "sandbox: this system" "apparmor_restrict_unprivileged_userns=$restricted; unshare -Ur true $probe"
  if [ "$probe" = works ]; then
    sandbox_start "sandbox as the launcher finds it" "sandbox: on$"
  else
    sandbox_start "sandbox as the launcher finds it" "sandbox: off \\("
  fi
  fake="$WORK/no-userns"; mkdir -p "$fake"; printf '#!/bin/sh\nexit 1\n' > "$fake/unshare"; chmod +x "$fake/unshare"
  if [ "$restricted" = 1 ]; then want="sandbox: off \\(Ubuntu's AppArmor restricts"; else want="sandbox: off \\("; fi
  sandbox_start "sandbox where user namespaces fail" "$want" "$fake:$PATH"
fi

# --- tamper -----------------------------------------------------------------------------------------------------------------
if [ -n "$TAMPER_REPO" ] && [ -n "$TAMPER_VERSION" ]; then
  section "tamper"
  L=tamper
  install_from "$TO" && rm -rf "$CACHE"
  off=$(log_end)
  start_app RZ_UPDATE_REPO="$TAMPER_REPO" RZ_UPDATE_INSTALL_WHEN_READY=1
  line=$(wait_log "$off" "update: available $TAMPER_VERSION " '' "$TIMEOUT"); check "$L: available v$TAMPER_VERSION" "$(ok $?)" "${line:-not seen}"
  line=$(wait_log "$off" "update: signature refused" "update: signature ok" "$TIMEOUT"); rc=$?
  check "$L: our check refuses it" "$(ok $rc)" "$([ $rc = 2 ] && echo "ACCEPTED: ")${line:-not seen}"
  sleep 20
  check "$L: the app keeps running" "$(app_running && echo 1 || echo 0)" "$(main_pids | tr '\n' ' ')"
  check "$L: the AppImage is unchanged (v$TO)" "$([ "$(sha_of "$APP")" = "$TO_SHA" ] && echo 1 || echo 0)" "sha256 $(sha_of "$APP")"
  check "$L: the refused download is not kept" "$(compgen -G "$CACHE/pending/*.AppImage" > /dev/null && echo 0 || echo 1)" "$(ls "$CACHE/pending" 2>/dev/null | tr '\n' ' ')"
  stop_app; check "$L: the app quits within 60 s, nothing installed" "$([ $? = 0 ] && [ "$(sha_of "$APP")" = "$TO_SHA" ] && echo 1 || echo 0)" "sha256 $(sha_of "$APP")"
fi

cp "$LOG" "$WORK/desktop.log" 2>/dev/null || true
section "result"
echo "$(ts) $fails failed"
printf '\n**%s failed**\n' "$fails" >> "$WORK/report.md"
[ "$fails" = 0 ]
