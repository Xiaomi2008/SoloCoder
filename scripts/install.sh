#!/usr/bin/env bash
# Install SoloCoder.app from the latest GitHub release:
#
#   curl -fsSL https://raw.githubusercontent.com/Xiaomi2008/SoloCoder/main/scripts/install.sh | bash
#
# Run it again to update. Options, as environment variables on `bash`:
#
#   SOLOCODER_VERSION=v0.1.0         a release tag instead of the latest
#   SOLOCODER_DEST=~/Applications    where the app goes (default /Applications)
#   SOLOCODER_BASE_URL=…             where the two files are, for testing
#
# The app is not notarized. A browser marks what it downloads with
# `com.apple.quarantine`, and macOS refuses an unnotarized app that has it;
# `curl` sets no such mark, so the app installed here opens.
set -euo pipefail

REPO="Xiaomi2008/SoloCoder"
ASSET="SoloCoder-macos-arm64.zip"
WORK=""
STAGED=""

die() { echo "error: $*" >&2; exit 1; }

cleanup() {
    [[ -z "$WORK" ]] || rm -rf "$WORK"
    [[ -z "$STAGED" ]] || rm -rf "$STAGED"
}

# Everything is in a function called on the last line, so a download of this
# script that is cut short runs nothing.
main() {
    [[ "$(uname -s)" == Darwin ]] || die "SoloCoder.app is for macOS"
    # `uname -m` answers x86_64 in a Rosetta shell on an Apple Silicon Mac.
    [[ "$(sysctl -n hw.optional.arm64 2>/dev/null || true)" == 1 ]] || die "SoloCoder.app needs an Apple Silicon Mac"
    local macos
    macos="$(sw_vers -productVersion)"
    [[ "${macos%%.*}" -ge 14 ]] || die "SoloCoder.app needs macOS 14 or later (this is $macos)"

    local base dest="${SOLOCODER_DEST:-/Applications}"
    if [[ -n "${SOLOCODER_BASE_URL:-}" ]]; then
        base="$SOLOCODER_BASE_URL"
    elif [[ -n "${SOLOCODER_VERSION:-}" ]]; then
        base="https://github.com/$REPO/releases/download/$SOLOCODER_VERSION"
    else
        base="https://github.com/$REPO/releases/latest/download"
    fi

    mkdir -p "$dest" 2>/dev/null || true
    [[ -d "$dest" && -w "$dest" ]] || die "cannot write to $dest; add SOLOCODER_DEST=\$HOME/Applications before 'bash' to install for you alone"
    local app="$dest/SoloCoder.app"
    if pgrep -f "^$app/Contents/MacOS/SoloCoder" >/dev/null; then
        die "SoloCoder is running; quit it and run this again"
    fi

    trap cleanup EXIT
    WORK="$(mktemp -d "${TMPDIR:-/tmp}/solocoder-install.XXXXXX")"

    echo "==> downloading SoloCoder"
    curl -fL --progress-bar -o "$WORK/$ASSET" "$base/$ASSET" || die "no download at $base/$ASSET"
    curl -fsSL -o "$WORK/$ASSET.sha256" "$base/$ASSET.sha256" || die "no checksum at $base/$ASSET.sha256"

    echo "==> checking"
    (cd "$WORK" && shasum -a 256 -c "$ASSET.sha256" >/dev/null 2>&1) || die "the download does not match its checksum"
    ditto -x -k "$WORK/$ASSET" "$WORK/unpacked"
    codesign --verify --deep --strict "$WORK/unpacked/SoloCoder.app" || die "the app's signature is broken"

    echo "==> installing to $dest"
    # Copied beside the old app first, so a full disk leaves the old one alone.
    STAGED="$(mktemp -d "$dest/.solocoder-install.XXXXXX")"
    ditto "$WORK/unpacked/SoloCoder.app" "$STAGED/new.app"
    if [[ -e "$app" ]]; then
        mv "$app" "$STAGED/old.app"
    fi
    if ! mv "$STAGED/new.app" "$app"; then
        [[ ! -e "$STAGED/old.app" ]] || mv "$STAGED/old.app" "$app"
        die "could not put the app in $dest"
    fi

    echo
    echo "Installed $app"
    echo "Open it with:  open \"$app\""

    # The one tool set that needs something from outside the app. Said, not
    # installed: it is a global npm package, and off by default in the app.
    if ! PATH="$PATH:/opt/homebrew/bin:/usr/local/bin" command -v agent-desktop >/dev/null; then
        echo
        echo "Optional: Settings > Desktop apps needs agent-desktop, which is not installed."
        echo "With Node.js, install it with:  npm install -g agent-desktop"
    fi
}

main "$@"
