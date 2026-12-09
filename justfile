# Lists the recipes.
default:
    @just --list

# Builds build/debug/Autoweb.app without optimization.
debug:
    CONFIG=debug scripts/build.sh

# Builds build/Autoweb.app with optimization.
release:
    scripts/build.sh

# Builds the signed release DMG. Arguments go to scripts/release.sh, e.g. `just dmg --dry-run`.
dmg *args:
    scripts/release.sh {{args}}

# Rebuilds Resources/Assets.car and Resources/AppIcon.icns from Resources/AppIcon.icon.
icon:
    /usr/bin/swift scripts/make-icon.swift

# Deletes the app builds in build/.
clean:
    /bin/rm -rf build
