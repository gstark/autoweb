#!/bin/sh
# Builds a throwaway test copy of Autoweb.app and runs the selftest suites against it.
#   scripts/selftest.sh [DIR]   every suite; SUITE=focus, profiles, extensions or playwright runs one; KEEP=1 keeps DIR.
set -eu
cd "$(dirname "$0")/.."
root=$PWD
dir=${1:-/tmp/aw-selftest-build}

suite=${SUITE:-}
if [ -z "$suite" ] || [ "$suite" = "playwright" ]; then
    node_bin=$(command -v node || true)
    if [ -z "$node_bin" ]; then
        echo "selftest: node not found on PATH (required for the playwright suite)" >&2
        exit 2
    fi
    if [ ! -d "$root/scripts/playwright/node_modules" ]; then
        npm ci --prefix "$root/scripts/playwright"
    fi
    export AUTOWEB_SELFTEST_NODE="$node_bin"
    export AUTOWEB_SELFTEST_PW_SCRIPT="$root/scripts/playwright/cdp-check.mjs"
fi

cleanup() {
    if [ "${KEEP:-0}" != "1" ]; then
        /bin/rm -rf "$dir"
    fi
}
trap cleanup EXIT

app=$("$root/scripts/build.sh" --test "$dir")
/usr/bin/swiftc -O -o "$dir/selftest" "$root"/scripts/selftest/*.swift
"$dir/selftest" "$app" "$root/scripts/testpage.html" "$root/scripts/selftest/extension"
