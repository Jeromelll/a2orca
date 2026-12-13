#!/bin/bash
set -euo pipefail

EXT_ID="enpglegfekldjaiagkkoofkcglhmidoc"
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
HOST_JS="$ROOT/native/host.js"
HOST_SH="$ROOT/native/host.sh"
DIR="$HOME/Library/Application Support/Google/Chrome/NativeMessagingHosts"
MANIFEST="$DIR/com.onorca.select.json"

chmod +x "$HOST_JS" "$HOST_SH"
mkdir -p "$DIR"

cat > "$MANIFEST" <<JSON
{
  "name": "com.onorca.select",
  "description": "Orca 划词桥",
  "path": "$HOST_SH",
  "type": "stdio",
  "allowed_origins": ["chrome-extension://$EXT_ID/"]
}
JSON

echo "已写入：$MANIFEST"
echo
echo "下一步："
echo "1. Chrome 打开 chrome://extensions，开启开发者模式，加载已解压的扩展：$ROOT/extension"
echo "2. 确认加载后的扩展 ID 是 ${EXT_ID}（不是的话，清单里的 key 没生效）"
echo "3. 在任意网页选中文字，点跳出来的 Orca 按钮试一次"
