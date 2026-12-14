#!/bin/bash
# 建一次、长期复用的自签代码签名身份「A2Orca Self-Signed」。
#
# 为什么值得：ad-hoc 签名每次重编译 cdhash 都变，macOS 的 TCC（辅助功能 / 屏幕录制）
# 会把新包当成另一个程序，升一次级就要重新授权一次。固定证书之后，A2Orca.app 的
# designated requirement 写的是这张证书的指纹，重编译、重装都不变。
#
# 幂等：已经有好用的身份就直接跳过。全程不需要管理员——只写当前用户的登录钥匙串，
# 不碰系统钥匙串、不 sudo、不写 TCC 数据库。
#
# 用法：
#   app/make-signing-identity.sh            建（已存在且可用就跳过）
#   app/make-signing-identity.sh --check    只查身份是否存在，不触碰私钥、不触发钥匙串弹窗（0=存在，1=不存在）
#   app/make-signing-identity.sh --dry-run  只生成证书和 p12 并打印属性，不导入钥匙串
set -euo pipefail

IDENTITY="A2Orca Self-Signed"
MODE="create"

usage() {
  sed -n '2,15p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
}

while [ $# -gt 0 ]; do
  case "$1" in
    --check)
      MODE="check"
      shift
      ;;
    --dry-run)
      MODE="dry"
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "不认识的参数：$1" >&2
      exit 2
      ;;
  esac
done

for tool in openssl security codesign; do
  if ! command -v "$tool" >/dev/null 2>&1; then
    echo "缺 ${tool}：Command Line Tools 里应该自带，检查 PATH" >&2
    exit 2
  fi
done

identity_listing() { security find-identity -p codesigning 2>/dev/null || true; }
has_identity() { identity_listing | grep -qF "\"$IDENTITY\""; }

# 真签一次小二进制。find-identity 能列出证书不代表私钥能用：私钥的 ACL 没放行时
# codesign 报 errSecInternalComponent（GUI 环境下是一个要点「始终允许」的钥匙串弹窗）。
# 打印「退出码|输出」，不在主流程里 exit，让调用方决定怎么解释。
probe_sign() {
  local dir out rc=0
  dir="$(mktemp -d "${TMPDIR:-/tmp}/a2orca-sign-probe.XXXXXX")"
  if ! cp /usr/bin/true "$dir/probe" 2>/dev/null; then
    rm -rf "$dir"
    printf '255|拷不动 /usr/bin/true，没法自测签名\n'
    return 0
  fi
  out="$(codesign -f -s "$IDENTITY" "$dir/probe" 2>&1)" || rc=$?
  rm -rf "$dir"
  printf '%s|%s\n' "$rc" "$(printf '%s' "$out" | tr '\n' ' ')"
}

describe_identity() {
  identity_listing | grep -F "\"$IDENTITY\"" | sed 's/^ */    /'
}

# ---- 已有身份：查，不重建 -------------------------------------------------

if has_identity; then
  if [ "$MODE" = "check" ]; then
    # --check 严格只读：绝不对探针调用 codesign 访问私钥，防止私钥 ACL 未放行时触发钥匙串弹窗打扰。
    echo "✓ 已存在签名身份：$IDENTITY"
    describe_identity
    echo "（--check：只检查身份是否存在，不触碰私钥，不触发钥匙串弹窗）"
    exit 0
  fi
  result="$(probe_sign)"
  rc="${result%%|*}"
  if [ "$rc" = "0" ]; then
    echo "✓ 已有可用的签名身份：$IDENTITY"
    describe_identity
    echo "跳过创建：身份已存在且能用，重建只会让 TCC 认不出旧授权。"
    exit 0
  fi
  echo "！钥匙串里已经有「${IDENTITY}」，但 codesign 现在签不了（exit ${rc}）。"
  echo "  报错：${result#*|}"
  echo "  这是私钥 ACL 没过，不是证书坏了：codesign 第一次用这张私钥时，macOS 会弹"
  echo "  「codesign 想要使用钥匙串中的密钥」——等主人在弹窗里点「始终允许」。"
  echo "  也可能是 login 钥匙串锁着：先解锁钥匙串再跑一次，别重建身份。"
  echo "  点完「始终允许」再跑本脚本，应该就是 ✓。"
  exit 1
fi

if [ "$MODE" = "check" ]; then
  echo "· 还没有「${IDENTITY}」这个签名身份（app/build.sh 现在只能退回 ad-hoc）。"
  echo "  建一个：app/make-signing-identity.sh"
  exit 1
fi

# ---- 新建 -----------------------------------------------------------------

WORK="$(mktemp -d "${TMPDIR:-/tmp}/a2orca-sign.XXXXXX")"
chmod 700 "$WORK"
cleanup() { rm -rf "$WORK"; }
trap cleanup EXIT

# 用配置文件而不是 -addext：LibreSSL / OpenSSL 3 / OpenSSL 4 都认 [req] + x509_extensions。
cat > "$WORK/openssl.cnf" <<'CNF'
[req]
distinguished_name = dn
prompt = no
x509_extensions = leaf

[dn]
CN = A2Orca Self-Signed

[leaf]
basicConstraints = critical,CA:false
keyUsage = critical,digitalSignature
extendedKeyUsage = critical,codeSigning
subjectKeyIdentifier = hash
CNF

echo "生成自签证书（10 年，只用于本机签名）…"
openssl req -x509 -newkey rsa:2048 -sha256 -days 3650 -nodes \
  -keyout "$WORK/key.pem" -out "$WORK/cert.pem" -config "$WORK/openssl.cnf" >/dev/null 2>&1

echo "证书属性："
openssl x509 -in "$WORK/cert.pem" -noout -subject -dates -ext keyUsage,extendedKeyUsage 2>/dev/null | sed 's/^/    /'

if [ "$MODE" = "dry" ]; then
  echo "（--dry-run：证书和私钥只生成在临时目录里，没有导入钥匙串，退出后即删除。）"
  exit 0
fi

P12PASS="$(openssl rand -hex 16)"
# -legacy：OpenSSL 3 起 pkcs12 默认用 AES-256/PBKDF2，Security.framework 读不了，
# 导入会报 MAC 校验失败。老版本 openssl 没有这个开关，所以先探一下。
P12_EXTRA=()
if openssl pkcs12 -help 2>&1 | grep -q -- '-legacy'; then P12_EXTRA=(-legacy); fi
openssl pkcs12 -export -inkey "$WORK/key.pem" -in "$WORK/cert.pem" \
  -name "$IDENTITY" -out "$WORK/identity.p12" -passout "pass:$P12PASS" \
  "${P12_EXTRA[@]}" >/dev/null 2>&1

KEYCHAIN="$(security default-keychain -d user | tr -d '"' | xargs)"
if [ -z "$KEYCHAIN" ] || [ ! -f "$KEYCHAIN" ]; then
  echo "找不到默认用户钥匙串（security default-keychain -d user 给的是「${KEYCHAIN}」）" >&2
  exit 2
fi

echo "导入 ${KEYCHAIN}（私钥只放行 /usr/bin/codesign，不需要管理员）…"
security import "$WORK/identity.p12" -k "$KEYCHAIN" -P "$P12PASS" -T /usr/bin/codesign >/dev/null

if ! has_identity; then
  echo "导入完成，但 find-identity -p codesigning 里还是没有「${IDENTITY}」。" >&2
  echo "查两件事：证书的 extendedKeyUsage 是不是 codeSigning；$KEYCHAIN 有没有锁着。" >&2
  exit 2
fi

result="$(probe_sign)"
rc="${result%%|*}"
if [ "$rc" = "0" ]; then
  echo "✓ 完成：$IDENTITY 已可用，app/build.sh 以后会默认用它签名。"
  describe_identity
  exit 0
fi

echo "！证书和私钥已经导入，但 codesign 第一次用这张私钥还没放行（exit ${rc}）。"
echo "  报错：${result#*|}"
echo "  → 等主人在钥匙串弹窗里点「始终允许」（弹窗文案：codesign 想要使用钥匙串中的密钥）。"
echo "    这次不算建好：在那之前 app/build.sh 会退回 ad-hoc 并警告。"
echo "    点完「始终允许」再跑一次本脚本即可（不会重建身份）。"
exit 1
