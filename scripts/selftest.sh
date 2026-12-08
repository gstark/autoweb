#!/bin/sh
# Builds a throwaway test copy of Autoweb.app and runs the background-input selftest against it.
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
/usr/bin/swift "$root/scripts/selftest.swift" "$app" "$root/scripts/testpage.html"
