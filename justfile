# Lists the recipes.
default:
    @just --list

# Runs the Swift unit test suite.
test *args:
    CC=/usr/bin/clang /usr/bin/swift test --manifest-cache none {{args}}

# Runs the isolated end-to-end selftest suite in a temporary directory.
selftest *args:
    #!/bin/sh
    set -eu
    tmp=$(/usr/bin/mktemp -d /tmp/aw-selftest.XXXXXX)
    cleanup() {
        if [ "${KEEP:-0}" != "1" ]; then
            /bin/rm -rf "$tmp"
        fi
    }
    trap cleanup EXIT
    if [ -n "{{args}}" ]; then
        scripts/selftest.sh {{args}}
    else
        scripts/selftest.sh "$tmp"
    fi

# Builds build/debug/Autoweb.app without optimization.
debug:
    CONFIG=debug scripts/build.sh

# Builds build/Autoweb.app with optimization.
release:
    scripts/build.sh

# Builds and installs Autoweb.app (release or debug) to /Applications and links the CLI.
install config="release":
    #!/bin/sh
    set -eu
    case "{{config}}" in
        release) src="build/Autoweb.app" ;;
        debug)   src="build/debug/Autoweb.app" ;;
        *) echo "install: config must be release or debug, not '{{config}}'" >&2; exit 2 ;;
    esac
    CONFIG="{{config}}" scripts/build.sh
    dest="/Applications/Autoweb.app"
    exe="$dest/Contents/MacOS/Autoweb"
    is_running() {
        /bin/ps -eo comm= | /usr/bin/grep -Fqx "$exe"
    }
    if is_running; then
        if [ -x "$dest/Contents/Helpers/autoweb" ]; then
            "$dest/Contents/Helpers/autoweb" quit >/dev/null 2>&1 || true
        fi
        if is_running; then
            pids=$(/bin/ps -eo pid=,comm= | /usr/bin/awk -v target="$exe" '{
                pid = $1
                sub(/^[[:space:]]*[0-9]+[[:space:]]+/, "")
                if ($0 == target) print pid
            }')
            if [ -n "$pids" ]; then
                /bin/kill -TERM $pids 2>/dev/null || true
            fi
        fi
        i=0
        while [ "$i" -lt 25 ]; do
            is_running || break
            /bin/sleep 0.2
            i=$((i + 1))
        done
        if is_running; then
            echo "install: Autoweb is still running from $dest after waiting 5s; quit it manually and retry" >&2
            exit 1
        fi
    fi
    /bin/rm -rf "$dest"
    /usr/bin/ditto "$src" "$dest"
    if [ -w /usr/local/bin ]; then
        cli_dest="/usr/local/bin/autoweb"
    else
        cli_dest="$HOME/.local/bin/autoweb"
    fi
    "$dest/Contents/Helpers/autoweb" install cli --dest "$cli_dest"
    echo "Installed {{config}} build to $dest (CLI linked at $cli_dest)"

# Installs the autoweb agent skill for Claude Code, Codex and Antigravity (or pass `claude` / `codex` / `antigravity`).
install-skill agent="all":
    /Applications/Autoweb.app/Contents/Helpers/autoweb install skill {{agent}}

# Installs the LaunchAgent bridge and exposes Autoweb on Tailscale as svc:autoweb.
install-serve *args:
    /Applications/Autoweb.app/Contents/Helpers/autoweb serve install {{args}}

# Removes the LaunchAgent bridge and clears svc:autoweb from Tailscale Serve.
uninstall-serve *args:
    /Applications/Autoweb.app/Contents/Helpers/autoweb serve uninstall {{args}}

# Runs the loopback HTTP bridge in the foreground (for debugging).
serve *args:
    /Applications/Autoweb.app/Contents/Helpers/autoweb serve start {{args}}

# Builds the signed release DMG. Arguments go to scripts/release.sh, e.g. `just dmg --dry-run`.
dmg *args:
    scripts/release.sh {{args}}

# Rebuilds Resources/Assets.car and Resources/AppIcon.icns from Resources/AppIcon.icon.
icon:
    /usr/bin/swift scripts/make-icon.swift

# Deletes the app builds in build/.
clean:
    /bin/rm -rf build
