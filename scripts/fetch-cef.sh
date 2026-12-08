#!/bin/sh
# Fetches the pinned prebuilt CEF for macOS arm64 into a cache shared by every worktree, builds libcef_dll_wrapper
# there, and links .cef to it. Package.swift and build.sh only read .cef.
# AUTOWEB_CEF_DIR overrides the cache location.
set -eu
cd "$(dirname "$0")/.."
root=$PWD

cef_version='158.0.7+g8900448+chromium-158.0.8127.108'
cef_file="cef_binary_${cef_version}_macosarm64_minimal.tar.bz2"
# The CEF build index publishes SHA-1 only.
cef_sha1='065a3f6ef3b792f634a000043e66904435a40b9f'
cef_url="https://cef-builds.spotifycdn.com/$(printf %s "$cef_file" | /usr/bin/sed 's/+/%2B/g')"

cache=${AUTOWEB_CEF_DIR:-$HOME/Library/Caches/autoweb/cef}
cefdir=$cache/$cef_version
wrapper=$cefdir/build/libcef_dll_wrapper/libcef_dll_wrapper.a

if [ -d "$cefdir" ] && [ -f "$wrapper" ]; then
    /bin/ln -sfn "$cefdir" "$root/.cef"
    echo "CEF $cef_version ready at $cefdir" >&2
    exit 0
fi

for tool in cmake ninja; do
    if [ ! -x "/opt/homebrew/bin/$tool" ]; then
        echo "fetch-cef: /opt/homebrew/bin/$tool is missing; install it with: brew install $tool" >&2
        exit 1
    fi
done

/bin/mkdir -p "$cache"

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
    # Unpack beside the final dir and rename it in one step, so an interrupted run never leaves a dir that looks
    # complete.
    tmp=$(/usr/bin/mktemp -d "$cache/unpack.XXXXXX")
    trap '/bin/rm -rf "$tmp"' EXIT
    echo "fetch-cef: unpacking" >&2
    /usr/bin/tar -xjf "$tarball" -C "$tmp"
    /bin/mv "$tmp/cef_binary_${cef_version}_macosarm64_minimal" "$cefdir"
    /bin/rm -f "$tarball"
fi

# Apple clang matches the toolchain SwiftPM uses, so the wrapper's C++ ABI matches our objects.
export CC=/usr/bin/clang CXX=/usr/bin/clang++
start=$(/bin/date +%s)
/opt/homebrew/bin/cmake -G Ninja -DCMAKE_MAKE_PROGRAM=/opt/homebrew/bin/ninja \
    -S "$cefdir" -B "$cefdir/build" -DPROJECT_ARCH=arm64 -DCMAKE_BUILD_TYPE=Release >&2
/opt/homebrew/bin/cmake --build "$cefdir/build" --target libcef_dll_wrapper >&2
echo "fetch-cef: libcef_dll_wrapper built in $(($(/bin/date +%s) - start)) s" >&2

/bin/ln -sfn "$cefdir" "$root/.cef"
echo "CEF $cef_version ready at $cefdir" >&2
