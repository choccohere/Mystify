#!/usr/bin/env bash
# Builds the release binary and packages it as dist/linux/Mystify-<version>-x86_64.AppImage
# along with SHA256SUMS.txt.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SKIP_BUILD=0

while [ "$#" -gt 0 ]; do
    case "$1" in
        --skip-build)
            SKIP_BUILD=1
            shift
            ;;
        -h|--help)
            cat <<'EOF'
Usage: scripts/package-linux.sh [--skip-build]

Builds target/release/Mystify (unless --skip-build is passed) and packages it as:
  dist/linux/Mystify-<version>-x86_64.AppImage
  dist/linux/SHA256SUMS.txt

Environment variables:
  APPIMAGETOOL   Path to an existing appimagetool binary/AppImage.
  OUT_DIR        Output directory (default: dist/linux).
  BUNDLE_LIBS    "auto" (default: bundle OpenSSL chain when patchelf is installed),
                 "always" (require patchelf), or "never".
EOF
            exit 0
            ;;
        *)
            echo "Unknown option: $1" >&2
            exit 1
            ;;
    esac
done

ARCH="$(uname -m)"
if [ "$ARCH" != "x86_64" ]; then
    echo "Unsupported architecture: $ARCH (Mystify's Linux updater currently expects x86_64)." >&2
    exit 1
fi

VERSION="$(sed -n 's/^version = "\(.*\)"$/\1/p' "$ROOT/Cargo.toml" | head -n 1)"
if [ -z "$VERSION" ]; then
    echo "Failed to read version from $ROOT/Cargo.toml" >&2
    exit 1
fi

OUT_DIR="${OUT_DIR:-$ROOT/dist/linux}"
BIN="$ROOT/target/release/Mystify"
APPIMAGE_NAME="Mystify-${VERSION}-${ARCH}.AppImage"
APPIMAGE_PATH="$OUT_DIR/$APPIMAGE_NAME"
BUNDLE_LIBS="${BUNDLE_LIBS:-auto}"

if [ "$SKIP_BUILD" -eq 0 ]; then
    echo "Building Mystify $VERSION (release)..."
    cargo build --locked --release -p mystify --manifest-path "$ROOT/Cargo.toml"
fi

if [ ! -x "$BIN" ]; then
    echo "Release binary not found or not executable: $BIN" >&2
    exit 1
fi

find_appimagetool() {
    if [ -n "${APPIMAGETOOL:-}" ]; then
        if [ -x "$APPIMAGETOOL" ]; then
            printf '%s\n' "$APPIMAGETOOL"
            return 0
        fi
        echo "APPIMAGETOOL is not executable: $APPIMAGETOOL" >&2
        exit 1
    fi
    if command -v appimagetool >/dev/null 2>&1; then
        command -v appimagetool
        return 0
    fi
    local cache_dir="${XDG_CACHE_HOME:-$HOME/.cache}/mystify-packaging"
    local cached="$cache_dir/appimagetool-${ARCH}.AppImage"
    if [ ! -x "$cached" ]; then
        mkdir -p "$cache_dir"
        local url="https://github.com/AppImage/appimagetool/releases/download/continuous/appimagetool-${ARCH}.AppImage"
        echo "Downloading appimagetool from $url ..." >&2
        if command -v curl >/dev/null 2>&1; then
            curl -fL --retry 3 -o "$cached.tmp" "$url"
        elif command -v wget >/dev/null 2>&1; then
            wget -O "$cached.tmp" "$url"
        else
            echo "Need appimagetool, curl, or wget to create an AppImage." >&2
            exit 1
        fi
        mv "$cached.tmp" "$cached"
        chmod +x "$cached"
    fi
    printf '%s\n' "$cached"
}

is_base_lib() {
    case "$(basename "$1")" in
        linux-vdso.so.*|ld-linux*.so.*|libc.so.*|libm.so.*|libdl.so.*|libpthread.so.*|librt.so.*|libgcc_s.so.*|libstdc++.so.*|libresolv.so.*|libz.so.*|libasound.so.*)
            return 0
            ;;
        *)
            return 1
            ;;
    esac
}

bundle_non_base_libs() {
    local binary="$1"
    local libdir="$2"
    mkdir -p "$libdir"

    local queue=("$binary")
    local seen=" "
    local bundled=()

    while [ "${#queue[@]}" -gt 0 ]; do
        local current="${queue[0]}"
        queue=("${queue[@]:1}")
        while IFS= read -r lib; do
            [ -n "$lib" ] || continue
            [ -f "$lib" ] || continue
            is_base_lib "$lib" && continue
            local name
            name="$(basename "$lib")"
            case "$seen" in
                *" $name "*) continue ;;
            esac
            seen+="$name "
            cp -L "$lib" "$libdir/$name"
            chmod 755 "$libdir/$name"
            bundled+=("$libdir/$name")
            queue+=("$libdir/$name")
        done < <(ldd "$current" | awk '/=> \// {print $3}')
    done

    if [ "${#bundled[@]}" -gt 0 ]; then
        patchelf --set-rpath '$ORIGIN/../lib' "$binary"
        for so in "${bundled[@]}"; do
            patchelf --set-rpath '$ORIGIN' "$so"
        done
        echo "Bundled ${#bundled[@]} shared libraries into usr/lib/ with RUNPATH."
    fi
}

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
APPDIR="$WORK/Mystify.AppDir"

mkdir -p \
    "$APPDIR/usr/bin" \
    "$APPDIR/usr/share/applications" \
    "$APPDIR/usr/share/icons/hicolor/256x256/apps" \
    "$APPDIR/usr/share/licenses/mystify" \
    "$OUT_DIR"

cp "$BIN" "$APPDIR/usr/bin/Mystify"
chmod 755 "$APPDIR/usr/bin/Mystify"

case "$BUNDLE_LIBS" in
    auto)
        if command -v patchelf >/dev/null 2>&1; then
            bundle_non_base_libs "$APPDIR/usr/bin/Mystify" "$APPDIR/usr/lib"
        else
            echo "Warning: patchelf not found; skipping shared library bundling (AppImage will rely on host OpenSSL)." >&2
        fi
        ;;
    always)
        if ! command -v patchelf >/dev/null 2>&1; then
            echo "BUNDLE_LIBS=always requires patchelf." >&2
            exit 1
        fi
        bundle_non_base_libs "$APPDIR/usr/bin/Mystify" "$APPDIR/usr/lib"
        ;;
    never)
        ;;
    *)
        echo "Invalid BUNDLE_LIBS value: $BUNDLE_LIBS (expected auto, always, or never)" >&2
        exit 1
        ;;
esac

cat > "$APPDIR/mystify.desktop" <<'EOF'
[Desktop Entry]
Type=Application
Name=Mystify
Comment=Independent Spotify client
Exec=Mystify
Icon=mystify
Terminal=false
Categories=AudioVideo;Audio;Player;
StartupWMClass=mystify
EOF
cp "$APPDIR/mystify.desktop" "$APPDIR/usr/share/applications/mystify.desktop"

if command -v desktop-file-validate >/dev/null 2>&1; then
    desktop-file-validate "$APPDIR/mystify.desktop"
fi

# Use Mystify's own icon only (no third-party logos or artwork).
cp "$ROOT/assets/logo-256.png" "$APPDIR/mystify.png"
cp "$ROOT/assets/logo-256.png" "$APPDIR/usr/share/icons/hicolor/256x256/apps/mystify.png"
ln -s mystify.png "$APPDIR/.DirIcon"

# Preserve license and third-party notices (PlayPlay resources are CC BY-NC-SA 4.0).
cp "$ROOT/LICENSE" "$APPDIR/usr/share/licenses/mystify/LICENSE"
cp "$ROOT/crates/mystify-core/src/playplay/data/NOTICE.md" "$APPDIR/usr/share/licenses/mystify/playplay-NOTICE.md"
cp "$ROOT/crates/mystify-core/src/readings/data/NOTICE.md" "$APPDIR/usr/share/licenses/mystify/readings-NOTICE.md"

cat > "$APPDIR/AppRun" <<'EOF'
#!/bin/sh
set -eu
HERE="$(dirname "$(readlink -f "$0")")"
exec "$HERE/usr/bin/Mystify" "$@"
EOF
chmod 755 "$APPDIR/AppRun"

APPIMAGETOOL_BIN="$(find_appimagetool)"
rm -f "$APPIMAGE_PATH"
ARCH="$ARCH" APPIMAGE_EXTRACT_AND_RUN=1 "$APPIMAGETOOL_BIN" "$APPDIR" "$APPIMAGE_PATH"
chmod 755 "$APPIMAGE_PATH"

(
    cd "$OUT_DIR"
    sha256sum "$APPIMAGE_NAME" > SHA256SUMS.txt
)

ls -lh "$APPIMAGE_PATH" "$OUT_DIR/SHA256SUMS.txt"
cat "$OUT_DIR/SHA256SUMS.txt"
