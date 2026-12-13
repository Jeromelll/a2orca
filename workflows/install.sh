#!/bin/bash
# 把 dist/ 里的两个 Automator 动作装进 ~/Library/Services 并注册。
# 默认只装不勾：启用哪个、绑什么键由你在系统设置里定。
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DIST="$ROOT/dist"
ENABLE=0
SERVICES="$HOME/Library/Services"
LSREGISTER="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"

usage() {
  cat <<'TXT'
用法：workflows/install.sh [--enable] [--dist <目录>]

  默认：生成（若 dist 不存在）并拷贝两个 .workflow 到 ~/Library/Services，
        建好 ~/.local/bin/a2orca 链接，注册服务，然后打印勾选与绑键步骤。
  --enable：额外写 pbs NSServicesStatus 里这两项（不是在系统设置里勾）。
  --dist <目录>：从别的工作流目录安装（默认 <仓库>/dist）。
TXT
}

while [ $# -gt 0 ]; do
  case "$1" in
    --enable) ENABLE=1; shift ;;
    --dist)
      [ $# -ge 2 ] || { echo "！--dist 需要一个目录" >&2; exit 1; }
      DIST="$2"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "！不认识的参数：$1" >&2; usage; exit 1 ;;
  esac
done

if [ ! -d "$DIST" ]; then
  echo "生成工作流到 $DIST"
  node "$ROOT/workflows/gen.mjs" --out "$DIST"
fi

WORKFLOWS=()
while IFS= read -r wf; do
  WORKFLOWS+=("$wf")
done < <(find "$DIST" -maxdepth 1 -name '*.workflow' -print | sort)
if [ "${#WORKFLOWS[@]}" -eq 0 ]; then
  echo "！$DIST 里没有 .workflow，先跑 node workflows/gen.mjs" >&2
  exit 1
fi

mkdir -p "$HOME/.local/bin"
ln -sf "$ROOT/bridge/a2orca" "$HOME/.local/bin/a2orca"
chmod +x "$ROOT/bridge/a2orca"
echo "命令：$HOME/.local/bin/a2orca -> $ROOT/bridge/a2orca"

mkdir -p "$SERVICES"
for wf in "${WORKFLOWS[@]}"; do
  name="$(basename "$wf")"
  rm -rf "$SERVICES/$name"
  cp -R "$wf" "$SERVICES/$name"
  "$LSREGISTER" -f "$SERVICES/$name" >/dev/null 2>&1 || true
  echo "已装：$SERVICES/$name"
done

if [ "$ENABLE" -eq 1 ]; then
  # 只动这两项，其它服务状态原样保留。键名格式是 macOS 对工作流服务的惯例。
  defaults write pbs NSServicesStatus \
    -dict-add "(null) - 向 Orca 提问 - runWorkflowAsService" \
    '{enabled_context_menu = 1; enabled_services_menu = 1;}'
  defaults write pbs NSServicesStatus \
    -dict-add "(null) - 发送到 Orca - runWorkflowAsService" \
    '{enabled_context_menu = 1; enabled_services_menu = 1;}'
  echo
  echo "已写入 pbs NSServicesStatus 两项。若菜单里还没出现，注销重登一次。"
else
  cat <<'TXT'

还没勾选启用。手动两步：
  1. 系统设置 → 键盘 → 键盘快捷键 → 服务
     - 「文本」里勾上「向 Orca 提问」
     - 「文件与文件夹」里勾上「发送到 Orca」
  2. 同一页给它们绑键（右边「添加快捷键」）。
     「向 Orca 提问」用起来是：选中文字 → 按你绑的键 → 直接进 Orca。

想绕过界面直接启用：workflows/install.sh --enable
TXT
fi
