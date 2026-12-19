#!/bin/bash
# 可复跑的 AppShot 窗口文字评测：旧版 vs 新版 AX vs AX+OCR（+ 可选本机视觉模型）。
# 只读 AX / screencapture / Vision OCR；窗口用 `open -g` 后台打开，不抢前台、不激活。
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
FIXTURE_DIR="$ROOT/test/fixtures/ax-eval"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/a2orca-ax-eval.XXXXXX")"
WITH_VISION=1
OUT_JSON="$ROOT/docs/ax-eval-results.json"
OUT_MD="$ROOT/docs/ax-eval-report.md"
if [ "${A2ORCA_EVAL_NO_VISION:-0}" = "1" ]; then WITH_VISION=0; fi
while [ $# -gt 0 ]; do
  case "$1" in
    --no-vision) WITH_VISION=0; shift ;;
    --with-vision) WITH_VISION=1; shift ;;
    --out-json) OUT_JSON="$2"; shift 2 ;;
    --out-md) OUT_MD="$2"; shift 2 ;;
    --help)
      echo "用法：scripts/ax-eval.sh [--no-vision] [--out-json <path>] [--out-md <path>]"
      exit 0 ;;
    *) echo "未知参数：$1" >&2; exit 2 ;;
  esac
done

cleanup() {
  # 关闭本次由脚本后台打开的测试窗口（只按唯一 fixture 标题定位）
  for spec in "${OPENED_SPECS[@]:-}"; do
    [ -z "$spec" ] && continue
    IFS='|' read -r bundle title <<< "$spec"
    "$TMP/ax-eval" --name cleanup --bundle "$bundle" --title-contains "$title" --close-only >/dev/null 2>&1 || true
  done
  # 只结束后台新拉起且开测前不存在的 fixture App 进程
  for pid in "${LAUNCHED_PIDS[@]:-}"; do
    [ -z "$pid" ] && continue
    kill "$pid" >/dev/null 2>&1 || true
  done
  rm -rf "$TMP"
}
trap cleanup EXIT

echo "== 编译评测采集器 =="
swiftc -swift-version 5 -O \
  "$ROOT/app/Sources/Permissions.swift" \
  "$ROOT/app/Sources/SelectionReader.swift" \
  "$ROOT/app/Sources/BotCatalog.swift" \
  "$ROOT/app/Sources/Settings.swift" \
  "$ROOT/app/Sources/AXWindowText.swift" \
  "$ROOT/app/Sources/WindowEnrichment.swift" \
  "$ROOT/scripts/ax-eval/main.swift" \
  -o "$TMP/ax-eval" || exit 1

frontmost() {
  /usr/bin/python3 -c 'from AppKit import NSWorkspace; a=NSWorkspace.sharedWorkspace().frontmostApplication(); print((a.bundleIdentifier() if a else "none") or "none")' 2>/dev/null || echo unknown
}
FRONT_BEFORE="$(frontmost)"

OPENED_SPECS=()
LAUNCHED_PIDS=()
pid_list() { pgrep -f "$1" 2>/dev/null | tr '\n' ' ' || true; }
record_new_pids() { # beforePids pattern
  local before="$1" pattern="$2" now p
  now="$(pid_list "$pattern")"
  for p in $now; do
    case " $before " in *" $p "*) ;; *) LAUNCHED_PIDS+=("$p") ;; esac
  done
}

ensure_window() { # bundle title appPattern launchCmd...
  local bundle="$1" title="$2" pattern="$3"
  shift 3
  if "$TMP/ax-eval" --name check --bundle "$bundle" --title-contains "$title" --check 2>/dev/null | grep -q '"found":true'; then
    return 0
  fi
  local before
  before="$(pid_list "$pattern")"
  open -g "$@" >/dev/null 2>&1 || true
  OPENED_SPECS+=("$bundle|$title")
  sleep 0.5
  record_new_pids "$before" "$pattern"
  for _ in $(seq 1 40); do
    if "$TMP/ax-eval" --name check --bundle "$bundle" --title-contains "$title" --check 2>/dev/null | grep -q '"found":true'; then
      record_new_pids "$before" "$pattern"
      return 0
    fi
    sleep 0.2
  done
  record_new_pids "$before" "$pattern"
  echo "警告：未等到窗口 $bundle / $title" >&2
  return 1
}

echo "== 准备固定样例窗口（后台打开，不抢前台） =="
if "$TMP/ax-eval" --name check --bundle com.stablyai.orca --title-contains "Orca" --check 2>/dev/null | grep -q '"found":true'; then
  :
else
  echo "警告：未找到 Orca 主窗口（com.stablyai.orca / Orca），跳过自动启动以免抢前台" >&2
fi
ensure_window com.apple.Safari "AX-EVAL-WEB-2026" "/Safari.app/Contents/MacOS/Safari" -a Safari "$FIXTURE_DIR/webpage.html" || true
ensure_window com.apple.Preview "AX-EVAL-PDF-2026" "/Preview.app/Contents/MacOS/Preview" -a Preview "$FIXTURE_DIR/AX-EVAL-PDF-2026.pdf" || true
ensure_window com.apple.TextEdit "AX-EVAL-NOTES-2026" "/TextEdit.app/Contents/MacOS/TextEdit" -a TextEdit "$FIXTURE_DIR/AX-EVAL-NOTES-2026.txt" || true
ensure_window com.apple.finder "ax-eval" "/Finder.app/Contents/MacOS/Finder" "$FIXTURE_DIR" || true

RAW_ARRAY="$TMP/raw.json"
printf '[' > "$RAW_ARRAY"
first=1
run_sample() { # name bundle title
  local name="$1" bundle="$2" title="$3"
  local out="$TMP/$name.json"
  local vision_flag=""
  if [ "$WITH_VISION" = "1" ]; then vision_flag="--with-vision"; fi
  "$TMP/ax-eval" --name "$name" --bundle "$bundle" --title-contains "$title" \
    --screenshot-out "$TMP/${name}.png" $vision_flag > "$out" 2>"$TMP/${name}.err" || true
  if [ ! -s "$out" ]; then
    echo "{\"name\":\"$name\",\"ok\":false,\"error\":\"collector_failed\"}" > "$out"
  fi
  if [ "$first" = "1" ]; then first=0; else printf ',' >> "$RAW_ARRAY"; fi
  cat "$out" >> "$RAW_ARRAY"
  echo "  collected $name"
}
echo "== 采集 5 个真实窗口 =="
run_sample orca com.stablyai.orca "Orca"
run_sample web com.apple.Safari "AX-EVAL-WEB-2026"
run_sample pdf com.apple.Preview "AX-EVAL-PDF-2026"
run_sample notes com.apple.TextEdit "AX-EVAL-NOTES-2026"
run_sample finder com.apple.finder "ax-eval"
printf ']' >> "$RAW_ARRAY"

FRONT_AFTER="$(frontmost)"
echo "== 计算指标并落盘 =="
python3 "$ROOT/scripts/ax-eval-report.py" "$RAW_ARRAY" "$OUT_JSON" "$OUT_MD"
REPORT_RC=$?
echo "frontmost before=$FRONT_BEFORE after=$FRONT_AFTER"
if [ "$FRONT_BEFORE" != "$FRONT_AFTER" ]; then
  echo "ERROR: 评测过程改变了前台 App（应始终不抢前台）" >&2
  exit 1
fi
if [ "$REPORT_RC" -ne 0 ]; then
  exit 1
fi
echo "完成：$OUT_JSON / $OUT_MD / docs/ax-eval-orca-before-after.md"
