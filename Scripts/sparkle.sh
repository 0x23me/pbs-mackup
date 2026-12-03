#!/usr/bin/env bash
# Puts Sparkle.framework and its LICENSE into .build/sparkle, from Sparkle's release tarball.
# The App target links the framework from there (see Package.swift) and bundle.sh copies it
# into the app. sparkle.version names the release and sparkle.sha256 the tarball's SHA-256;
# a tarball that doesn't match is not unpacked. Does nothing if that version is already there.
# Only downloads, hashes and unpacks: nothing of Sparkle is executed.
#
#   PBS_MACKUP_SPARKLE_TARBALL  use this file instead of downloading (still checked)
set -euo pipefail
cd "$(dirname "$0")/.."
version="$(tr -d '[:space:]' < sparkle.version)"
sha256="$(tr -d '[:space:]' < sparkle.sha256)"
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "sparkle.version is MAJOR.MINOR.PATCH, not $version" >&2; exit 1; }
[[ "$sha256" =~ ^[0-9a-f]{64}$ ]] || { echo "sparkle.sha256 is not a SHA-256" >&2; exit 1; }
dir=.build/sparkle
# The stamp names version and hash, so a change of either fetches again.
stamp="$version $sha256"
if [ -d "$dir/Sparkle.framework" ] && [ "$(cat "$dir/.pinned" 2>/dev/null)" = "$stamp" ]; then
    exit 0
fi
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
tarball="${PBS_MACKUP_SPARKLE_TARBALL:-}"
if [ -z "$tarball" ]; then
    tarball="$work/Sparkle.tar.xz"
    curl --fail --silent --show-error --location --proto '=https' --tlsv1.2 --retry 3 \
        --output "$tarball" "https://github.com/sparkle-project/Sparkle/releases/download/$version/Sparkle-$version.tar.xz"
fi
got="$(shasum -a 256 "$tarball" | cut -d' ' -f1)"
[ "$got" = "$sha256" ] || {
    echo "Sparkle $version has SHA-256 $got, sparkle.sha256 says $sha256" >&2; exit 1; }
mkdir "$work/out"
tar -xf "$tarball" -C "$work/out" ./Sparkle.framework ./LICENSE
[ -f "$work/out/Sparkle.framework/Versions/Current/Sparkle" ] || { echo "no Sparkle.framework in the tarball" >&2; exit 1; }
rm -rf "$dir"
mkdir -p .build
mv "$work/out" "$dir"
printf '%s\n' "$stamp" > "$dir/.pinned"
echo "Sparkle $version in $dir"
