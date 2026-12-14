#!/bin/sh
set -e
# Generates SHA256SUMS for the current repo's VERSION file and the four
# claude-profile scripts. Run from the repo root when cutting a release,
# then upload the output alongside VERSION/claude-profile.sh/
# claude-profile.fish/claude-profile-init.ps1/claude-profile.cmd as GitHub
# Release assets.
#
# Usage: ./scripts/make-release-checksums.sh > SHA256SUMS

if command -v sha256sum >/dev/null 2>&1; then
    SHA_CMD="sha256sum"
elif command -v shasum >/dev/null 2>&1; then
    SHA_CMD="shasum -a 256"
else
    echo "error: sha256sum or shasum required" >&2
    exit 1
fi

for f in VERSION claude-profile.sh claude-profile.fish claude-profile-init.ps1 claude-profile.cmd; do
    if [ ! -f "$f" ]; then
        echo "error: $f not found in current directory (run from repo root)" >&2
        exit 1
    fi
    $SHA_CMD "$f"
done
