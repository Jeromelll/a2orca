#!/bin/bash
# 编译并装到 /Applications/A2Orca.app，然后启动。
# 已装过就先让旧实例退出再替换（同一个 Bundle ID，不要并存两份）。
# 装完把构建副本从 LaunchServices 注销并删掉：仓库里不要留任何 .app，
# 否则 Launchpad 会把「编译产物」也当成一个应用，出现好几个 A2Orca。
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

# 按 triggerShortcut 原始值给出提示文案。bash 3.2 会把紧贴变量名的非 ASCII 字节并入变量名，
# 在 set -u 下报 unbound variable，所以变量一律写 ${raw} 形式。
trigger_shortcut_display() {
  local raw="${1:-}"
  case "$raw" in
    ""|double-option) printf '%s\n' "双击 ⌥（连按两下 Option）" ;;
    double-command) printf '%s\n' "双击 ⌘（连按两下 Command）" ;;
    double-control) printf '%s\n' "双击 ⌃（连按两下 Control）" ;;
    double-shift) printf '%s\n' "双击 ⇧（连按两下 Shift）" ;;
    *) printf '%s\n' "${raw}（可在 Orca 面板或控制台修改）" ;;
  esac
}

# 读取 triggerShortcut 原始字符串。defaults read 会把非 ASCII 转义成 \uXXXX（如 \u2325P），
# 所以把偏好域导出成 XML plist 再用 plutil 取原生字符串；缺失或读不到就返回空，由调用方回退默认。
trigger_shortcut_raw() {
  local source="${1:-com.onorca.entry}"
  defaults export "$source" - 2>/dev/null | plutil -extract triggerShortcut raw -o - - 2>/dev/null || true
}

# 自测入口：只输出唤起快捷键文案，不编译、不安装（供 verify.sh 回归）。
# --print-trigger-display <raw> 直接给值；--print-trigger-from-pref <plist路径或偏好域> 走真实 plist 读取。
if [ "${1:-}" = "--print-trigger-display" ]; then
  trigger_shortcut_display "${2:-}"
  exit 0
fi
if [ "${1:-}" = "--print-trigger-from-pref" ]; then
  trigger_shortcut_display "$(trigger_shortcut_raw "${2:-}")"
  exit 0
fi
NAME="A2Orca"
SOURCE="$ROOT/app/.build/$NAME.app"
TARGET="/Applications/$NAME.app"
LEGACY="$ROOT/dist/$NAME.app"
LSREGISTER="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"

lsregister() { # 没有 lsregister 就跳过，别让安装失败
  if [ -x "$LSREGISTER" ]; then "$LSREGISTER" "$@"; fi
}

echo "1/4 编译"
"$ROOT/app/build.sh"

# 老流程把产物放在仓库根的 dist/，这里顺手清掉，免得旧副本继续被索引。
if [ -d "$LEGACY" ]; then
  echo "2/4 清掉旧流程留下的构建副本"
  # 没登记过的包，lsregister 会回一句 "failed to scan ... from spotlight"，属于噪音。
  lsregister -u "$LEGACY" 2>/dev/null || true
  rm -rf "$LEGACY"
  echo "   已注销并删除：$LEGACY"
else
  echo "2/4 没有旧流程留下的 dist 副本"
fi

# 旧包的签名身份（designated requirement）。TCC 认的是签名不是包路径：
# 身份变了（例如从固定证书退回 ad-hoc）就要在系统设置里删掉旧条目重勾。
OLD_REQUIREMENT=""
if [ -d "$TARGET" ]; then
  OLD_REQUIREMENT="$(codesign -dr - "$TARGET" 2>/dev/null | sed -n -e 's/^# *designated => //p' -e 's/^designated => //p')"
fi

if [ -d "$TARGET" ]; then
  echo "3/4 旧版本在跑的话先退出，再替换"
  # 不走 osascript：那会让终端向系统申请「控制 A2Orca」的 AppleEvents 权限，不值得。
  # 先发 TERM 再等，不是先空等几秒——旧写法先 dry-loop 4 秒才发信号，每次都白等。
  if pgrep -f "$TARGET/Contents/MacOS/$NAME" >/dev/null 2>&1; then
    pkill -TERM -f "$TARGET/Contents/MacOS/$NAME" >/dev/null 2>&1 || true
    for _ in $(seq 1 25); do
      pgrep -f "$TARGET/Contents/MacOS/$NAME" >/dev/null 2>&1 || break
      sleep 0.2
    done
  fi
  if pgrep -f "$TARGET/Contents/MacOS/$NAME" >/dev/null 2>&1; then
    echo "   SIGTERM 等了 5 秒没退，改用 SIGKILL"
    pkill -KILL -f "$TARGET/Contents/MacOS/$NAME" >/dev/null 2>&1 || true
    for _ in $(seq 1 15); do
      pgrep -f "$TARGET/Contents/MacOS/$NAME" >/dev/null 2>&1 || break
      sleep 0.2
    done
  fi
  if pgrep -f "$TARGET/Contents/MacOS/$NAME" >/dev/null 2>&1; then
    echo "旧版 A2Orca 还在跑（pid $(pgrep -f "$TARGET/Contents/MacOS/$NAME" | tr '\n' ' ')），不敢删正在用的包。" >&2
    echo "先手动退出 A2Orca，再重跑：app/install.sh" >&2
    exit 1
  fi
  rm -rf "$TARGET"
else
  echo "3/4 首次安装"
fi

if ! ditto "$SOURCE" "$TARGET" 2>/dev/null; then
  echo "写不进 /Applications（当前用户不是管理员？）：$TARGET" >&2
  echo "可以先手动把 $SOURCE 拖到 /Applications，或者用 sudo ditto \"$SOURCE\" \"$TARGET\"" >&2
  exit 1
fi
echo "   已安装：$TARGET"

NEW_REQUIREMENT="$(codesign -dr - "$TARGET" 2>/dev/null | sed -n -e 's/^# *designated => //p' -e 's/^designated => //p')"
if [ -n "$OLD_REQUIREMENT" ] && [ "$OLD_REQUIREMENT" != "$NEW_REQUIREMENT" ]; then
  cat <<REQ
   签名身份变了（TCC 记的是签名，不是包路径）：
     旧：$OLD_REQUIREMENT
     新：$NEW_REQUIREMENT
   系统设置里现在那条 A2Orca 是旧包留下的，勾了也不生效：
     隐私与安全性 → 辅助功能 / 屏幕录制 → 选中 A2Orca → 点「−」删掉
     → 打开引导窗口，用它下面的「去授权」重新加一次。
   这是最后一次：以后只要签名身份还是 A2Orca Self-Signed，重编译、重装都不用重新授权。
REQ
fi

# 关键一步：构建副本先注销再删掉，Launchpad / 聚焦只会看到 /Applications 这一份。
if [ -d "$SOURCE" ]; then
  lsregister -u "$SOURCE" 2>/dev/null || true
  rm -rf "$SOURCE"
  echo "   已注销并删除构建副本：$SOURCE"
fi
lsregister -f "$TARGET" || true

# 自检也顺手跑一次，装完就知道环境对不对
if ! "$TARGET/Contents/MacOS/$NAME" --self-check >/dev/null 2>&1; then
  echo "警告：安装后的二进制 --self-check 没通过，手动跑一次看细节：" >&2
  echo "  $TARGET/Contents/MacOS/$NAME --self-check" >&2
fi

echo "4/4 启动"
# 从任何 Orca 终端或 worker 执行安装时，在子 shell 里彻底清除全部非白名单 ORCA_* 变量
# （含调度/会话/配对/pane/token 等全部已知及未来新增键，只保留 ORCA_CLI_COMMAND 与 ORCA_BIN）
# 再拉起 App，防止 A2Orca.app 继承 worker 身份或远程环境配置。
(
  unset \
    ORCA_TERMINAL_HANDLE \
    ORCA_RUN_ID \
    ORCA_DISPATCH_ID \
    ORCA_TASK_ID \
    ORCA_SESSION_ID \
    ORCA_AGENT_SESSION_ID \
    ORCA_CALLER_HANDLE \
    ORCA_PANE_KEY \
    ORCA_ENVIRONMENT \
    ORCA_PAIRING_CODE \
    ORCA_REMOTE_PAIRING \
    ORCA_USER_DATA_PATH \
    ORCA_STRUCTURED_SESSION \
    ORCA_AGENT_SESSION_SPAWN_TOKEN \
    ORCA_BOT_TOOLS_TOKEN \
    ORCA_MCP_TOKEN
  for var in $(compgen -v ORCA_ 2>/dev/null || true); do
    case "$var" in
      ORCA_CLI_COMMAND|ORCA_BIN) ;;
      *) unset "$var" ;;
    esac
  done
  # 静默后台拉起（-g 不抢焦点，--background 不弹主窗口；3.0.0 起默认无感驻留不显示 Dock 图标）
  exec open -g -a "$TARGET" --args --background
)

# 文案按当前配置的唤起快捷键生成（不写死双击 ⌥）：读取 com.onorca.entry 的 triggerShortcut 偏好，缺省回退默认双击 ⌥。
TRIGGER_SHORTCUT_RAW="$(trigger_shortcut_raw)"
TRIGGER_SHORTCUT_DISPLAY="$(trigger_shortcut_display "$TRIGGER_SHORTCUT_RAW")"

cat <<TXT

接下来要在系统里做两件事（App 自己不能代劳）：

1. 辅助功能（读取选中文字；选择双击修饰键时同时用于快捷键监听）
   在 Orca 右侧栏 A2Orca 插件面板或独立控制台点「去授权」，或系统设置 → 隐私与安全性 → 辅助功能 → 打开 A2Orca。
   授权后自动重挂监听即时生效，不用重启 App。

2. 屏幕录制（AppShot 窗口截图与无选字框选截图）
   在 Orca 插件面板或控制台点「去授权」，或系统设置 → 隐私与安全性 → 屏幕录制 → 打开 A2Orca。
   这一项 macOS 要求退出并重新打开 App 才生效，不是 App 自己的行为。

当前唤起快捷键：${TRIGGER_SHORTCUT_DISPLAY}
主操作：
  按下当前唤起快捷键派活；默认附带当前窗口截图（AppShot），有选字一并附带强调
  面板内可点「框选」替换或「×」移除；Enter 新建会话 · ⌘Enter 复用入口（可在插件/控制台切换） · ⇧Enter 换行 · Esc 取消

3.0.0 默认无感后台驻留（--background，不弹主窗口、不抢焦点、默认不在 Dock 显示图标）：
  - 推荐在 Orca 侧边栏「A2Orca」原生插件面板统一查看真实权限、启停 Helper、改设置与重发历史台账
  - 也随时可通过菜单栏图标，或在终端运行以下命令打开独立控制台窗口（可在设置里重新开启 Dock 图标）：
    - /Applications/A2Orca.app/Contents/MacOS/A2Orca --show
    - 或 open -a A2Orca
关掉控制台窗口（红叉或 ⌘W）仅隐藏窗口，不退出进程，后台继续监听当前唤起快捷键。

Launchpad 里应该只有一个 A2Orca（就是 /Applications 这份）。
仓库里不会再有 .app：构建副本在 app/.build/（点开头，不参与索引），装完就删。

签名：正常用固定的自签身份「A2Orca Self-Signed」（app/make-signing-identity.sh 建的）。
同一个身份重编译重装，TCC 授权会延续，升级不用重新勾。
如果你在换包前就授权过老版本：系统设置里那条 A2Orca 是旧包留下的，删掉它，
再用引导窗口的「去授权」重新加一次——这是最后一次，之后重编译重装都不必再授权。
如果构建时警告「退回 ad-hoc」，先跑一次 app/make-signing-identity.sh（可能要主人在
钥匙串弹窗点一次「始终允许」）；否则每次升级后都要把系统设置里旧的 A2Orca 删掉再重勾。

Orca 原生插件（orca-plugin/）安装与审批步骤请见 docs/v2-app.md。
TXT
