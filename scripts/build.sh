#!/bin/sh
# Builds build/Autoweb.app: the Swift host, the autoweb CLI, the CEF framework, and the four CEF helper apps, signed
# inside out.
# --test [DIR] builds a throwaway copy in DIR (default /tmp/awtest) with the bundle id com.gstark.autoweb.test,
# signs it ad hoc, and prints the app path. Run it with AUTOWEB_ROOT set; a test build refuses the default root.
#   APP=$(scripts/build.sh --test /tmp/aw-x) && open -g -n --env AUTOWEB_ROOT=/tmp/aw-x/root "$APP"
# CONFIG=debug builds the Swift code without optimization into build/debug/Autoweb.app. The default is release.
set -eu
cd "$(dirname "$0")/.."
export CC=/usr/bin/clang
config=${CONFIG:-release}
case $config in
    release) app=build/Autoweb.app ;;
    debug) app=build/debug/Autoweb.app ;;
    *) echo "build: CONFIG must be debug or release, not $config" >&2; exit 2 ;;
esac
test=false
if [ "${1:-}" = --test ]; then app=${2:-/tmp/awtest}/Autoweb.app test=true; fi
case $app in /*) ;; *) app=$PWD/$app ;; esac

if [ ! -e .cef ]; then
    echo "build: .cef is missing; run scripts/fetch-cef.sh first" >&2
    exit 1
fi

# Overwriting a running signed binary gets the process killed (Code Signature Invalid).
if /usr/bin/pgrep -f "$app/Contents/MacOS/Autoweb" >/dev/null; then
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
    helper_bundles="$helper_bundles$helper
"
done

# The keychain lists revoked certificates too; CSSMERR marks them. A revoked and a valid certificate can share a
# name, which codesign rejects as ambiguous, so pick the valid one by its SHA-1 hash.
identity=${AUTOWEB_SIGN:-$(/usr/bin/security find-identity -v -p codesigning | /usr/bin/grep -v CSSMERR \
    | /usr/bin/sed -n 's/^ *[0-9]*) \([0-9A-F]\{40\}\) "Apple Development: .*/\1/p' | /usr/bin/head -1)}
$test && identity=-
identity=${identity:--}

# A seal covers the code nested inside it, so sign inside out: the framework's dylibs, the framework, each
# helper, then the app. --deep would sign everything with the same options and hide ordering mistakes.
for dylib in "$framework"/Libraries/*.dylib; do
    /usr/bin/codesign --force --sign "$identity" "$dylib" >&2
done
/usr/bin/codesign --force --sign "$identity" "$framework" >&2
printf %s "$helper_bundles" | while IFS= read -r helper; do
    /usr/bin/codesign --force --sign "$identity" "$helper" >&2
done
/usr/bin/codesign --force --sign "$identity" "$contents/Helpers/autoweb" >&2
/usr/bin/codesign --force --sign "$identity" "$app" >&2

if $test; then echo "$app"; exit; fi
echo "build: built $app (signed with ${identity})" >&2
