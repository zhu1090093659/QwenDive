#!/usr/bin/env bash
# Assemble and sign QwenDive.app from the SwiftPM executable product.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
MACOS_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

export DEVELOPER_DIR="/Applications/Xcode.app/Contents/Developer"
export PATH="/Applications/Xcode.app/Contents/Developer/Toolchains/XcodeDefault.xctoolchain/usr/bin:$PATH"

CONFIG="release"
NO_BUILD=0

usage() {
  cat <<EOF
Usage: $0 [--debug|--release] [--no-build]
  --debug     Build/bundle the debug configuration
  --release   Build/bundle the release configuration (default)
  --no-build  Skip swift build and package an existing binary
  QWENDIVE_SIGN_IDENTITY  Optional codesign identity (SHA1 or name, or "-" for ad-hoc)
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --debug) CONFIG="debug" ;;
    --release) CONFIG="release" ;;
    --no-build) NO_BUILD=1 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Unknown argument: $1" >&2; usage >&2; exit 1 ;;
  esac
  shift
done

if [[ "$NO_BUILD" -eq 0 ]]; then
  echo "Building QwenDiveApp ($CONFIG) under build lock..."
  (cd "$MACOS_DIR" && python3 "$SCRIPT_DIR/with_build_lock.py" -- swift build -c "$CONFIG" --jobs 2)
fi

BIN_DIR="$(cd "$MACOS_DIR" && python3 "$SCRIPT_DIR/with_build_lock.py" -- swift build -c "$CONFIG" --show-bin-path --jobs 2)"
SRC_BIN="$BIN_DIR/QwenDiveApp"
if [[ ! -x "$SRC_BIN" ]]; then
  echo "Executable not found or not executable: $SRC_BIN" >&2
  echo "Run without --no-build first to build QwenDiveApp." >&2
  exit 1
fi

APP_BUNDLE="$MACOS_DIR/build/QwenDive.app"
if [[ -z "$MACOS_DIR" || "$MACOS_DIR" == "/" || "$APP_BUNDLE" != "$MACOS_DIR/build/QwenDive.app" ]]; then
  echo "Refusing to remove unexpected bundle path: $APP_BUNDLE" >&2
  exit 1
fi
rm -rf "$APP_BUNDLE"
mkdir -p "$APP_BUNDLE/Contents/MacOS" "$APP_BUNDLE/Contents/Resources"
cp "$SRC_BIN" "$APP_BUNDLE/Contents/MacOS/QwenDive"
chmod 755 "$APP_BUNDLE/Contents/MacOS/QwenDive"

cat > "$APP_BUNDLE/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>CFBundleDevelopmentRegion</key>
	<string>zh_CN</string>
	<key>CFBundleExecutable</key>
	<string>QwenDive</string>
	<key>CFBundleIdentifier</key>
	<string>com.qwendive.macos</string>
	<key>CFBundleInfoDictionaryVersion</key>
	<string>6.0</string>
	<key>CFBundleName</key>
	<string>QwenDive</string>
	<key>CFBundlePackageType</key>
	<string>APPL</string>
	<key>CFBundleShortVersionString</key>
	<string>1.0.0</string>
	<key>CFBundleVersion</key>
	<string>1</string>
	<key>LSMinimumSystemVersion</key>
	<string>14.0</string>
	<key>LSUIElement</key>
	<true/>
	<key>NSMicrophoneUsageDescription</key>
	<string>QwenDive 需要麦克风权限在本地识别您的语音指令。</string>
	<key>NSAppleEventsUsageDescription</key>
	<string>QwenDive 需要自动化权限来执行您授权的桌面快捷操作。</string>
	<key>NSLocalNetworkUsageDescription</key>
	<string>QwenDive 需要连接局域网内的本地推理服务器（local1）来使用桌面助手功能。</string>
	<key>NSHighResolutionCapable</key>
	<true/>
</dict>
</plist>
PLIST

/usr/bin/plutil -lint "$APP_BUNDLE/Contents/Info.plist"

DEFAULT_SIGN_IDENTITY="AF607EA2CBEEF0924FA737BB037CA45545B3E5DA"
SIGN_IDENTITY="${QWENDIVE_SIGN_IDENTITY:-$DEFAULT_SIGN_IDENTITY}"

if [[ "$SIGN_IDENTITY" != "-" ]]; then
  IDENTITIES="$(security find-identity -v -p codesigning 2>/dev/null || true)"
  if printf "%s\n" "$IDENTITIES" | grep -F -- "$SIGN_IDENTITY" >/dev/null 2>&1; then
    : # Requested identity is valid and present.
  else
    FALLBACK_ID="$(printf "%s\n" "$IDENTITIES" | awk '/"Apple Development:/ {print $2; exit}')"
    if [[ -n "$FALLBACK_ID" ]]; then
      echo "Warning: signing identity '$SIGN_IDENTITY' not found; falling back to Apple Development $FALLBACK_ID" >&2
      SIGN_IDENTITY="$FALLBACK_ID"
    else
      SIGN_IDENTITY="-"
      echo "警告：未找到可用的 Apple Development 证书，回退到 ad-hoc (-) 签名；ad-hoc 重编译后 TCC 权限（辅助功能/屏幕录制/麦克风）可能需要重新授权。" >&2
    fi
  fi
fi

echo "Signing $APP_BUNDLE with identity: $SIGN_IDENTITY"
codesign --force --deep --sign "$SIGN_IDENTITY" --identifier com.qwendive.macos --timestamp=none "$APP_BUNDLE"
codesign --verify --verbose=2 "$APP_BUNDLE"

echo "Dynamic library dependencies:"
otool -L "$APP_BUNDLE/Contents/MacOS/QwenDive"
echo "Bundle size:"
du -sh "$APP_BUNDLE"

echo "Built: $APP_BUNDLE"
echo "Start with: open \"$APP_BUNDLE\""
