#!/bin/bash
# 生成 A2Orca.icns：把 app/icon-source.png（B 版深蓝底虎鲸）裁成 macOS 圆角透明底 1024 PNG，
# 再用系统自带 sips + iconutil 打包（不引第三方依赖）。
# 用法：app/make-icon.sh [--out <目录>]（默认 app/.build）
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OUT="$ROOT/app/.build"
SOURCE="$ROOT/app/icon-source.png"

while [ $# -gt 0 ]; do
  case "$1" in
    --out)
      OUT="$2"
      shift 2
      ;;
    -h|--help)
      echo "用法：app/make-icon.sh [--out <目录>]"
      exit 0
      ;;
    *)
      echo "不认识的参数：$1" >&2
      exit 2
      ;;
  esac
done

if ! command -v swiftc >/dev/null 2>&1; then
  echo "缺 swiftc：先装 Xcode Command Line Tools（xcode-select --install）" >&2
  exit 1
fi
for tool in sips iconutil; do
  if ! command -v "$tool" >/dev/null 2>&1; then
    echo "缺 ${tool}（macOS 自带，找不到就算了？）" >&2
    exit 1
  fi
done

if [ ! -f "$SOURCE" ]; then
  echo "缺图标源图：$SOURCE" >&2
  exit 1
fi

TMP="$(mktemp -d "${TMPDIR:-/tmp}/a2orca-icon.XXXXXX")"
cleanup() { rm -rf "$TMP"; }
trap cleanup EXIT

cat > "$TMP/render.swift" <<'SWIFT'
import CoreGraphics
import Foundation
import ImageIO

let args = CommandLine.arguments
guard args.count > 2 else {
    FileHandle.standardError.write(Data("用法：render <源图> <输出 PNG>\n".utf8))
    exit(2)
}
let srcURL = URL(fileURLWithPath: args[1])
let outPath = args[2]

guard let source = CGImageSourceCreateWithURL(srcURL as CFURL, nil),
      let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
    FileHandle.standardError.write(Data("读不出源图：\(args[1])\n".utf8))
    exit(1)
}

let size = 1024
let full = CGFloat(size)

func rgb(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1) -> CGColor {
    CGColor(colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!, components: [r, g, b, a])!
}

guard let ctx = CGContext(
    data: nil,
    width: size,
    height: size,
    bitsPerComponent: 8,
    bytesPerRow: 0,
    space: CGColorSpace(name: CGColorSpace.sRGB)!,
    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
) else {
    FileHandle.standardError.write(Data("建不出位图上下文\n".utf8))
    exit(1)
}

ctx.setShouldAntialias(true)
ctx.interpolationQuality = .high
ctx.clear(CGRect(x: 0, y: 0, width: full, height: full))

// 图标底板：四周留 32pt 透明边、圆角 224（接近 macOS 图标网格）。
// 源图是满版正方形，等比例铺进圆角底板，底板外保持透明。
let plate = CGRect(x: 32, y: 32, width: full - 64, height: full - 64)
let platePath = CGPath(roundedRect: plate, cornerWidth: 224, cornerHeight: 224, transform: nil)
ctx.saveGState()
ctx.addPath(platePath)
ctx.clip()
ctx.draw(image, in: plate)
ctx.restoreGState()

guard let out = ctx.makeImage() else {
    FileHandle.standardError.write(Data("makeImage 失败\n".utf8))
    exit(1)
}
guard let dest = CGImageDestinationCreateWithURL(URL(fileURLWithPath: outPath) as CFURL, "public.png" as CFString, 1, nil) else {
    FileHandle.standardError.write(Data("建不出 PNG 输出\n".utf8))
    exit(1)
}
CGImageDestinationAddImage(dest, out, nil)
if !CGImageDestinationFinalize(dest) {
    FileHandle.standardError.write(Data("写 PNG 失败\n".utf8))
    exit(1)
}
SWIFT

echo "裁图标…"
swiftc -swift-version 5 -O -target "$(uname -m)-apple-macosx13.0" -o "$TMP/render" "$TMP/render.swift"
"$TMP/render" "$SOURCE" "$TMP/icon-1024.png"

ICONSET="$TMP/A2Orca.iconset"
mkdir -p "$ICONSET"
for pair in "16 16x16" "32 16x16@2x" "32 32x32" "64 32x32@2x" "128 128x128" "256 128x128@2x" "256 256x256" "512 256x256@2x" "512 512x512" "1024 512x512@2x"; do
  pixels="${pair%% *}"
  name="${pair##* }"
  sips -z "$pixels" "$pixels" "$TMP/icon-1024.png" --out "$ICONSET/icon_${name}.png" >/dev/null
done

mkdir -p "$OUT"
iconutil -c icns "$ICONSET" -o "$OUT/A2Orca.icns"
cp "$TMP/icon-1024.png" "$OUT/A2Orca-icon-1024.png"
echo "已生成：$OUT/A2Orca.icns"
