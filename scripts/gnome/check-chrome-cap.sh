#!/usr/bin/env bash
# check-chrome-cap — re-apply the Chrome memory cap if an update (or a newly installed web app) un-did it,
# and verify that Chrome's RUNNING cgroups really carry MemoryHigh/MemoryMax. Chrome 150 moves its main process
# out of chrome.slice into app-com.google.Chrome-<pid>.scope and GNOME keeps the rest in
# app-gnome-google\x2dchrome-<pid>.scope (both under app.slice), so the cap is applied with user-unit drop-ins
# on those scope-name prefixes (written by apply-chrome-cap) and re-checked here against the live cgroups.
# Run by chrome-cap-check.timer / .path (user units installed by apply-chrome-cap). Safe to run by hand.
# Exit 0 always; output goes to the journal:  journalctl --user -u chrome-cap-check
set -uo pipefail
APPS="$HOME/.local/share/applications"; WRAP="$HOME/bin/chrome-capped"
ROOT_FILE="$HOME/.config/chrome-cap/root"; UNITDIR="$HOME/.config/systemd/user"; SLICE="$UNITDIR/chrome.slice"
[[ -r $ROOT_FILE ]] || { echo "no $ROOT_FILE; run bin/apply-chrome-cap first"; exit 0; }
ROOT="$(cat "$ROOT_FILE")"
bad=()
[[ -x $WRAP ]] || bad+=("wrapper missing")
[[ -e $SLICE ]] || bad+=("chrome.slice missing")
for f in "$APPS"/chrome-*.desktop "$APPS"/google-chrome.desktop "$APPS"/com.google.Chrome.desktop; do
  [[ -e $f ]] || continue
  grep -q '^Exec=.*/opt/google/chrome/google-chrome\|^Exec=/usr/bin/google-chrome' "$f" && bad+=("$(basename "$f") bypasses the cap")
done
# system launcher present but no user override (Chrome package reinstalled)?
for n in google-chrome com.google.Chrome; do
  [[ -e /usr/share/applications/$n.desktop && ! -e $APPS/$n.desktop ]] && bad+=("$n.desktop override missing")
done
# scope drop-ins (same prefixes apply-chrome-cap writes)
prefixes=('app-com.google.Chrome-')
for id in google-chrome com.google.Chrome; do prefixes+=("app-gnome-$(systemd-escape "$id")-"); done
for f in "$APPS"/chrome-*.desktop; do [[ -e $f ]] && prefixes+=("app-gnome-$(systemd-escape "$(basename "$f" .desktop)")-"); done
for p in "${prefixes[@]}"; do
  [[ -s $UNITDIR/$p.scope.d/10-chrome-cap.conf ]] || bad+=("drop-in missing: $p.scope.d")
done
high=5G; max=6G
[[ -r $SLICE ]] && { h=$(sed -n 's/^MemoryHigh=//p' "$SLICE"); m=$(sed -n 's/^MemoryMax=//p' "$SLICE"); high=${h:-$high}; max=${m:-$max}; }
if ((${#bad[@]})); then
  printf 'chrome cap damaged: %s\n' "${bad[*]}"
  "$ROOT/bin/apply-chrome-cap" --high "$high" --max "$max" && echo "re-applied (high=$high max=$max)"
  command -v notify-send >/dev/null && notify-send "Chrome cap re-applied" "An update had reset the Chrome launchers: ${bad[*]}" || true
fi
# Runtime check: every scope that holds a Chrome process must have a finite MemoryHigh and MemoryMax
# (or live in chrome.slice). An uncapped live scope is fixed with set-property; no process is touched.
declare -A seen=(); fixed=(); ok=0
for pid in $(pgrep -f '^/opt/google/chrome/chrome' 2>/dev/null); do
  unit="$(sed -n 's#^0::.*/##p' "/proc/$pid/cgroup" 2>/dev/null)"
  [[ -n $unit && $unit == *.scope && -z ${seen[$unit]:-} ]] || continue
  seen[$unit]=1
  props="$(systemctl --user show "$unit" -p Slice -p MemoryHigh -p MemoryMax 2>/dev/null)"
  [[ $props == *Slice=chrome.slice* ]] && { ok=$((ok+1)); continue; }
  if [[ $props == *MemoryHigh=infinity* || $props == *MemoryMax=infinity* ]]; then
    if systemctl --user set-property "$unit" MemoryHigh="$high" MemoryMax="$max" 2>/dev/null; then fixed+=("$unit"); else echo "could not cap live scope $unit"; fi
  else ok=$((ok+1)); fi
done
if ((${#fixed[@]})); then
  echo "live Chrome scope(s) were uncapped; set MemoryHigh=$high MemoryMax=$max on: ${fixed[*]}"
  command -v notify-send >/dev/null && notify-send "Chrome cap applied to running Chrome" "Uncapped scope(s): ${fixed[*]}" || true
fi
if ((${#bad[@]}==0 && ${#fixed[@]}==0)); then echo "chrome cap intact (launchers + scope drop-ins ok; ${#seen[@]} live Chrome scope(s) checked, $ok capped)"; fi
exit 0

