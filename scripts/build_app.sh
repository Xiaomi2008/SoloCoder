#!/usr/bin/env bash
# Build SoloCoder.app: the Swift app, and a self-contained Python service inside it.
#
#   scripts/build_app.sh [--clean] [--python 3.14] [--deps "mcp openai …"]
#
# The service is not frozen with PyInstaller. It is a python-build-standalone
# interpreter (the kind `uv python install` downloads) with the runtime
# dependencies installed into its own site-packages, next to the project's own
# source. That layout is relocatable as a directory tree — `sys.prefix` follows
# the executable — so it survives the bundle moving, which on macOS it does:
# Gatekeeper translocation runs a quarantined app from
# `/private/var/folder/…/AppTranslocation/<uuid>/d/`. A venv cannot say that:
# `pyvenv.cfg` pins `home = <absolute path>` outside the bundle, and PyInstaller's
# onefile unpacks ~150 MB to a temp dir on every launch and breaks pyobjc's
# Objective-C classes along the way.
#
# Signing is ad-hoc (`-s -`) and innermost-first, with no hardened runtime: a
# bundled CPython dlopens signed-by-Apple-extension `.so` files that carry no
# Team ID, so library validation would refuse them.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
STAGE="$ROOT/.build/app"
PKG="$ROOT/macapp/AgentClient"
APP="$STAGE/SoloCoder.app"
# Who signs the app. macOS keys Accessibility and Screen Recording grants to the
# signature, and an ad-hoc one is new on every build: each rebuild left the
# switch in System Settings on for a binary that no longer exists. A
# certificate's signature is the same from build to build, so the grants stay.
# `SoloCoder Dev` (self-signed, in the login keychain) is used when present;
# `SOLOCODER_SIGN_IDENTITY` names another, and ad-hoc is the fallback.
SIGN="${SOLOCODER_SIGN_IDENTITY:-}"
if [[ -z "$SIGN" ]] && security find-identity -p codesigning 2>/dev/null | grep -q '"SoloCoder Dev"'; then
    SIGN="SoloCoder Dev"
fi
SIGN="${SIGN:--}"
PY_VERSION="3.14"
# The service's own import set. `streamlit` is a core dependency of the project
# (the legacy `server.py` web UI) and is not in this list; the `web` extra is
# lxml and primp, 32 MB for a search tool that needs an API key: a flag to add
# later, not an omission to rediscover.
# `pyautogui`, `pillow` and the two pyobjc frameworks are what the computer-use
# tools import (19 MB). They have to be in the bundle: its interpreter runs with
# `-I` and sees no package installed anywhere else, so a user cannot add them.
# `playwright` is the browser tools' driver (158 MB, its Node runtime
# included); the app drives the installed Chrome, so no browser is downloaded.
DEPS="mcp openai anthropic httpx google-genai ollama playwright"
DEPS="$DEPS pyautogui pillow pyobjc-framework-Quartz pyobjc-framework-Cocoa"

# The Swift build, with its output kept. `| tail -1` on a *failing* build prints
# a code frame and hides the error line, and the script then exits with that
# frame as its only output — the one thing a build script must not do.
build_app_binary() {
    mkdir -p "$ROOT/.build"
    local log="$ROOT/.build/swift-release.log"
    if ! { swift build --package-path "$PKG" -c release --product solocoder &&
           swift build --package-path "$PKG" -c release --product solocoder-hands; } > "$log" 2>&1; then
        echo "swift build failed; full output:" >&2
        cat "$log" >&2
        exit 1
    fi
    tail -1 "$log"
}

# The icon is drawn by code (`macapp/icon/make_icon.swift`), so it is rendered
# here rather than kept as a binary in the repository.
copy_app_icon() {
    local out="$ROOT/.build/icon"
    mkdir -p "$out"
    swift "$ROOT/macapp/icon/make_icon.swift" "$out" >/dev/null
    cp "$out/AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns"
}

# LocalVQE, the model that takes the reply out of the mic in voice mode: its
# library, built here from a pinned commit, and its weights, checked by hash.
# Kept in `.build/localvqe`. Without cmake the app is built without it, and voice
# mode falls back to its own filter.
VQE_COMMIT="cf5bac96b3b1b49d6b0ca2ca2d75534785fc038c"
VQE_MODEL="localvqe-v1.3-4.8M-f32.gguf"
VQE_SHA="c4f7912485c32cfc206c536f2f050b52513f2f613fdbc616391f6b26ab1d51ec"
copy_echo_model() {
    local dir="$ROOT/.build/localvqe"
    local out="$dir/out"
    if [[ "$(cat "$out/commit" 2>/dev/null)" != "$VQE_COMMIT" ]]; then
        command -v cmake >/dev/null || { echo "    no cmake: voice mode will not have its echo model" >&2; return 0; }
        rm -rf "$dir"
        mkdir -p "$out"
        git init -q "$dir/src"
        git -C "$dir/src" fetch -q --depth 1 https://github.com/localai-org/LocalVQE.git "$VQE_COMMIT"
        git -C "$dir/src" -c advice.detachedHead=false checkout -q FETCH_HEAD
        git -C "$dir/src" submodule --quiet update --init --depth 1 ggml/vendor/ggml
        # One file that needs nothing but the system, for any Apple Silicon Mac.
        cmake -S "$dir/src/ggml" -B "$dir/build" -DCMAKE_BUILD_TYPE=Release -DLOCALVQE_BUILD_SHARED=ON \
            -DBUILD_SHARED_LIBS=OFF -DGGML_BACKEND_DL=OFF -DGGML_CPU_ALL_VARIANTS=OFF -DGGML_NATIVE=OFF \
            -DGGML_METAL=OFF -DGGML_BLAS=OFF -DGGML_ACCELERATE=OFF -DGGML_OPENMP=OFF \
            -DCMAKE_OSX_DEPLOYMENT_TARGET=14.0 > "$dir/build.log" 2>&1 &&
            cmake --build "$dir/build" -j 8 --target localvqe_shared >> "$dir/build.log" 2>&1 ||
            { echo "LocalVQE did not build; see $dir/build.log" >&2; exit 1; }
        cp -L "$dir/build/liblocalvqe.dylib" "$out/liblocalvqe.dylib"
        curl -fsSL -o "$out/$VQE_MODEL" "https://huggingface.co/LocalAI-io/LocalVQE/resolve/main/$VQE_MODEL"
        echo "$VQE_SHA  $out/$VQE_MODEL" | shasum -a 256 -c - >/dev/null ||
            { echo "LocalVQE's weights are not the ones expected" >&2; exit 1; }
        cat "$dir/src/LICENSE" "$dir/src/ggml/vendor/ggml/LICENSE" > "$out/LocalVQE-LICENSE.txt"
        echo "$VQE_COMMIT" > "$out/commit"
    fi
    mkdir -p "$APP/Contents/Frameworks"
    cp "$out/liblocalvqe.dylib" "$APP/Contents/Frameworks/"
    cp "$out/$VQE_MODEL" "$out/LocalVQE-LICENSE.txt" "$APP/Contents/Resources/"
    codesign --force --sign "$SIGN" --timestamp=none "$APP/Contents/Frameworks/liblocalvqe.dylib" 2>/dev/null
}

# SwiftPM's resource bundles (SwiftMath's math fonts), where `Bundle.module` looks
# in an app: `Contents/Resources`. Built beside the binary, they are not in the
# bundle unless copied, and a missing one is a crash on the first formula.
copy_app_resources() {
    local bundle
    for bundle in "$PKG/.build/release/"*.bundle; do
        [[ -d "$bundle" ]] || continue
        rm -rf "$APP/Contents/Resources/$(basename "$bundle")"
        cp -R "$bundle" "$APP/Contents/Resources/"
    done
}

# The project's own source, into the bundle: small, and the thing most likely to
# be stale after a Python edit. Byte-compiled with the bundle's interpreter, so
# the magic number matches what will run it.
copy_app_source() {
    local sidecar="$APP/Contents/Resources/sidecar"
    local sidecar_app="$sidecar/app"
    local python="$sidecar/python/bin/python3"
    [[ -x "$python" ]] || { echo "no sidecar interpreter in $APP; run without --binary first" >&2; exit 1; }
    # Start from a tree with no `.pyc` anywhere in it, the interpreter's included.
    # A `.pyc` that appears after the seal is a `sealed resource is missing or
    # invalid` on the user's machine, and there are two ways this script makes
    # one: the interpreter tarball arrives with some, and `compileall` below
    # imports stdlib modules, which an interpreter writes the byte code for.
    find "$sidecar" -name '__pycache__' -type d -prune -exec rm -rf {} +
    mkdir -p "$sidecar_app"
    rm -rf "$sidecar_app/openagent"
    cp -R "$ROOT/openagent" "$sidecar_app/"
    cp "$ROOT/cli_coder.py" "$ROOT/pyproject.toml" "$sidecar_app/"
    # `unchecked-hash` trusts the `.pyc` without stat-ing or hashing the source:
    # the bundle is signed and, translocated, read-only, so the source cannot
    # have changed under it, and the alternative costs a stat per module on every
    # launch. The app passes `-B`, which stops *writing* `.pyc` — a write inside
    # a signed bundle breaks its seal — while still reading these.
    "$python" -m compileall -q --invalidation-mode unchecked-hash "$sidecar_app" >/dev/null
    # Only the app's tree is meant to keep byte code: the app is launched with
    # `-B`, so the interpreter writes none of its own at runtime, and the ones
    # the compileall above just imported are not in the seal.
    find "$sidecar/python" -name '__pycache__' -type d -prune -exec rm -rf {} +
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --clean) rm -rf "$STAGE" "$ROOT/.build/pythons"; shift ;;
        --python) PY_VERSION="$2"; shift 2 ;;
        --deps) DEPS="$2"; shift 2 ;;
        # The app binary alone, into an existing bundle: the interpreter copy is
        # the slow part of a full build, and iterating on the Swift side should
        # not pay for 118 MB of `cp` each time.
        --binary)
            build_app_binary
            copy_app_source
            [[ -f "$APP/Contents/MacOS/SoloCoder" ]] || { echo "no bundle to update; run without --binary first" >&2; exit 1; }
            cp "$PKG/.build/release/solocoder" "$APP/Contents/MacOS/SoloCoder"
            cp "$PKG/.build/release/solocoder-hands" "$APP/Contents/MacOS/solocoder-hands"
            copy_app_resources
            copy_app_icon
            copy_echo_model
            # A bundle built before the icon existed has no key naming it.
            /usr/libexec/PlistBuddy -c "Print :CFBundleIconFile" "$APP/Contents/Info.plist" >/dev/null 2>&1 ||
                /usr/libexec/PlistBuddy -c "Add :CFBundleIconFile string AppIcon" "$APP/Contents/Info.plist"
            codesign --force --sign "$SIGN" --timestamp=none "$APP/Contents/MacOS/solocoder-hands" >/dev/null
            codesign --force --sign "$SIGN" --timestamp=none "$APP/Contents/MacOS/SoloCoder" >/dev/null
            codesign --force --sign "$SIGN" --entitlements "$ROOT/macapp/entitlements.plist" --timestamp=none "$APP" >/dev/null
            codesign --verify --deep --strict "$APP" && echo "==> $APP"
            exit 0 ;;
        *) echo "unknown flag: $1" >&2; exit 2 ;;
    esac
done

command -v uv >/dev/null || { echo "uv is required: https://docs.astral.sh/uv/" >&2; exit 1; }
command -v swift >/dev/null || { echo "the Swift toolchain is required" >&2; exit 1; }

PY_HOME="$ROOT/.build/pythons"
# The installed interpreter's directory is named by the full version, so resolve
# it rather than spelling it: `uv python list --installed-with-urls` is not a
# thing, and globbing the install dir is what uv itself does.
install_python() {
    uv python install "$PY_VERSION" --install-dir "$PY_HOME" --no-bin >/dev/null 2>&1 || true
    local found
    found=$(find "$PY_HOME" -maxdepth 1 -type d -name 'cpython-*' | sort | tail -1)
    [[ -n "$found" ]] || { echo "no standalone CPython in $PY_HOME" >&2; exit 1; }
    echo "$found"
}

echo "==> python"
PY_DIR="$(install_python)"
PY_BIN="$PY_DIR/bin/python3"
SITE="$PY_DIR/lib/python3.14/site-packages"
echo "    $("$PY_BIN" -V) at ${PY_DIR#"$ROOT"/}"

echo "==> service dependencies"
uv pip install --python "$PY_BIN" --link-mode=clone --target "$SITE" $DEPS --quiet
# Not needed at runtime, and 6 MB of the payload.
rm -rf "$SITE/pip" "$SITE/pip-"*.dist-info

echo "==> app"
build_app_binary

echo "==> bundle"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources/sidecar"
cp "$PKG/.build/release/solocoder" "$APP/Contents/MacOS/SoloCoder"
cp "$PKG/.build/release/solocoder-hands" "$APP/Contents/MacOS/solocoder-hands"

# The sidecar: the interpreter, and the project's own source. `cp -R` of the
# interpreter keeps its symlinks (`bin/python3` → `python3.14`), which is what
# makes the tree relocatable.
cp -R "$PY_DIR" "$APP/Contents/Resources/sidecar/python"
copy_app_source
copy_app_resources
copy_app_icon
echo "==> echo model"
copy_echo_model

cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleExecutable</key>              <string>SoloCoder</string>
    <key>CFBundleIconFile</key>                <string>AppIcon</string>
    <key>CFBundleIdentifier</key>              <string>dev.solocoder.app</string>
    <key>CFBundleName</key>                    <string>SoloCoder</string>
    <key>CFBundleDisplayName</key>             <string>SoloCoder</string>
    <key>CFBundlePackageType</key>             <string>APPL</string>
    <key>CFBundleShortVersionString</key>      <string>0.6.0</string>
    <key>CFBundleVersion</key>                 <string>9</string>
    <key>CFBundleInfoDictionaryVersion</key>   <string>6.0</string>
    <key>LSMinimumSystemVersion</key>          <string>14.0</string>
    <key>NSHighResolutionCapable</key>         <true/>
    <key>NSHumanReadableCopyright</key>        <string>MIT</string>
    <key>NSSupportsAutomaticTermination</key>  <false/>
    <key>NSSupportsSuddenTermination</key>     <false/>
    <!--
      macOS 15+ asks the user before a process touches the local network, and
      the key is what makes that ask legible. The app's whole reason to exist is
      a model server on the LAN, so this is not a corner case. ATS is not the
      issue: it gates Apple's networking APIs in the app's own process, and the
      http:// a user adds to a LAN endpoint is spoken by Python's httpx in the
      sidecar, which ATS does not see.
    -->
    <key>NSLocalNetworkUsageDescription</key>
    <string>SoloCoder talks to the model servers you add, including ones on your local network.</string>
    <!--
      Voice mode: the mic streams to the speech server and its voice plays back.
      That connection is the app's own (URLSession WebSockets), so unlike the
      sidecar's it is under ATS: NSAllowsLocalNetworking lets it speak ws:// to
      a .local name or an IP address, which is where a speech server runs.
    -->
    <key>NSMicrophoneUsageDescription</key>
    <string>In voice mode SoloCoder listens to you and sends what you say to your speech server.</string>
    <key>NSAppTransportSecurity</key>
    <dict>
        <key>NSAllowsLocalNetworking</key>   <true/>
    </dict>
</dict>
</plist>
PLIST
# No `LSUIElement`: the app is a windowed app and needs a Dock tile and a menu
# bar. It sets the activation policy itself for the `swift run` case, where there
# is no bundle to read one from.

echo "==> sign"
ENTITLEMENTS="$ROOT/macapp/entitlements.plist"
# Scrub extended attributes before sealing, not after. The interpreter tarball
# uv downloaded arrives with `com.apple.quarantine`, and `cp` adds
# `com.apple.provenance` as files move; both end up inside the seal, so a bundle
# signed without this is not reproducible, and a quarantined `.so` in
# site-packages is a first-exec prompt the user cannot answer usefully.
xattr -cr "$APP"
[[ -f "$APP/Contents/Frameworks/liblocalvqe.dylib" ]] &&
    codesign --force --sign "$SIGN" --timestamp=none "$APP/Contents/Frameworks/liblocalvqe.dylib"
# Innermost first: signing a directory before its contents invalidates it.
find "$APP/Contents/Resources/sidecar/python" -type f \
    \( -name '*.dylib' -o -name '*.so' -o -name '*.bundle' \) -print0 |
    while IFS= read -r -d '' item; do
        codesign --force --sign - --timestamp=none "$item" >/dev/null 2>&1 || true
    done
find "$APP/Contents/Resources/sidecar/python/bin" -type f -print0 |
    while IFS= read -r -d '' item; do
        codesign --force --sign - --timestamp=none "$item" >/dev/null 2>&1 || true
    done
codesign --force --sign "$SIGN" --timestamp=none "$APP/Contents/MacOS/solocoder-hands"
codesign --force --sign "$SIGN" --timestamp=none "$APP/Contents/MacOS/SoloCoder"
codesign --force --sign "$SIGN" --entitlements "$ENTITLEMENTS" --timestamp=none "$APP"
codesign --verify --deep --strict --verbose=1 "$APP" 2>&1 | tail -1

echo "==> $APP"
du -sh "$APP" | awk '{print "    " $1 "  "}'
