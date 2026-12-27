#!/bin/bash
# After choosing Murmur in a host text field, fail if the keyboard extension crashed.
# Optional first argument: earliest crash-report mtime to consider, as seconds since epoch.
# Default window is the last 120 seconds.
set -euo pipefail

if [[ "$(uname -s)" != "Darwin" ]]; then
  echo "FAIL: crash reports are checked on macOS." >&2
  exit 1
fi

since="${1:-}"
if [[ -z "$since" ]]; then
  since="$(( $(date +%s) - 120 ))"
fi

report_dir="${HOME}/Library/Logs/DiagnosticReports"
newest=""
newest_mtime=0
# macOS Bash 3.2 treats an empty array as unbound under set -u.
for report in "$report_dir"/MurmurKeyboard-*.ips; do
  [[ -f "$report" ]] || continue
  mtime="$(stat -f %m "$report")"
  if [[ "$mtime" -ge "$since" && "$mtime" -ge "$newest_mtime" ]]; then
    newest="$report"
    newest_mtime="$mtime"
  fi
done

if [[ -z "$newest" ]]; then
  echo "PASS: no MurmurKeyboard crash report in the checked window."
  exit 0
fi

echo "Found crash report: $newest"
if grep -q "KeyboardViewController.viewDidLoad" "$newest" \
  && grep -q "_unconditionallyBridgeFromObjectiveC" "$newest"; then
  echo "FAIL: MurmurKeyboard crashed in viewDidLoad while bridging documentIdentifier." >&2
  exit 1
fi

echo "FAIL: MurmurKeyboard crashed. Inspect $newest" >&2
exit 1
