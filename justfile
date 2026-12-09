# Lists the recipes.
default:
    @just --list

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
    if /usr/bin/pgrep -f "$dest/Contents/MacOS/Autoweb" >/dev/null 2>&1; then
        if [ -x "$dest/Contents/Helpers/autoweb" ]; then
            "$dest/Contents/Helpers/autoweb" quit >/dev/null 2>&1 || true
        fi
        /usr/bin/pkill -TERM -f "$dest/Contents/MacOS/Autoweb" 2>/dev/null || true
        for _ in 1 2 3 4 5 6 7 8 9 10; do
            /usr/bin/pgrep -f "$dest/Contents/MacOS/Autoweb" >/dev/null 2>&1 || break
            /bin/sleep 0.3
        done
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
