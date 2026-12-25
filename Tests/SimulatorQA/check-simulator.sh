#!/bin/bash
# Preflight for the Murmur simulator checklist.
set -euo pipefail

if [[ "$(uname -s)" != "Darwin" ]]; then
  echo "FAIL: this checklist requires macOS." >&2
  exit 1
fi

if ! command -v xcrun >/dev/null 2>&1; then
  echo "FAIL: xcrun is unavailable." >&2
  exit 1
fi

if ! devices="$(xcrun simctl list devices 2>&1)"; then
  echo "FAIL: xcrun simctl list devices failed." >&2
  echo "$devices" >&2
  exit 1
fi

echo "$devices"

if ! echo "$devices" | grep -q "Booted"; then
  echo "FAIL: no booted iOS Simulator." >&2
  exit 1
fi

booted="$(echo "$devices" | awk '/Booted/ { print; exit }')"
echo "PASS: booted simulator: $booted"
