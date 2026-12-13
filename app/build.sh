#!/bin/bash
# 编 app/Sources/*.swift → app/.build/A2Orca.app → ad-hoc 签名。
# 产物放在点开头的 app/.build/：LaunchServices 默认不索引，Launchpad 不会把构建副本当成
# 第二个「应用」（仓库根的 dist/ 会被 Spotlight 索引，之前就是这样多出好几个 A2Orca）。
# 无第三方依赖；只需要 Command Line Tools 里的 swiftc。
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP_DIR="$ROOT/app"
OUT="$APP_DIR/.build"
NAME="A2Orca"

while [ $# -gt 0 ]; do
  case "$1" in
    --out)
      OUT="$2"
      shift 2
      ;;
    -h|--help)
      echo "用法：app/build.sh [--out <目录>]（默认 app/.build）"
      exit 0
      ;;
    *)
      echo "不认识的参数：$1" >&2
      exit 2
      ;;
  esac
done

BUNDLE="$OUT/$NAME.app"
BIN="$BUNDLE/Contents/MacOS/$NAME"
VERSION="$(tr -d '[:space:]' < "$APP_DIR/VERSION")"

if ! command -v swiftc >/dev/null 2>&1; then
  echo "缺 swiftc：先装 Xcode Command Line Tools（xcode-select --install），不需要完整 Xcode" >&2
  exit 1
fi

if [ -z "$VERSION" ]; then
  echo "app/VERSION 是空的" >&2
  exit 1
fi

ARCH="$(uname -m)"
echo "编译 ${NAME} ${VERSION}（${ARCH}）→ ${BUNDLE}"

rm -rf "$BUNDLE"
mkdir -p "$BUNDLE/Contents/MacOS" "$BUNDLE/Contents/Resources"

# -swift-version 5：项目不跟 Swift 6 的严格并发较劲；-target 固定到 macOS 13，
# 免得在本机 SDK 上编译出来的包只能在最新系统跑。
swiftc \
  -swift-version 5 \
  -O \
  -target "${ARCH}-apple-macosx13.0" \
  -o "$BIN" \
  "$APP_DIR"/Sources/*.swift

# 图标：一段内置的 CoreGraphics 画图代码 → 1024 PNG → iconutil 打包成 .icns。
"$APP_DIR/make-icon.sh" --out "$OUT"
cp "$OUT/$NAME.icns" "$BUNDLE/Contents/Resources/$NAME.icns"

cat > "$BUNDLE/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key>
  <string>zh_CN</string>
  <key>CFBundleDisplayName</key>
  <string>$NAME</string>
  <key>CFBundleExecutable</key>
  <string>$NAME</string>
  <key>CFBundleIconFile</key>
  <string>$NAME</string>
  <key>CFBundleIdentifier</key>
  <string>com.onorca.entry</string>
  <key>CFBundleInfoDictionaryVersion</key>
  <string>6.0</string>
  <key>CFBundleName</key>
  <string>$NAME</string>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>CFBundleShortVersionString</key>
  <string>$VERSION</string>
  <key>CFBundleVersion</key>
  <string>$VERSION</string>
  <key>LSMinimumSystemVersion</key>
  <string>13.0</string>
  <key>LSUIElement</key>
  <true/>
  <key>NSHighResolutionCapable</key>
  <true/>
  <key>NSPrincipalClass</key>
  <string>NSApplication</string>
</dict>
</plist>
PLIST

plutil -lint "$BUNDLE/Contents/Info.plist" >/dev/null

# ad-hoc 签名：没有开发者证书也能拿到稳定的 code identity，
# 但每次重编译签名指纹都会变——TCC 会把新包当成新程序，权限可能要重新授。
if ! codesign -s - --force --deep "$BUNDLE" >/dev/null 2>&1; then
  echo "codesign（ad-hoc）失败" >&2
  codesign -s - --force --deep "$BUNDLE"
  exit 1
fi

codesign --verify --deep --strict "$BUNDLE"
echo "已生成：$BUNDLE"
echo "自检：$BIN --self-check"
echo "（这是构建副本，不要直接双击或者拖进 /Applications；装用 app/install.sh）"
