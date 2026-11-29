#!/usr/bin/env bash
set -euo pipefail

output="$SCRIPT_OUTPUT_FILE_0"
if [[ "$CONFIGURATION" != Debug && "${MERGETETHER_BUILD_TIME_CONDITION:-}" != MERGETETHER_BUILD_TIME ]]; then
    rm -f -- "$output"
    exit 0
fi

mkdir -p "$(dirname "$output")"
temporary="$(mktemp "$output.XXXXXX")"
trap 'rm -f -- "$temporary"' EXIT

{
    printf '%s\n' '<?xml version="1.0" encoding="UTF-8"?>' \
        '<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">' \
        '<plist version="1.0">' '<dict>'
    built_at="$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
    printf '    <key>builtAt</key>\n    <date>%s</date>\n' "$built_at"
    printf '%s\n' '</dict>' '</plist>'
} > "$temporary"
chmod 644 "$temporary"
mv -f -- "$temporary" "$output"
