#!/bin/sh
# Fails unless <app> is signed with the Hardened Runtime and the Apple events entitlement, and no other entitlement.
set -eu
app="${1:?usage: scripts/check-signature.sh <app>}"
expected='{"com.apple.security.automation.apple-events":true}'

codesign --verify --strict "$app"
if ! codesign -d --verbose=2 "$app" 2>&1 | grep -Eq '^CodeDirectory .*flags=0x[0-9a-f]+\(([^)]*,)?runtime[,)]'; then
  echo "error: $app is not signed with the Hardened Runtime" >&2
  exit 1
fi
entitlements=$(codesign -d --entitlements - --xml "$app" 2>/dev/null | plutil -convert json -o - - 2>/dev/null) || entitlements="none"
if [ "$entitlements" != "$expected" ]; then
  echo "error: $app must have exactly the entitlements $expected, found: $entitlements" >&2
  exit 1
fi
