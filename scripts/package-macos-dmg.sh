#!/usr/bin/env bash
set -euo pipefail

# Packages the macOS SwiftUI menu-bar client into a signed `Maxgus MPRIS.app` bundle
# and a drag-to-Applications `.dmg` disk image.
#
# Usage:
#   ./scripts/package-macos-dmg.sh                          # Native arch build + DMG
#   ./scripts/package-macos-dmg.sh --version v0.1.0 --universal
#   ./scripts/package-macos-dmg.sh --sign-identity "Developer ID Application: ..."

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CLIENT_DIR="$REPO_ROOT/client"
OUTPUT_DIR="$REPO_ROOT/dist"
RAW_VERSION="0.1.0"
UNIVERSAL=0
ARCH="$(uname -m)"
SIGN_IDENTITY="${CODESIGN_IDENTITY:--}"
SKIP_DMG=0

log()  { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
ok()   { printf '\033[1;32m✔\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m!\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31m✖\033[0m %s\n' "$*" >&2; exit 1; }

usage() {
    cat <<EOF
Package Maxgus MPRIS macOS Client (.app + .dmg)

Options:
  --version <ver>         Version string or git tag (default: 0.1.0)
  --output-dir <dir>      Output directory for .app and .dmg (default: ./dist)
  --universal             Build a Universal Binary (arm64 + x86_64)
  --arch <arm64|x86_64>   Target architecture when not using --universal (default: host arch)
  --sign-identity <id>    Codesign identity (default: ad-hoc '-')
  --skip-dmg              Build .app bundle only without creating a .dmg
  -h, --help              Show this help message
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --version)
            RAW_VERSION="${2:-}"
            [[ -n "$RAW_VERSION" ]] || die "--version requires a value"
            shift 2
            ;;
        --output-dir)
            OUTPUT_DIR="${2:-}"
            [[ -n "$OUTPUT_DIR" ]] || die "--output-dir requires a path"
            shift 2
            ;;
        --universal)
            UNIVERSAL=1
            shift
            ;;
        --arch)
            ARCH="${2:-}"
            [[ "$ARCH" == "arm64" || "$ARCH" == "x86_64" ]] || die "--arch must be arm64 or x86_64"
            shift 2
            ;;
        --sign-identity)
            SIGN_IDENTITY="${2:-}"
            [[ -n "$SIGN_IDENTITY" ]] || die "--sign-identity requires a value"
            shift 2
            ;;
        --skip-dmg)
            SKIP_DMG=1
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            die "Unknown option: $1"
            ;;
    esac
done

[[ "$(uname -s)" == "Darwin" ]] || die "This script must be run on macOS"

VERSION="${RAW_VERSION#v}"
BUILD_NUM="${GITHUB_RUN_NUMBER:-1}"
APP_NAME="Maxgus MPRIS.app"
EXECUTABLE_NAME="MaxgusMprisClient"

mkdir -p "$OUTPUT_DIR"
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

# Extra SwiftPM flags if running in restricted environments
SWIFT_EXTRA_ARGS=()
if [[ -n "${SWIFTPM_DISABLE_SANDBOX:-}" ]]; then
    SWIFT_EXTRA_ARGS+=(
        --disable-sandbox
        --cache-path /tmp/swiftpm-cache
        --config-path /tmp/swiftpm-config
        --security-path /tmp/swiftpm-security
    )
fi

build_arch() {
    local target_arch="$1"
    log "Building ${EXECUTABLE_NAME} (release, ${target_arch})..." >&2
    (
        cd "$CLIENT_DIR"
        swift build -c release --arch "$target_arch" ${SWIFT_EXTRA_ARGS[@]+"${SWIFT_EXTRA_ARGS[@]}"} >&2
    )
    local bin_dir
    bin_dir="$(cd "$CLIENT_DIR" && swift build -c release --arch "$target_arch" ${SWIFT_EXTRA_ARGS[@]+"${SWIFT_EXTRA_ARGS[@]}"} --show-bin-path)"
    local bin_path="$bin_dir/$EXECUTABLE_NAME"
    [[ -x "$bin_path" ]] || die "Expected binary not found at $bin_path"
    echo "$bin_path"
}

FINAL_BIN="$TMP_DIR/$EXECUTABLE_NAME"
if [[ "$UNIVERSAL" -eq 1 ]]; then
    ARM_BIN="$(build_arch arm64 | tail -n 1)"
    X64_BIN="$(build_arch x86_64 | tail -n 1)"
    log "Combining arm64 and x86_64 binaries with lipo..."
    lipo -create "$ARM_BIN" "$X64_BIN" -output "$FINAL_BIN"
    ARCH_LABEL="universal"
else
    SINGLE_BIN="$(build_arch "$ARCH" | tail -n 1)"
    cp "$SINGLE_BIN" "$FINAL_BIN"
    ARCH_LABEL="$ARCH"
fi
chmod 0755 "$FINAL_BIN"
ok "Built executable ($ARCH_LABEL)"

# Generate native Retina AppIcon.icns directly in Swift/AppKit (zero external tools required)
generate_app_icon() {
    local out_icns="$1"
    local swift_gen="$TMP_DIR/gen_icon.swift"
    cat > "$swift_gen" <<'SWIFT'
import AppKit
import Foundation

let outPath = CommandLine.arguments[1]

func renderPNG(px: Int) -> Data {
    let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: px,
        pixelsHigh: px,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .calibratedRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    )!
    rep.size = NSSize(width: px, height: px)

    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)

    let rect = NSRect(x: 0, y: 0, width: px, height: px)
    let inset = CGFloat(px) * 0.08
    let card = rect.insetBy(dx: inset, dy: inset)
    let radius = CGFloat(px) * 0.20

    let bgPath = NSBezierPath(roundedRect: card, xRadius: radius, yRadius: radius)
    let grad = NSGradient(
        starting: NSColor(calibratedRed: 0.14, green: 0.11, blue: 0.34, alpha: 1.0),
        ending: NSColor(calibratedRed: 0.42, green: 0.22, blue: 0.78, alpha: 1.0)
    )!
    grad.draw(in: bgPath, angle: 60)

    NSColor.white.withAlphaComponent(0.18).setStroke()
    bgPath.lineWidth = max(1.0, CGFloat(px) * 0.012)
    bgPath.stroke()

    let barHeights: [CGFloat] = [0.34, 0.62, 0.84, 0.56, 0.38]
    let barCount = CGFloat(barHeights.count)
    let innerW = card.width * 0.58
    let innerH = card.height * 0.52
    let gap = innerW * 0.09
    let barW = (innerW - gap * (barCount - 1)) / barCount
    let startX = card.midX - innerW / 2
    let baseY = card.midY - innerH / 2

    let barGrad = NSGradient(
        starting: NSColor(calibratedRed: 0.35, green: 0.88, blue: 1.0, alpha: 1.0),
        ending: NSColor(calibratedRed: 0.96, green: 0.98, blue: 1.0, alpha: 1.0)
    )!

    for (i, hFrac) in barHeights.enumerated() {
        let h = innerH * hFrac
        let x = startX + CGFloat(i) * (barW + gap)
        let barRect = NSRect(x: x, y: baseY, width: barW, height: h)
        let barPath = NSBezierPath(roundedRect: barRect, xRadius: barW / 2, yRadius: barW / 2)
        barGrad.draw(in: barPath, angle: 90)
    }

    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

func appendUInt32BE(_ data: inout Data, _ val: UInt32) {
    var be = val.bigEndian
    withUnsafeBytes(of: &be) { data.append(contentsOf: $0) }
}

// Standard macOS ICNS PNG chunk types covering 16px through 1024px Retina
let entries: [(String, Int)] = [
    ("icp4", 16),
    ("icp5", 32),
    ("ic11", 32),
    ("icp6", 64),
    ("ic12", 64),
    ("ic07", 128),
    ("ic13", 256),
    ("ic08", 256),
    ("ic14", 512),
    ("ic09", 512),
    ("ic10", 1024),
]

var chunks = Data()
for (ostype, px) in entries {
    let png = renderPNG(px: px)
    chunks.append(Data(ostype.utf8))
    appendUInt32BE(&chunks, UInt32(8 + png.count))
    chunks.append(png)
}

var icns = Data("icns".utf8)
appendUInt32BE(&icns, UInt32(8 + chunks.count))
icns.append(chunks)
try icns.write(to: URL(fileURLWithPath: outPath))
SWIFT

    if swift "$swift_gen" "$out_icns"; then
        ok "Generated AppIcon.icns"
    else
        warn "Could not generate AppIcon.icns; bundle will use default macOS app icon"
    fi
}

# Assemble .app bundle
APP_BUNDLE="$OUTPUT_DIR/$APP_NAME"
rm -rf "$APP_BUNDLE"
mkdir -p "$APP_BUNDLE/Contents/MacOS" "$APP_BUNDLE/Contents/Resources"

cp "$FINAL_BIN" "$APP_BUNDLE/Contents/MacOS/$EXECUTABLE_NAME"
printf 'APPL????' > "$APP_BUNDLE/Contents/PkgInfo"

sed \
    -e "s/__VERSION__/${VERSION}/g" \
    -e "s/__BUILD__/${BUILD_NUM}/g" \
    "$CLIENT_DIR/Resources/Info.plist" > "$APP_BUNDLE/Contents/Info.plist"

generate_app_icon "$APP_BUNDLE/Contents/Resources/AppIcon.icns"

# Code sign the app bundle
log "Signing $APP_NAME (identity: ${SIGN_IDENTITY})..."
if [[ "$SIGN_IDENTITY" == "-" ]]; then
    codesign --force --deep --sign - "$APP_BUNDLE"
else
    codesign --force --deep --options runtime --timestamp --sign "$SIGN_IDENTITY" "$APP_BUNDLE"
fi
codesign --verify --deep --strict "$APP_BUNDLE"
ok "Assembled and signed $APP_BUNDLE"

if [[ "$SKIP_DMG" -eq 1 ]]; then
    exit 0
fi

# Package drag-to-Applications .dmg
DMG_NAME="Maxgus-Mpris-v${VERSION}-macos-${ARCH_LABEL}.dmg"
DMG_PATH="$OUTPUT_DIR/$DMG_NAME"
DMG_STAGE="$TMP_DIR/dmg-staging"
mkdir -p "$DMG_STAGE"

cp -R "$APP_BUNDLE" "$DMG_STAGE/"
ln -s /Applications "$DMG_STAGE/Applications"

rm -f "$DMG_PATH"
log "Creating compressed DMG at $DMG_PATH..."
hdiutil create \
    -volname "Maxgus MPRIS" \
    -srcfolder "$DMG_STAGE" \
    -ov \
    -format UDZO \
    -imagekey zlib-level=9 \
    "$DMG_PATH" >/dev/null

if [[ "$SIGN_IDENTITY" != "-" ]]; then
    codesign --force --timestamp --sign "$SIGN_IDENTITY" "$DMG_PATH"
fi

SHA_OUT="$(shasum -a 256 "$DMG_PATH")"
echo "$SHA_OUT" > "${DMG_PATH}.sha256"
ok "Created $DMG_PATH"
log "SHA-256: $SHA_OUT"
