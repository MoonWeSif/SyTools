#!/bin/zsh
# 打包、签名、公证，做成 DMG：scripts/package-release.sh <标签> <构建号> <临时目录> <输出目录> <notarytool 的凭据参数…>
# 成品是 SyTools-<版本>.dmg 和它的 SHA-256。云端（ci-release.sh）和本机（release-local.sh）发版都用这一份。
# 签名用钥匙串里的 Developer ID 证书和描述文件「SyTools Developer ID」，调用前要准备好。
set -euo pipefail
(( $# >= 5 )) || { echo "用法：scripts/package-release.sh <标签> <构建号> <临时目录> <输出目录> <notarytool 的凭据参数…>" >&2; exit 2; }
TAG="$1" BUILD_NUMBER="$2" WORK="${3:A}" OUTPUT="${4:A}"
shift 4
credentials=("$@")
cd "$(dirname "$0")/.."

FULL_VERSION="${TAG#v}"
# App 里的版本号只能是数字：0.2.0-beta.1 写成 0.2.0。
VERSION="${FULL_VERSION%%-*}"
[[ "$TAG" == v* && "$VERSION" =~ '^[0-9]+\.[0-9]+\.[0-9]+$' ]] || { echo "::error::标签要写成 v0.2.0 或 v0.2.0-beta.1，现在是 $TAG"; exit 1; }
TEAM=2C345V8J42
PROFILE_NAME="SyTools Developer ID"
ARCHIVE="$WORK/SyTools.xcarchive"
EXPORT="$WORK/export"
mkdir -p "$WORK" "$OUTPUT"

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
notary() { xcrun notarytool "$@" "${credentials[@]}"; }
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
