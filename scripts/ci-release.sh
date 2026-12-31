#!/bin/zsh
# GitHub Actions 里的打包、签名、公证（.github/workflows/release.yml）：scripts/ci-release.sh <标签> <构建号>
# 这里只准备证书和凭据，打包在 scripts/package-release.sh。成品放在 build/Release。
# 本机发版用 scripts/release-local.sh，不用这个：这里会改钥匙串的搜索列表，只适合用完就销毁的云端机器。
set -euo pipefail
cd "$(dirname "$0")/.."

[[ "${GITHUB_ACTIONS:-}" == true ]] || { echo "这个脚本只在 GitHub Actions 里运行。本机发版请用 scripts/release-local.sh。" >&2; exit 1; }
TAG="${1:?缺少标签}" BUILD_NUMBER="${2:?缺少构建号}"
for name in CERTIFICATE_P12 CERTIFICATE_PASSWORD PROVISIONING_PROFILE NOTARY_KEY NOTARY_KEY_ID NOTARY_ISSUER_ID; do
  [[ -n "${(P)name:-}" ]] || { echo "::error::还没设置密钥 $name，先在本机运行 scripts/setup-release-secrets.sh"; exit 1; }
done

TEAM=2C345V8J42
WORK="${RUNNER_TEMP:?}/release"
KEYCHAIN="$WORK/release.keychain-db"
PROFILES="$HOME/Library/Developer/Xcode/UserData/Provisioning Profiles"
PROFILE="$PROFILES/sytools-release.provisionprofile"
OUTPUT="$PWD/build/Release"

cleanup() {
  security delete-keychain "$KEYCHAIN" 2>/dev/null || true
  rm -rf "$WORK" "$PROFILE"
}
trap cleanup EXIT
rm -rf "$OUTPUT"
mkdir -p -m 700 "$WORK"
mkdir -p "$PROFILES" "$OUTPUT"

echo "::group::准备证书"
print -rn -- "$CERTIFICATE_P12" | base64 -D > "$WORK/certificate.p12"
print -rn -- "$PROVISIONING_PROFILE" | base64 -D > "$PROFILE"
print -r -- "$NOTARY_KEY" > "$WORK/notary.p8"
keychain_password=$(uuidgen)
security create-keychain -p "$keychain_password" "$KEYCHAIN"
security set-keychain-settings -lut 7200 "$KEYCHAIN"
security unlock-keychain -p "$keychain_password" "$KEYCHAIN"
security import "$WORK/certificate.p12" -k "$KEYCHAIN" -P "$CERTIFICATE_PASSWORD" -T /usr/bin/codesign >/dev/null
rm -f "$WORK/certificate.p12"
security set-key-partition-list -S apple-tool:,apple: -s -k "$keychain_password" "$KEYCHAIN" >/dev/null 2>&1
security list-keychains -d user -s "$KEYCHAIN" ${(f)"$(security list-keychains -d user | sed -E 's/^ *"//; s/"$//')"}

identity() { security find-identity -v -p codesigning "$KEYCHAIN" | sed -nE "s/.*\"(Developer ID Application: .*\($TEAM\))\".*/\1/p" | head -1; }
if [[ -z "$(identity)" ]]; then
  # 机器上没有苹果的中间证书时，补上再看。
  curl -sfL --max-time 60 https://www.apple.com/certificateauthority/DeveloperIDG2CA.cer -o "$WORK/ca.cer"
  security import "$WORK/ca.cer" -k "$KEYCHAIN" >/dev/null
fi
IDENTITY=$(identity)
[[ -n "$IDENTITY" ]] || { echo "::error::证书不能用来签名（不是 Developer ID、已经过期，或者 .p12 里没有私钥）"; exit 1; }
# 证书上写着开发者的真名，公开的运行记录里不显示。
owner="${IDENTITY#Developer ID Application: }"
echo "::add-mask::${owner% \(*}"
echo "证书可用"
echo "::endgroup::"

scripts/package-release.sh "$TAG" "$BUILD_NUMBER" "$WORK" "$OUTPUT" \
  --key "$WORK/notary.p8" --key-id "$NOTARY_KEY_ID" --issuer "$NOTARY_ISSUER_ID"
