#!/bin/sh
# Builds a throwaway test copy of Autoweb.app and the selftest runner (SwiftPM product `selftest`), then runs the
# selftest suites against the app.
#   scripts/selftest.sh [DIR]   DIR holds the test app (default: a new /tmp/aw-selftest-build.XXXXXX, so concurrent
#                               runs never share a build); KEEP=1 keeps DIR and each suite's temporary root.
#   SUITE=<name>                runs one suite; `selftest --list` names them.
# Suites that need Playwright get node and scripts/playwright/node_modules (npm ci on first use).
set -eu
cd "$(dirname "$0")/.."
root=$PWD
dir=${1:-$(/usr/bin/mktemp -d /tmp/aw-selftest-build.XXXXXX)}
suite=${SUITE:-}

cleanup() {
    if [ "${KEEP:-0}" != "1" ]; then
        /bin/rm -rf "$dir"
    fi
}
trap cleanup EXIT

CC=/usr/bin/clang /usr/bin/swift build --manifest-cache none --product selftest >&2
bin_dir=$(CC=/usr/bin/clang /usr/bin/swift build --manifest-cache none --product selftest --show-bin-path)
selftest_bin="$bin_dir/selftest"

# Exit 0: the suite (or the full run) needs Playwright. 1: it does not. 2: no such suite.
needs=0
"$selftest_bin" --needs-playwright "$suite" || needs=$?
case $needs in
0)
    node_bin=$(command -v node || true)
    if [ -z "$node_bin" ]; then
        echo "selftest: node not found on PATH (required for the Playwright suites)" >&2
        exit 2
    fi
    if [ ! -d "$root/scripts/playwright/node_modules" ]; then
        npm ci --prefix "$root/scripts/playwright" >&2
    fi
    export AUTOWEB_SELFTEST_NODE="$node_bin"
    export AUTOWEB_SELFTEST_PW_SCRIPT="$root/scripts/playwright/cdp-check.mjs"
    ;;
1) ;;
*) exit 2 ;;
esac

app=$("$root/scripts/build.sh" --test "$dir")
"$selftest_bin" "$app" "$root/scripts/testpage.html" "$root/scripts/selftest/extension"
