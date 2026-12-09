#!/bin/sh
# Fetches the pinned prebuilt CEF for macOS arm64 into a cache shared by every worktree, builds libcef_dll_wrapper
# there, and links .cef to it. Package.swift and build.sh only read .cef.
# AUTOWEB_CEF_DIR overrides the cache location.
set -eu
cd "$(dirname "$0")/.."
root=$PWD

cef_version='158.0.7+g8900448+chromium-158.0.8127.108'
cef_file="cef_binary_${cef_version}_macosarm64_minimal.tar.bz2"
# Spotify's CEF CDN build index publishes SHA-1 checksums only. Set cef_sha256 if a pinned SHA-256 is also tracked.
cef_sha1='065a3f6ef3b792f634a000043e66904435a40b9f'
cef_sha256=''
cef_url="https://cef-builds.spotifycdn.com/$(printf %s "$cef_file" | /usr/bin/sed 's/+/%2B/g')"

cache=${AUTOWEB_CEF_DIR:-$HOME/Library/Caches/autoweb/cef}
cefdir=$cache/$cef_version
wrapper=$cefdir/build/libcef_dll_wrapper/libcef_dll_wrapper.a
lockdir="$cache/.fetch-${cef_version}.lock"

find_tool() {
    tool=$1
    if found=$(command -v "$tool" 2>/dev/null) && [ -x "$found" ]; then
        printf '%s\n' "$found"
        return 0
    fi
    for dir in /opt/homebrew/bin /usr/local/bin; do
        if [ -x "$dir/$tool" ]; then
            printf '%s\n' "$dir/$tool"
            return 0
        fi
    done
    return 1
}

if [ -d "$cefdir" ] && [ -f "$wrapper" ] && [ ! -d "$lockdir" ]; then
    /bin/ln -sfn "$cefdir" "$root/.cef"
    echo "CEF $cef_version ready at $cefdir" >&2
    exit 0
fi

/bin/mkdir -p "$cache"

lock_owned=false
tmp=
cleanup() {
    if [ -n "$tmp" ] && [ -d "$tmp" ]; then
        /bin/rm -rf "$tmp"
    fi
    if $lock_owned && [ -d "$lockdir" ]; then
        /bin/rm -rf "$lockdir"
    fi
}
trap cleanup EXIT INT TERM

# Serialize concurrent worktrees with an atomic lock directory so parallel builds never corrupt $cefdir.
lock_timeout=${AUTOWEB_CEF_LOCK_TIMEOUT:-600}
waited=0
while ! /bin/mkdir "$lockdir" 2>/dev/null; do
    holder_pid=$(/bin/cat "$lockdir/pid" 2>/dev/null || true)
    if [ -n "$holder_pid" ] && ! /bin/kill -0 "$holder_pid" 2>/dev/null; then
        /bin/rm -rf "$lockdir"
        continue
    fi
    if [ "$waited" -ge "$lock_timeout" ]; then
        echo "fetch-cef: timed out after ${lock_timeout}s waiting for lock $lockdir (held by PID ${holder_pid:-unknown})" >&2
        exit 1
    fi
    if [ "$waited" -eq 0 ]; then
        echo "fetch-cef: waiting for another fetch-cef process (PID ${holder_pid:-unknown}) holding $lockdir" >&2
    fi
    /bin/sleep 1
    waited=$((waited + 1))
done
lock_owned=true
printf '%s\n' "$$" > "$lockdir/pid"

if [ -d "$cefdir" ] && [ -f "$wrapper" ]; then
    /bin/ln -sfn "$cefdir" "$root/.cef"
    echo "CEF $cef_version ready at $cefdir" >&2
    exit 0
fi

cmake_bin=$(find_tool cmake) || {
    echo "fetch-cef: cmake not found on PATH, /opt/homebrew/bin, or /usr/local/bin; install it with: brew install cmake" >&2
    exit 1
}
ninja_bin=$(find_tool ninja) || {
    echo "fetch-cef: ninja not found on PATH, /opt/homebrew/bin, or /usr/local/bin; install it with: brew install ninja" >&2
    exit 1
}

if [ ! -d "$cefdir" ]; then
    tarball=$cache/$cef_file
    if [ ! -f "$tarball" ]; then
        # A partial download keeps the .part name, so it never passes for a complete tarball.
        echo "fetch-cef: downloading $cef_url" >&2
        /usr/bin/curl --fail --location --progress-bar --output "$tarball.part" "$cef_url"
        /bin/mv -f "$tarball.part" "$tarball"
    fi
    actual=$(/usr/bin/shasum -a 1 "$tarball" | /usr/bin/cut -d' ' -f1)
    if [ "$actual" != "$cef_sha1" ]; then
        /bin/rm -f "$tarball"
        echo "fetch-cef: SHA-1 mismatch for $cef_file: expected $cef_sha1, got $actual; deleted the download" >&2
        exit 1
    fi
    if [ -n "$cef_sha256" ]; then
        actual256=$(/usr/bin/shasum -a 256 "$tarball" | /usr/bin/cut -d' ' -f1)
        if [ "$actual256" != "$cef_sha256" ]; then
            /bin/rm -f "$tarball"
            echo "fetch-cef: SHA-256 mismatch for $cef_file: expected $cef_sha256, got $actual256; deleted the download" >&2
            exit 1
        fi
    fi
    # Unpack beside the final dir and rename it in one step, so an interrupted run never leaves a dir that looks
    # complete.
    tmp=$(/usr/bin/mktemp -d "$cache/unpack.XXXXXX")
    echo "fetch-cef: unpacking" >&2
    /usr/bin/tar -xjf "$tarball" -C "$tmp"
    /bin/mv "$tmp/cef_binary_${cef_version}_macosarm64_minimal" "$cefdir"
    /bin/rm -rf "$tmp"
    tmp=
    /bin/rm -f "$tarball"
fi

# Apple clang matches the toolchain SwiftPM uses, so the wrapper's C++ ABI matches our objects.
export CC=/usr/bin/clang CXX=/usr/bin/clang++
start=$(/bin/date +%s)
"$cmake_bin" -G Ninja -DCMAKE_MAKE_PROGRAM="$ninja_bin" \
    -S "$cefdir" -B "$cefdir/build" -DPROJECT_ARCH=arm64 -DCMAKE_BUILD_TYPE=Release >&2
"$cmake_bin" --build "$cefdir/build" --target libcef_dll_wrapper >&2
echo "fetch-cef: libcef_dll_wrapper built in $(($(/bin/date +%s) - start)) s" >&2

/bin/ln -sfn "$cefdir" "$root/.cef"
echo "CEF $cef_version ready at $cefdir" >&2
