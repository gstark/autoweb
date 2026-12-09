#!/bin/sh
# Builds, signs, optionally notarizes, and packages a macOS arm64 release DMG of Autoweb:
#   build/Autoweb-<version>-arm64.dmg
#   build/Autoweb-<version>-arm64.dmg.sha256
#
# Usage:
#   scripts/release.sh [--dry-run] [--version <version>]
#
# Environment:
#   AUTOWEB_RELEASE_IDENTITY   Developer ID Application signing identity (SHA-1 or name).
#                              Auto-detected from the keychain when omitted outside --dry-run;
#                              defaults to ad-hoc ("-") in --dry-run.
#   AUTOWEB_NOTARY_PROFILE     Keychain profile for `xcrun notarytool` (created with
#                              `xcrun notarytool store-credentials`). Skipped in --dry-run
#                              or when unset.
set -eu

usage() {
    cat >&2 <<'EOF'
usage: scripts/release.sh [--dry-run] [--version <version>]

Options:
  --dry-run            Build, inside-out sign (ad-hoc if AUTOWEB_RELEASE_IDENTITY is
                       unset), create the DMG and .sha256, and skip notarization.
  --version <version>  Assert the release version matches top-level VERSION.
  -h, --help           Show this help message.
EOF
}

dry_run=false
version=

while [ $# -gt 0 ]; do
    case "$1" in
        --dry-run)
            dry_run=true
            shift
            ;;
        --version)
            if [ $# -lt 2 ]; then
                echo "release: --version requires an argument" >&2
                exit 2
            fi
            version=$2
            shift 2
            ;;
        --version=*)
            version=${1#--version=}
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        -*)
            echo "release: unknown option: $1" >&2
            usage
            exit 2
            ;;
        *)
            if [ -n "$version" ]; then
                echo "release: unexpected argument: $1" >&2
                usage
                exit 2
            fi
            version=$1
            shift
            ;;
    esac
done

cd "$(dirname "$0")/.."
root=$PWD

if [ ! -f "$root/VERSION" ]; then
    echo "release: VERSION file is missing at $root/VERSION" >&2
    exit 1
fi
file_version=$(/usr/bin/tr -d ' \t\r\n' < "$root/VERSION")
if [ -z "$file_version" ]; then
    echo "release: VERSION file is empty" >&2
    exit 1
fi

if [ -n "$version" ] && [ "$version" != "$file_version" ]; then
    echo "release: --version $version does not match VERSION ($file_version); update VERSION first so compiled CLI and app plists stay in sync" >&2
    exit 2
fi
version=$file_version

identity=${AUTOWEB_RELEASE_IDENTITY:-}
notary_profile=${AUTOWEB_NOTARY_PROFILE:-}

if [ -z "$identity" ]; then
    if $dry_run; then
        identity=-
    else
        # Skip revoked/untrusted certificates (CSSMERR) and pick by SHA-1 hash to avoid ambiguity.
        identity=$(/usr/bin/security find-identity -v -p codesigning \
            | /usr/bin/grep -v CSSMERR \
            | /usr/bin/sed -n 's/^ *[0-9]*) \([0-9A-F]\{40\}\) "Developer ID Application: .*/\1/p' \
            | /usr/bin/head -1)
        if [ -z "$identity" ]; then
            echo "release: no Developer ID Application identity found; set AUTOWEB_RELEASE_IDENTITY or pass --dry-run" >&2
            exit 1
        fi
    fi
fi

if ! $dry_run && [ -n "$notary_profile" ]; then
    if ! /usr/bin/xcrun notarytool history --keychain-profile "$notary_profile" >/dev/null 2>&1; then
        echo "release: notarytool keychain profile '$notary_profile' is unavailable" >&2
        exit 1
    fi
fi

stage=
app_zip=
cleanup() {
    if [ -n "$stage" ] && [ -d "$stage" ]; then
        /bin/rm -rf "$stage"
    fi
    if [ -n "$app_zip" ] && [ -f "$app_zip" ]; then
        /bin/rm -f "$app_zip"
    fi
}
trap cleanup EXIT

echo "release: building and signing Autoweb $version (arm64, identity: $identity)" >&2
if [ "$identity" != "-" ]; then
    CONFIG=release "$root/scripts/build.sh" --sign "$identity" --runtime --timestamp
else
    CONFIG=release "$root/scripts/build.sh" --sign "$identity" --runtime
fi

app="$root/build/Autoweb.app"
dmg="$root/build/Autoweb-${version}-arm64.dmg"
sha="$dmg.sha256"

if [ ! -d "$app" ]; then
    echo "release: expected app bundle at $app" >&2
    exit 1
fi

echo "release: verifying code signature" >&2
/usr/bin/codesign --verify --deep --strict --verbose=2 "$app" >&2

if ! $dry_run && [ -n "$notary_profile" ]; then
    echo "release: notarizing $app (profile: $notary_profile)" >&2
    app_zip=$(/usr/bin/mktemp "$root/build/Autoweb-${version}.XXXXXX.zip")
    /bin/rm -f "$app_zip"
    /usr/bin/ditto -c -k --keepParent "$app" "$app_zip"
    /usr/bin/xcrun notarytool submit "$app_zip" --keychain-profile "$notary_profile" --wait >&2
    /usr/bin/xcrun stapler staple "$app" >&2
    /bin/rm -f "$app_zip"
    app_zip=
elif $dry_run; then
    echo "release: --dry-run active; skipping notarization and stapling" >&2
else
    echo "release: AUTOWEB_NOTARY_PROFILE not set; skipping notarization and stapling" >&2
fi

echo "release: creating $dmg" >&2
stage=$(/usr/bin/mktemp -d "$root/build/dmg-stage.XXXXXX")
/usr/bin/ditto "$app" "$stage/Autoweb.app"
/bin/ln -s /Applications "$stage/Applications"
/bin/rm -f "$dmg" "$sha"
/usr/bin/hdiutil create \
    -volname "Autoweb $version" \
    -srcfolder "$stage" \
    -format UDZO \
    -ov "$dmg" >&2
/bin/rm -rf "$stage"
stage=

if [ "$identity" != "-" ]; then
    echo "release: signing $dmg" >&2
    /usr/bin/codesign --force --timestamp --sign "$identity" "$dmg" >&2
fi

if ! $dry_run && [ -n "$notary_profile" ]; then
    echo "release: notarizing $dmg (profile: $notary_profile)" >&2
    /usr/bin/xcrun notarytool submit "$dmg" --keychain-profile "$notary_profile" --wait >&2
    /usr/bin/xcrun stapler staple "$dmg" >&2
    /usr/sbin/spctl --assess --type open --context context:primary-signature -v "$dmg" >&2
    /usr/sbin/spctl --assess --type execute -v "$app" >&2
fi

echo "release: writing $sha" >&2
(cd "$root/build" && /usr/bin/shasum -a 256 "$(basename "$dmg")") > "$sha"

echo "release: done" >&2
echo "  app: $app" >&2
echo "  dmg: $dmg" >&2
echo "  sha: $sha" >&2
cat "$sha" >&2
