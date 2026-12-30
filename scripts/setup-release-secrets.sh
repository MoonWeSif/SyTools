#!/bin/zsh
# 把发版要用的密钥存进 GitHub（仓库的 release 环境，加密保存，存进去后谁都看不到原文）。
# 用法：scripts/setup-release-secrets.sh [证书.p12] [AuthKey_XXXXXXXXXX.p8]
# .p12 从「钥匙串访问」导出：可以是「Developer ID Application」证书（带私钥），也可以只是它的私钥
# （本机的证书在「系统」钥匙串、私钥在「登录」钥匙串，只能导出私钥），缺的证书由脚本补上。
# 不写文件名时，用「下载」里最新的那个。存之前先在本机验证能不能用；密码不会显示，也不会写到任何文件里。
# 证书换新（2028-01-10 到期）或密钥重建后，再运行一次就会覆盖旧的。
set -euo pipefail
cd "$(dirname "$0")/.."

TEAM=2C345V8J42
PROFILE_NAME="SyTools Developer ID"
ENVIRONMENT=release
fail() { print -r -- "✘ $1" >&2; exit 1; }

command -v gh >/dev/null || fail "没有安装 gh（GitHub 命令行工具）"
REPO=$(gh repo view --json nameWithOwner --jq .nameWithOwner) || fail "gh 还没登录，先运行 gh auth login"
gh api "repos/$REPO/environments/$ENVIRONMENT" >/dev/null 2>&1 || fail "仓库 $REPO 里还没有 $ENVIRONMENT 环境"

# om[1]：最新的一个；N：没有就算空。
downloads=(~/Downloads/*.p12(Nom[1])); P12="${1:-${downloads[1]:-}}"
downloads=(~/Downloads/AuthKey_*.p8(Nom[1])); P8="${2:-${downloads[1]:-}}"
[[ -f "$P12" ]] || fail "「下载」里没有 .p12 证书。.cer 不含私钥，不能用：在「钥匙串访问」› 登录 › 密钥 里，右键专用密钥「SyTools Developer ID」导出，格式选 .p12"
[[ -f "$P8" ]] || fail "「下载」里没有 AuthKey_….p8"
KEY_ID="${${P8:t:r}#AuthKey_}"
[[ "$KEY_ID" =~ '^[A-Z0-9]{8,14}$' ]] || fail "认不出密钥编号：文件名要保持下载时的样子（AuthKey_XXXXXXXXXX.p8），现在是 ${P8:t}"

PROFILE=""
for file in "$HOME/Library/Developer/Xcode/UserData/Provisioning Profiles"/*.provisionprofile(N); do
  name=$(security cms -D -i "$file" 2>/dev/null | plutil -extract Name raw - 2>/dev/null || true)
  [[ "$name" == "$PROFILE_NAME" ]] && PROFILE="$file"
done
[[ -n "$PROFILE" ]] || fail "没有找到描述文件「$PROFILE_NAME」"

print -r -- "要存进 $REPO 的："
print -r -- "  证书      $P12"
print -r -- "  公证密钥  $P8"
print -r -- "  描述文件  $PROFILE_NAME"
print
read -rs "password?证书的密码（导出 .p12 时设的，输入时不显示）："; print
read -r "issuer?Issuer ID（App Store Connect 密钥页面上方那串）："
issuer="${issuer//[[:space:]]/}"
[[ "${issuer:l}" =~ '^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$' ]] || fail "Issuer ID 的格式不对，应该像 12345678-90ab-cdef-1234-567890abcdef"

# 在临时钥匙串里试着打开证书，不动你自己的钥匙串。
WORK=$(mktemp -d)
KEYCHAIN="$WORK/check.keychain-db"
trap 'security delete-keychain "$KEYCHAIN" 2>/dev/null || true; rm -rf "${WORK:?}"' EXIT
temporary=$(uuidgen)
security create-keychain -p "$temporary" "$KEYCHAIN"
security unlock-keychain -p "$temporary" "$KEYCHAIN"
security import "$P12" -k "$KEYCHAIN" -P "$password" -A >/dev/null 2>&1 || fail "打不开 .p12：密码不对，或者文件不是 .p12"
usable() { security find-identity -v -p codesigning "$KEYCHAIN" | grep -q "Developer ID Application: .*($TEAM)"; }
if ! usable; then
  # 只有私钥：从本机钥匙串里取出证书（公开的部分）放到一起，再导出成完整的一份。
  security find-certificate -a -c "Developer ID Application" -p > "$WORK/certificate.pem" 2>/dev/null || true
  security import "$WORK/certificate.pem" -k "$KEYCHAIN" >/dev/null 2>&1 || true
  usable || fail "这个 .p12 不能用来签名：里面没有「Developer ID Application」的私钥"
  security set-key-partition-list -S apple-tool:,apple: -s -k "$temporary" "$KEYCHAIN" >/dev/null 2>&1
  security export -k "$KEYCHAIN" -t identities -f pkcs12 -P "$password" -o "$WORK/complete.p12" >/dev/null 2>&1 || fail "没能把私钥和证书合成一份"
  P12="$WORK/complete.p12"
fi
print "✓ 证书可用"

xcrun notarytool history --key "$P8" --key-id "$KEY_ID" --issuer "$issuer" >/dev/null 2>&1 \
  || fail "公证密钥不能用：检查 Issuer ID 有没有粘错，或者密钥的权限（要「开发者」或更高）"
print "✓ 公证密钥可用"

save() { gh secret set "$1" --env $ENVIRONMENT --repo "$REPO" >/dev/null || fail "$1 没存上"; }
base64 -i "$P12" | save CERTIFICATE_P12
print -rn -- "$password" | save CERTIFICATE_PASSWORD
base64 -i "$PROFILE" | save PROVISIONING_PROFILE
save NOTARY_KEY < "$P8"
print -rn -- "$KEY_ID" | save NOTARY_KEY_ID
print -rn -- "$issuer" | save NOTARY_ISSUER_ID

print "✓ 6 项都存好了"
print
print "接下来：把 .p12（连同密码）和 .p8 存进密码管理器，再从「下载」里删掉。"
