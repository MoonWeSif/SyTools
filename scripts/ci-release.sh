#!/bin/zsh
# GitHub Actions 里的打包、签名、公证（.github/workflows/release.yml）：scripts/ci-release.sh <标签> <构建号>
# 成品放在 build/Release：SyTools-<版本>.dmg 和它的 SHA-256。
# 本机安装用 scripts/install.sh，不用这个：这里会改钥匙串的搜索列表，只适合用完就销毁的云端机器。
set -euo pipefail
cd "$(dirname "$0")/.."

[[ "${GITHUB_ACTIONS:-}" == true ]] || { echo "这个脚本只在 GitHub Actions 里运行。本机安装请用 scripts/install.sh。" >&2; exit 1; }
TAG="${1:?缺少标签}" BUILD_NUMBER="${2:?缺少构建号}"
FULL_VERSION="${TAG#v}"
# App 里的版本号只能是数字：0.2.0-beta.1 写成 0.2.0。
VERSION="${FULL_VERSION%%-*}"
[[ "$VERSION" =~ '^[0-9]+\.[0-9]+\.[0-9]+$' ]] || { echo "::error::标签要写成 v0.2.0 或 v0.2.0-beta.1，现在是 $TAG"; exit 1; }
for name in CERTIFICATE_P12 CERTIFICATE_PASSWORD PROVISIONING_PROFILE NOTARY_KEY NOTARY_KEY_ID NOTARY_ISSUER_ID; do
  [[ -n "${(P)name:-}" ]] || { echo "::error::还没设置密钥 $name，先在本机运行 scripts/setup-release-secrets.sh"; exit 1; }
done

TEAM=2C345V8J42
PROFILE_NAME="SyTools Developer ID"
WORK="${RUNNER_TEMP:?}/release"
KEYCHAIN="$WORK/release.keychain-db"
PROFILES="$HOME/Library/Developer/Xcode/UserData/Provisioning Profiles"
PROFILE="$PROFILES/sytools-release.provisionprofile"
ARCHIVE="$WORK/SyTools.xcarchive"
EXPORT="$WORK/export"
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

# 出错时才显示完整记录。
logged() {
  local log="$WORK/$1.log"; shift
  "$@" > "$log" 2>&1 || { grep -E "error:" "$log" || tail -40 "$log"; return 1; }
}

echo "::group::打包 $FULL_VERSION（$BUILD_NUMBER）"
logged archive xcodebuild -project SyTools.xcodeproj -scheme SyTools -configuration Release \
  -derivedDataPath "$WORK/DerivedData" -archivePath "$ARCHIVE" archive \
  CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY="Developer ID Application" \
  PROVISIONING_PROFILE_SPECIFIER="$PROFILE_NAME" DEVELOPMENT_TEAM=$TEAM \
  MARKETING_VERSION="$VERSION" CURRENT_PROJECT_VERSION="$BUILD_NUMBER"
logged export xcodebuild -exportArchive -archivePath "$ARCHIVE" -exportPath "$EXPORT" -exportOptionsPlist Config/ExportOptions.plist
APP="$EXPORT/SyTools.app"

codesign --verify --deep --strict "$APP"
[[ "$(plutil -extract CFBundleShortVersionString raw "$APP/Contents/Info.plist")" == "$VERSION" ]] || { echo "::error::App 里的版本号不对"; exit 1; }
for binary in "$APP/Contents/MacOS/SyTools" "$APP/Contents/Helpers/weavon"; do
  # lipo 一次只能核对一种架构，一起写会报错。
  for arch in arm64 x86_64; do
    lipo "$binary" -verify_arch $arch || { echo "::error::${binary:t} 缺少 $arch 版本"; exit 1; }
  done
done
echo "签名有效，Apple 芯片和 Intel 都有"
echo "::endgroup::"

# 提交公证并附上票据，断网时第一次打开也能通过检查：notarize <提交的文件> <附加票据的 App 或 DMG>
notary() { xcrun notarytool "$@" --key "$WORK/notary.p8" --key-id "$NOTARY_KEY_ID" --issuer "$NOTARY_ISSUER_ID"; }
notarize() {
  local result="$WORK/notary.plist" submission notary_status attempt
  # 连不上苹果的服务器时没有提交编号，重新提交；有了编号就以它的结果为准。
  for attempt in 1 2 3; do
    notary submit "$1" --wait --timeout 90m --output-format plist > "$result" || true
    submission=$(plutil -extract id raw "$result" 2>/dev/null || true)
    [[ -n "$submission" ]] && break
    (( attempt < 3 )) && { echo "没有提交成功，稍后重试"; sleep 20; }
  done
  notary_status=$(plutil -extract status raw "$result" 2>/dev/null || echo "没有结果")
  if [[ "$notary_status" != Accepted ]]; then
    echo "::error::${2:t} 公证没有通过：$notary_status"
    [[ -n "$submission" ]] && notary log "$submission" || cat "$result"
    exit 1
  fi
  # 票据刚生成时可能还查不到，稍等重试几次。
  for attempt in 1 2 3 4 5; do
    xcrun stapler staple -q "$2" && break
    (( attempt == 5 )) && { echo "::error::${2:t} 公证通过了，但附加票据失败"; exit 1; }
    sleep 15
  done
  xcrun stapler validate -q "$2"
  echo "${2:t} 公证通过"
}

echo "::group::公证 App"
ditto -c -k --keepParent "$APP" "$WORK/notarize.zip"
notarize "$WORK/notarize.zip" "$APP"
echo "::endgroup::"

echo "::group::制作 DMG 并公证"
DMG="$OUTPUT/SyTools-$FULL_VERSION.dmg"
logged dmg scripts/make-dmg.sh "$APP" "$DMG"
notarize "$DMG" "$DMG"
# 和用户双击时一样，让系统的安全检查过一遍。
logged gatekeeper spctl -a -t open --context context:primary-signature -vv "$DMG"
echo "::endgroup::"

(cd "$OUTPUT" && shasum -a 256 "${DMG:t}" | tee "${DMG:t}.sha256")
