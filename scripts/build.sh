#!/bin/sh
# Builds build/Autoweb.app: the Swift host, the autoweb CLI, the CEF framework, and the four CEF helper apps, signed
# inside out with Hardened Runtime entitlements by default.
# --test [DIR] builds a throwaway copy in DIR (default /tmp/awtest) with the bundle id com.gstark.autoweb.test,
# signs it ad hoc by default, and prints only the app path to stdout. Run it with AUTOWEB_ROOT set; a test build
# refuses the default root.
#   APP=$(scripts/build.sh --test /tmp/aw-x) && open -g -n --env AUTOWEB_ROOT=/tmp/aw-x/root "$APP"
# CONFIG=debug builds the Swift code without optimization into build/debug/Autoweb.app. The default is release.
set -eu

usage() {
    cat >&2 <<'EOF'
usage: scripts/build.sh [--test [DIR]] [--sign <identity|none>] [--runtime | --no-runtime] [--timestamp]

Options:
  --test [DIR]            Build an isolated test copy in DIR (default /tmp/awtest) with bundle id
                          com.gstark.autoweb.test and print only the app path to stdout.
  --sign <identity|none>  Signing identity (SHA-1, name, "-" for ad-hoc, or "none" to skip signing).
                          Overrides AUTOWEB_SIGN and the --test default of "-".
  --runtime               Enable Hardened Runtime and entitlements (default).
  --no-runtime            Disable Hardened Runtime and entitlements when signing.
  --timestamp             Include a secure timestamp when signing with a non-ad-hoc identity.
  -h, --help              Show this help message.
EOF
}

test=false
test_dir=
sign_arg=
sign_set=false
hardened_runtime=true
timestamp=false

while [ $# -gt 0 ]; do
    case "$1" in
        --test)
            test=true
            if [ $# -ge 2 ]; then
                case "$2" in
                    -*) test_dir=/tmp/awtest; shift ;;
                    *)  test_dir=$2; shift 2 ;;
                esac
            else
                test_dir=/tmp/awtest
                shift
            fi
            ;;
        --test=*)
            test=true
            test_dir=${1#--test=}
            if [ -z "$test_dir" ]; then
                echo "build: --test= requires a directory" >&2
                usage
                exit 2
            fi
            shift
            ;;
        --sign)
            if [ $# -lt 2 ] || [ -z "$2" ]; then
                echo "build: --sign requires an argument" >&2
                usage
                exit 2
            fi
            sign_arg=$2
            sign_set=true
            shift 2
            ;;
        --sign=*)
            sign_arg=${1#--sign=}
            if [ -z "$sign_arg" ]; then
                echo "build: --sign= requires an argument" >&2
                usage
                exit 2
            fi
            sign_set=true
            shift
            ;;
        --runtime)
            hardened_runtime=true
            shift
            ;;
        --no-runtime)
            hardened_runtime=false
            shift
            ;;
        --timestamp)
            timestamp=true
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        -*)
            echo "build: unknown option: $1" >&2
            usage
            exit 2
            ;;
        *)
            echo "build: unexpected argument: $1" >&2
            usage
            exit 2
            ;;
    esac
done

cd "$(dirname "$0")/.."
export CC=/usr/bin/clang

if [ ! -f "$PWD/VERSION" ]; then
    echo "build: VERSION file is missing at $PWD/VERSION" >&2
    exit 1
fi
version=$(/usr/bin/tr -d ' \t\r\n' < "$PWD/VERSION")
if [ -z "$version" ]; then
    echo "build: VERSION file is empty" >&2
    exit 1
fi

config=${CONFIG:-release}
case $config in
    release) app=build/Autoweb.app ;;
    debug) app=build/debug/Autoweb.app ;;
    *) echo "build: CONFIG must be debug or release, not $config" >&2; exit 2 ;;
esac
if $test; then
    app=$test_dir/Autoweb.app
fi
case $app in /*) ;; *) app=$PWD/$app ;; esac

if [ ! -e .cef ]; then
    echo "build: .cef is missing; run scripts/fetch-cef.sh first" >&2
    exit 1
fi

if $sign_set; then
    identity=$sign_arg
elif $test; then
    identity=-
elif [ -n "${AUTOWEB_SIGN:-}" ]; then
    identity=$AUTOWEB_SIGN
else
    # The keychain lists revoked certificates too; CSSMERR marks them. A revoked and a valid certificate can share a
    # name, which codesign rejects as ambiguous, so pick the valid one by its SHA-1 hash.
    identity=$(/usr/bin/security find-identity -v -p codesigning | /usr/bin/grep -v CSSMERR \
        | /usr/bin/sed -n 's/^ *[0-9]*) \([0-9A-F]\{40\}\) "Apple Development: .*/\1/p' | /usr/bin/head -1)
    identity=${identity:--}
fi

app_entitlements="$PWD/Resources/Entitlements.plist"
helper_entitlements="$PWD/Resources/Helper-Entitlements.plist"
if [ "$identity" != "none" ] && $hardened_runtime; then
    for plist in "$app_entitlements" "$helper_entitlements"; do
        if [ ! -f "$plist" ]; then
            echo "build: missing entitlements file: $plist" >&2
            exit 1
        fi
    done
fi

# Overwriting a running signed binary gets the process killed (Code Signature Invalid). Match the executable path
# literally (ps comm= prints only the executable path, never arguments, so grep cannot match itself or treat "." as a
# regex wildcard).
if /bin/ps -eo comm= | /usr/bin/grep -Fqx "$app/Contents/MacOS/Autoweb"; then
    echo "build: Autoweb is running from $app; quit it first" >&2
    exit 1
fi

# The manifest decides from .cef whether the app targets exist. SwiftPM's shared manifest cache can hold an answer from
# before .cef was linked (a `swift test` in a fresh worktree), so it is skipped.
/usr/bin/swift build -c "$config" --manifest-cache none >&2
bin=$(/usr/bin/swift build -c "$config" --manifest-cache none --show-bin-path)

app_id=$(/usr/bin/plutil -extract CFBundleIdentifier raw Resources/Info.plist)
$test && app_id=$app_id.test

contents=$app/Contents
frameworks=$contents/Frameworks
framework="$frameworks/Chromium Embedded Framework.framework"
# A stale helper or framework from an earlier build would keep its old signature and fail verification.
/bin/rm -rf "$app"
/bin/mkdir -p "$contents/MacOS" "$contents/Helpers" "$contents/Resources" "$frameworks"
/bin/cp -f Resources/Info.plist "$contents/Info.plist"
# markdown injects Defuddle into pages on demand; the app finds it through Bundle.main.
# Assets.car holds the layered icon for macOS 26 and later; AppIcon.icns is the icon for macOS 15.
/bin/cp -f Resources/defuddle.js Resources/defuddle-LICENSE Resources/Assets.car Resources/AppIcon.icns "$contents/Resources/"
/usr/bin/plutil -replace CFBundleIdentifier -string "$app_id" "$contents/Info.plist"
/usr/bin/plutil -replace CFBundleShortVersionString -string "$version" "$contents/Info.plist"
# A test copy must never become the macOS handler for autoweb:// links.
if $test; then /usr/bin/plutil -remove CFBundleURLTypes "$contents/Info.plist" 2>/dev/null || true; fi
/bin/cp -f "$bin/AutowebApp" "$contents/MacOS/Autoweb"
# The CLI ships inside the app so it finds the bundle it came with (three levels up from its own path). Not in
# MacOS: macOS volumes ignore case by default, so MacOS/autoweb would overwrite MacOS/Autoweb.
/bin/cp -f "$bin/autoweb" "$contents/Helpers/autoweb"
# ditto keeps the framework's symlinks and extended attributes.
/usr/bin/ditto ".cef/Release/Chromium Embedded Framework.framework" "$framework"

# CEF finds each helper as "<main executable> Helper<suffix>.app" and gives it the matching bundle id suffix.
helper_bundles=
for suffix in "::" " (GPU):.gpu" " (Renderer):.renderer" " (Plugin):.plugin"; do
    name="Autoweb Helper${suffix%%:*}"
    id_suffix=${suffix##*:}
    helper="$frameworks/$name.app"
    /bin/mkdir -p "$helper/Contents/MacOS"
    /bin/cp -f "$bin/CEFHelper" "$helper/Contents/MacOS/$name"
    plist=$helper/Contents/Info.plist
    /bin/cp -f Resources/Helper-Info.plist "$plist"
    /usr/bin/plutil -replace CFBundleExecutable -string "$name" "$plist"
    /usr/bin/plutil -replace CFBundleName -string "$name" "$plist"
    /usr/bin/plutil -replace CFBundleIdentifier -string "$app_id.helper$id_suffix" "$plist"
    /usr/bin/plutil -replace CFBundleShortVersionString -string "$version" "$plist"
    helper_bundles="$helper_bundles$helper
"
done

sign_item() {
    entitlements=$1
    target=$2
    set -- --force
    if $hardened_runtime; then
        set -- "$@" --options runtime
        if [ -n "$entitlements" ]; then
            set -- "$@" --entitlements "$entitlements"
        fi
    fi
    if $timestamp && [ "$identity" != "-" ]; then
        set -- "$@" --timestamp
    fi
    /usr/bin/codesign "$@" --sign "$identity" "$target" >&2
}

if [ "$identity" != "none" ]; then
    # A seal covers the code nested inside it, so sign inside out: the framework's dylibs, the framework, each
    # helper, the bundled CLI, then the app. --deep would sign everything with the same options and hide ordering mistakes.
    for dylib in "$framework"/Libraries/*.dylib; do
        [ -f "$dylib" ] || continue
        sign_item "" "$dylib"
    done
    sign_item "" "$framework"
    printf %s "$helper_bundles" | while IFS= read -r helper; do
        sign_item "$helper_entitlements" "$helper"
    done
    sign_item "" "$contents/Helpers/autoweb"
    sign_item "$app_entitlements" "$app"
fi

if $test; then echo "$app"; exit; fi
if [ "$identity" = "none" ]; then
    echo "build: built $app (unsigned)" >&2
else
    echo "build: built $app (signed with ${identity})" >&2
fi
