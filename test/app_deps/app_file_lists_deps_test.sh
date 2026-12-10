#!/usr/bin/env bash
# Usage: app_file_lists_deps_test.sh APP_FILE APP... where each APP must be
# in the applications list, or must not be if it starts with "!".
set -euo pipefail

app_file="$1"
shift
cat "$app_file"
applications=$(tr -d '\n' < "$app_file" | grep -o '{applications, *\[[^]]*\]}')
echo "$applications"
for app in "$@"; do
    if [[ "$app" == !* ]]; then
        if grep -Eq "[[ ,]${app#!}[],]" <<< "$applications"; then
            echo "FAIL: ${app#!} is in the applications list" >&2
            exit 1
        fi
    elif ! grep -Eq "[[ ,]$app[],]" <<< "$applications"; then
        echo "FAIL: $app is not in the applications list" >&2
        exit 1
    fi
done
