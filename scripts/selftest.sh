#!/bin/sh
# Builds a throwaway test copy of Autoweb.app and runs the selftest suites against it.
#   scripts/selftest.sh [DIR]   every suite; SUITE=focus, profiles or extensions runs one; KEEP=1 keeps DIR.
set -eu
cd "$(dirname "$0")/.."
root=$PWD
dir=${1:-/tmp/aw-selftest-build}

cleanup() {
    if [ "${KEEP:-0}" != "1" ]; then
        /bin/rm -rf "$dir"
    fi
}
trap cleanup EXIT

app=$("$root/scripts/build.sh" --test "$dir")
/usr/bin/swiftc -O -o "$dir/selftest" "$root"/scripts/selftest/*.swift
"$dir/selftest" "$app" "$root/scripts/testpage.html" "$root/scripts/selftest/extension"
