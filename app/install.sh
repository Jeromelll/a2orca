#!/bin/bash
# 编译并装到 /Applications/A2Orca.app，然后启动。
# 已装过就先让旧实例退出再替换（同一个 Bundle ID，不要并存两份）。
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
NAME="A2Orca"
SOURCE="$ROOT/dist/$NAME.app"
TARGET="/Applications/$NAME.app"

echo "1/3 编译"
"$ROOT/app/build.sh"

if [ -d "$TARGET" ]; then
  echo "2/3 旧版本在跑的话先退出"
  # 不走 osascript：那会让终端向系统申请「控制 A2Orca」的 AppleEvents 权限，不值得。
  for _ in $(seq 1 20); do
    pgrep -f "$TARGET/Contents/MacOS/$NAME" >/dev/null 2>&1 || break
    sleep 0.2
  done
  if pgrep -f "$TARGET/Contents/MacOS/$NAME" >/dev/null 2>&1; then
    pkill -f "$TARGET/Contents/MacOS/$NAME" >/dev/null 2>&1 || true
    sleep 0.3
  fi
  rm -rf "$TARGET"
else
  echo "2/3 首次安装"
fi

if ! ditto "$SOURCE" "$TARGET" 2>/dev/null; then
  echo "写不进 /Applications（当前用户不是管理员？）：$TARGET" >&2
  echo "可以先手动把 $SOURCE 拖到 /Applications，或者用 sudo ditto \"$SOURCE\" \"$TARGET\"" >&2
  exit 1
fi
echo "   已安装：$TARGET"

echo "3/3 启动"
open "$TARGET"

cat <<'TXT'

接下来要在系统里做两件事（App 自己不能代劳）：

1. 辅助功能（读选中文字）
   第一次按 ⌥⌘O 时会自己弹系统提示；也可以点菜单栏图标 →「权限…」→「去授权」。
   系统设置 → 隐私与安全性 → 辅助功能 → 打开 A2Orca。
   授权后不用重启 App，直接重按热键。

2. 屏幕录制（框选截图）
   第一次按 ⌥⇧⌘S 时会自己弹系统提示；也可以从「权限…」里点「请求屏幕录制权限」。
   系统设置 → 隐私与安全性 → 屏幕录制 → 打开 A2Orca。
   系统会要求退出并重新打开 App 才生效（macOS 对屏幕录制的要求，不是 App 的行为）。

热键：
  选中文字派活    ⌥⌘O
  框选截图派活    ⌥⇧⌘S
  改键：菜单栏图标 →「设置…」（改完立即生效）

第一次用建议先跑：
  /Applications/A2Orca.app/Contents/MacOS/A2Orca --self-check
TXT
