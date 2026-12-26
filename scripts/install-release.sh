#!/usr/bin/env bash
# Install a downloaded release and verify which application actually started.
set -euo pipefail

dmg="${1:-}"
if [[ -z "$dmg" ]]; then
  cd "$(dirname "$0")/.."
  dmg="dist/RegressBar-$(cat VERSION).dmg"
fi
if [[ $# -gt 1 || ! -f "$dmg" || ! -f "$dmg.sha256" ]]; then
  echo "Usage: bash scripts/install-release.sh [path/to/RegressBar-<version>.dmg]" >&2
  echo "Keep the matching .dmg.sha256 beside the DMG." >&2
  exit 1
fi
name="$(basename "$dmg")"
if [[ ! "$name" =~ ^RegressBar-([0-9]+\.[0-9]+\.[0-9]+)\.dmg$ ]]; then
  echo "Unexpected release filename: $name" >&2
  exit 1
fi
version="${BASH_REMATCH[1]}"
expected="$(awk -v name="$name" 'NR == 1 && NF == 2 && $2 == name { print $1 }' "$dmg.sha256")"
actual="$(shasum -a 256 "$dmg" | awk '{print $1}')"
if [[ ! "$expected" =~ ^[0-9a-f]{64}$ || "$actual" != "$expected" ]]; then
  echo "Checksum mismatch for $name" >&2
  exit 1
fi

applications="$HOME/Applications"
app="$applications/RegressBar.app"
executable="$app/Contents/MacOS/RegressBar"
if [[ -e /Applications/RegressBar.app || -L /Applications/RegressBar.app || -L "$app" ]]; then
  echo "Resolve the other RegressBar installation or symlink before updating $app." >&2
  exit 1
fi
mkdir -p "$applications"
staging="$applications/.regressbar-install"
if ! mkdir "$staging"; then
  echo "Another installation may be active. Check $staging." >&2
  exit 1
fi
mount="$staging/volume"
candidate="$staging/new.app"
backup="$staging/previous.app"
mounted=false
replaced=false
success=false

app_pids() {
  ps -ww -axo pid=,comm= | awk -v path="$executable" '
    { pid=$1; sub(/^[[:space:]]*[0-9]+[[:space:]]+/, "") }
    $0 == path { print pid }
  '
}

verify_app() {
  local bundle="$1" plist="$1/Contents/Info.plist"
  [[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$plist")" == io.github.loroa123.regressbar ]] &&
    [[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$plist")" == "$version" ]] &&
    [[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$plist")" == "$version" ]] &&
    codesign --verify --strict "$bundle"
}

cleanup() {
  local result=$? pid pids preserve=false
  trap - EXIT
  set +e
  if ! "$success" && { "$replaced" || [[ -d "$backup" ]]; }; then
    pids="$(app_pids)" || preserve=true
    if ! "$preserve"; then
      for pid in $pids; do kill -TERM "$pid" 2>/dev/null; done
      for ((attempt=0; attempt<20; attempt++)); do
        pids="$(app_pids)" || { preserve=true; break; }
        [[ -z "$pids" ]] && break
        sleep 0.25
      done
      [[ -z "$pids" ]] || preserve=true
    fi
    if ! "$preserve"; then
      if [[ -d "$app" ]]; then mv "$app" "$staging/failed.app" || preserve=true; fi
      if ! "$preserve" && [[ -d "$backup" ]]; then
        if mv "$backup" "$app"; then open -a "$app"; else preserve=true; fi
      fi
    fi
    if "$preserve"; then
      echo "Could not finish rollback. Check the application and backup in $staging." >&2
    fi
  fi
  if "$mounted" && ! hdiutil detach "$mount" -quiet; then
    echo "Could not detach $mount; leaving the staging directory in place." >&2
    preserve=true
  fi
  if ! "$preserve"; then rm -rf "$staging"; fi
  if "$preserve" && [[ "$result" == 0 ]]; then result=1; fi
  exit "$result"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

mkdir "$mount"
hdiutil attach "$dmg" -readonly -nobrowse -noautoopen -mountpoint "$mount" -quiet
mounted=true
ditto "$mount/RegressBar.app" "$candidate"
if ! verify_app "$candidate"; then
  echo "The DMG does not contain a valid RegressBar $version application." >&2
  exit 1
fi

pids="$(app_pids)"
for pid in $pids; do kill -TERM "$pid" 2>/dev/null || true; done
for ((attempt=0; attempt<40; attempt++)); do
  [[ -z "$(app_pids)" ]] && break
  sleep 0.25
done
pids="$(app_pids)"
if [[ -n "$pids" ]]; then
  echo "The previous RegressBar instance is still running. Quit it and try again." >&2
  exit 1
fi
if [[ -e "$app" ]]; then mv "$app" "$backup"; fi
mv "$candidate" "$app"
replaced=true
verify_app "$app"
cmp "$mount/RegressBar.app/Contents/MacOS/RegressBar" "$executable"
open -a "$app"
for ((attempt=0; attempt<60; attempt++)); do
  pid="$(app_pids)"
  if [[ "$pid" =~ ^[0-9]+$ ]]; then
    sleep 1
    if [[ "$(app_pids)" == "$pid" ]]; then
      success=true
      echo "Running RegressBar $version (PID $pid) from $app"
      exit 0
    fi
  fi
  sleep 0.25
done
echo "Could not verify that the updated application is running from $app." >&2
exit 1
