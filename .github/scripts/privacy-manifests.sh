#!/usr/bin/env bash
set -euo pipefail
export LC_ALL=C

# Required-reason APIs: a target that calls one carries a privacy manifest naming the category and only reasons Apple
# lists for it. Run from anywhere; it reads the package this script is in.
root="$(cd "$(dirname "$0")/../.." && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
failures=0
fail() { echo "$1" >&2; failures=$((failures + 1)); }

# category; reasons; what a call looks like.
categories=(
  'NSPrivacyAccessedAPICategoryUserDefaults;CA92.1 1C8F.1 C56D.1 AC6B.1;\bUserDefaults\b'
  'NSPrivacyAccessedAPICategoryFileTimestamp;DDA9.1 C617.1 3B52.1 0A2A.1;attributesOfItem|(creation|contentModification|contentAccess|attributeModification)DateKey|fileModificationDate|\b(f|l)?stat\(|getattrlist'
  'NSPrivacyAccessedAPICategorySystemBootTime;35F9.1 8FFB.1 3D61.1;systemUptime|mach_absolute_time'
  'NSPrivacyAccessedAPICategoryDiskSpace;85F4.1 E174.1 7D9E.1 B728.1;volume(Available|Total)Capacity|systemFreeSize|\bsystemSize\b|\bf?statv?fs\('
  'NSPrivacyAccessedAPICategoryActiveKeyboards;3EC4.1 54BD.1;activeInputModes'
)
command -v python3 > /dev/null || { echo "error: python3 is needed to read the privacy manifests" >&2; exit 1; }
# Prints one problem per line for a manifest, category and the category's known reasons; nothing when it is right.
manifest_problems() {
  python3 -I -c 'import plistlib, sys
path, category, known = sys.argv[1], sys.argv[2], set(sys.argv[3].split())
try:
    with open(path, "rb") as f: manifest = plistlib.load(f)
except FileNotFoundError:
    print("no PrivacyInfo.xcprivacy"); sys.exit()
except Exception as error:
    print(f"PrivacyInfo.xcprivacy cannot be read: {error}"); sys.exit()
given = [r for e in manifest.get("NSPrivacyAccessedAPITypes", []) if e.get("NSPrivacyAccessedAPIType") == category
         for r in e.get("NSPrivacyAccessedAPITypeReasons", [])]
if not given: print(f"no reason for {category}")
for reason in given:
    if reason not in known: print(f"{reason!r} is not a reason Apple lists for {category}")' "$@"
}
for sources in "$root"/Sources/* "$root"/Engine/*/Sources; do
  [ -d "$sources" ] || continue
  target="$sources"; [[ "$sources" == */Sources ]] && target="$(dirname "$sources")"
  manifest="$target/PrivacyInfo.xcprivacy"
  for entry in "${categories[@]}"; do
    IFS=';' read -r category known pattern <<< "$entry"
    uses="$(grep -rnE --include='*.swift' "$pattern" "$sources" | grep -vE '^[^:]+:[0-9]+:[[:space:]]*//' || true)"
    [ -n "$uses" ] || continue
    at="$(head -1 <<< "${uses#"$root"/}" | cut -d: -f1-2)"
    manifest_problems "$manifest" "$category" "$known" > "$work/hits"
    while read -r problem; do fail "privacy manifest: ${target#"$root"/} calls a $category API at $at; $problem"; done < "$work/hits"
  done
done

if [ "$failures" -gt 0 ]; then
  echo "error: $failures privacy manifest problem(s)" >&2
  exit 1
fi
echo "every target that calls a required-reason API names a reason for it"
