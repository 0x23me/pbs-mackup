# pbs-mackup task runner. Run `just` to list recipes.

set shell := ["bash", "-euo", "pipefail", "-c"]

default:
    @just --list

# Fetch the pinned Sparkle framework into .build/sparkle (does nothing if it is there)
sparkle:
    ./Scripts/sparkle.sh

# Build all products (debug)
build: sparkle
    swift build

# Run unit tests
test: sparkle
    swift test

# Run tests including real APFS snapshot tests (needs Full Disk Access)
test-snapshots: sparkle
    PBS_MACKUP_SNAPSHOT_TESTS=1 swift test

# Update a small test app through the pinned Sparkle, with a feed our script signs
update-test: sparkle
    ./Scripts/update-test/run

# Test the signed app through its UI on a fresh copy of the base VM (see Scripts/ui-test/README.md)
[positional-arguments]
ui-test *args:
    ./Scripts/ui-test/run "$@"

# Build and sign .build/PBSMackup.app
bundle:
    ./Scripts/bundle.sh

# Bundle, then start the menu bar app (quits a running copy first)
run: bundle
    pkill -x PBSMackup || true
    open .build/PBSMackup.app

# Bundle, copy the app to /Applications and start it from there
install: bundle
    pkill -x PBSMackup || true
    rm -rf /Applications/PBSMackup.app
    ditto .build/PBSMackup.app /Applications/PBSMackup.app
    open /Applications/PBSMackup.app

# Build, sign and notarize a release and its cask into dist/, e.g. 0.1.0
release version:
    ./Scripts/release.sh {{version}}

# Redraw Resources/AppIcon.icns
icon:
    swift Scripts/icon.swift

# Run one manual backup in this terminal
backup:
    .build/PBSMackup.app/Contents/MacOS/pbs-mackup-run --manual
