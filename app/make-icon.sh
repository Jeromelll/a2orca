#!/bin/bash
# 生成 A2Orca.icns：内置一段 CoreGraphics 画图代码（不引第三方依赖），
# 从 1024 的 PNG 出 iconset，再用系统自带 iconutil 打包。
# 用法：app/make-icon.sh [--out <目录>]（默认 app/.build）
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OUT="$ROOT/app/.build"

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
    echo "缺 $tool（macOS 自带，找不到就算了？）" >&2
    exit 1
  fi
done

TMP="$(mktemp -d "${TMPDIR:-/tmp}/a2orca-icon.XXXXXX")"
cleanup() { rm -rf "$TMP"; }
trap cleanup EXIT

cat > "$TMP/render.swift" <<'SWIFT'
import CoreGraphics
import Foundation
import ImageIO

// 1024×1024 的图标：浅色圆角底 + 一只朝右的 Orca（深色身体、白腹、白眼斑、背鳍、尾鳍）。
// 坐标系按「左上角原点、y 向下」画，跟位图的行序一致。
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

// 位图上下文的 y 轴朝上，下面按「左上角原点、y 向下」写，先翻一次。
ctx.translateBy(x: 0, y: full)
ctx.scaleBy(x: 1, y: -1)

// 圆角底：留 32pt 边，radius 224（接近 macOS 的圆角方）
let plate = CGRect(x: 32, y: 32, width: full - 64, height: full - 64)
let platePath = CGPath(roundedRect: plate, cornerWidth: 224, cornerHeight: 224, transform: nil)
ctx.saveGState()
ctx.addPath(platePath)
ctx.clip()
let bg = CGGradient(
    colorsSpace: CGColorSpace(name: CGColorSpace.sRGB)!,
    colors: [rgb(0.96, 0.98, 0.99), rgb(0.79, 0.87, 0.91)] as CFArray,
    locations: [0, 1]
)!
ctx.drawLinearGradient(bg, start: CGPoint(x: 0, y: 0), end: CGPoint(x: 0, y: full), options: [])
// 一层很淡的水面弧线，别让底太平
ctx.setStrokeColor(rgb(1, 1, 1, 0.55))
ctx.setLineWidth(6)
let wave = CGMutablePath()
wave.move(to: CGPoint(x: 64, y: 790))
wave.addCurve(to: CGPoint(x: 960, y: 760), control1: CGPoint(x: 360, y: 700), control2: CGPoint(x: 680, y: 850))
ctx.addPath(wave)
ctx.strokePath()
ctx.restoreGState()

func ellipse(center: CGPoint, rx: CGFloat, ry: CGFloat, degrees: CGFloat) -> CGPath {
    var t = CGAffineTransform(translationX: center.x, y: center.y)
    t = t.rotated(by: degrees * .pi / 180)
    return CGPath(ellipseIn: CGRect(x: -rx, y: -ry, width: rx * 2, height: ry * 2), transform: &t)
}

// 身体：吻端在右，背鳍在上，尾鳍在左
let body = CGMutablePath()
body.move(to: CGPoint(x: 872, y: 505))
body.addCurve(to: CGPoint(x: 566, y: 372), control1: CGPoint(x: 802, y: 402), control2: CGPoint(x: 692, y: 370))
body.addLine(to: CGPoint(x: 556, y: 371))
body.addCurve(to: CGPoint(x: 468, y: 246), control1: CGPoint(x: 546, y: 328), control2: CGPoint(x: 512, y: 258))
body.addCurve(to: CGPoint(x: 448, y: 372), control1: CGPoint(x: 438, y: 298), control2: CGPoint(x: 438, y: 348))
body.addCurve(to: CGPoint(x: 236, y: 468), control1: CGPoint(x: 376, y: 392), control2: CGPoint(x: 292, y: 422))
body.addCurve(to: CGPoint(x: 136, y: 418), control1: CGPoint(x: 194, y: 450), control2: CGPoint(x: 166, y: 426))
body.addCurve(to: CGPoint(x: 212, y: 500), control1: CGPoint(x: 194, y: 442), control2: CGPoint(x: 204, y: 480))
body.addCurve(to: CGPoint(x: 148, y: 580), control1: CGPoint(x: 198, y: 528), control2: CGPoint(x: 186, y: 566))
body.addCurve(to: CGPoint(x: 240, y: 522), control1: CGPoint(x: 176, y: 592), control2: CGPoint(x: 216, y: 542))
body.addCurve(to: CGPoint(x: 520, y: 596), control1: CGPoint(x: 320, y: 568), control2: CGPoint(x: 420, y: 600))
body.addCurve(to: CGPoint(x: 872, y: 505), control1: CGPoint(x: 702, y: 582), control2: CGPoint(x: 806, y: 548))
body.closeSubpath()

ctx.setFillColor(rgb(0.06, 0.10, 0.13))
ctx.addPath(body)
ctx.fillPath()

// 灰色鞍斑（背鳍后方）
ctx.setFillColor(rgb(0.42, 0.50, 0.55, 0.85))
ctx.addPath(ellipse(center: CGPoint(x: 392, y: 400), rx: 92, ry: 26, degrees: 10))
ctx.fillPath()

// 白腹
let belly = CGMutablePath()
belly.move(to: CGPoint(x: 820, y: 516))
belly.addCurve(to: CGPoint(x: 342, y: 540), control1: CGPoint(x: 700, y: 568), control2: CGPoint(x: 466, y: 570))
belly.addCurve(to: CGPoint(x: 566, y: 508), control1: CGPoint(x: 436, y: 518), control2: CGPoint(x: 502, y: 506))
belly.addCurve(to: CGPoint(x: 820, y: 516), control1: CGPoint(x: 700, y: 500), control2: CGPoint(x: 776, y: 502))
belly.closeSubpath()
ctx.setFillColor(rgb(0.98, 0.99, 1.0))
ctx.addPath(belly)
ctx.fillPath()

// 白眼斑
ctx.setFillColor(rgb(0.98, 0.99, 1.0))
ctx.addPath(ellipse(center: CGPoint(x: 762, y: 462), rx: 62, ry: 33, degrees: -9))
ctx.fillPath()

// 眼睛
ctx.setFillColor(rgb(0.06, 0.10, 0.13))
ctx.addPath(ellipse(center: CGPoint(x: 798, y: 468), rx: 10, ry: 10, degrees: 0))
ctx.fillPath()

guard let image = ctx.makeImage() else {
    FileHandle.standardError.write(Data("makeImage 失败\n".utf8))
    exit(1)
}
let outPath = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "icon-1024.png"
guard let dest = CGImageDestinationCreateWithURL(URL(fileURLWithPath: outPath) as CFURL, "public.png" as CFString, 1, nil) else {
    FileHandle.standardError.write(Data("建不出 PNG 输出\n".utf8))
    exit(1)
}
CGImageDestinationAddImage(dest, image, nil)
if !CGImageDestinationFinalize(dest) {
    FileHandle.standardError.write(Data("写 PNG 失败\n".utf8))
    exit(1)
}
SWIFT

echo "画图标…"
swiftc -swift-version 5 -O -target "$(uname -m)-apple-macosx13.0" -o "$TMP/render" "$TMP/render.swift"
"$TMP/render" "$TMP/icon-1024.png"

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
