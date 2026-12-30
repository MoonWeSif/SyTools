#!/bin/zsh
# 安装正式版：scripts/install.sh [--local]
#
# 1. 归档并导出，用本机钥匙串里的 Developer ID 证书和描述文件「SyTools Developer ID」签名。
#    全程不需要 Xcode 登录开发者账号（2026-12-11 起；以前用苹果托管的证书，Xcode 一掉登录就打不了包）。
#    证书到期（2028-01-10）前要续一张，续好后重新生成描述文件，见 docs/sync-design.md 18.4。
# 2. 装到 /Applications 并启动。本机自己编译、直接拷进去的 App 不需要公证，所以这一步不等公证。
# 3. 调用 scripts/share.sh：提交苹果公证，通过后打包到 iCloud 云盘 › SyTools › SyTools.zip，
#    其他 Mac 下载解压后拖进「应用程序」就能打开，不会弹「无法验证开发者」。--local 跳过这一步。
#
# 公证只需配置一次：在终端运行
#   xcrun notarytool store-credentials SyTools --apple-id <开发者账号的 Apple ID> --team-id 2C345V8J42
# 按提示粘贴 App 专用密码（account.apple.com › 登录与安全 › App 专用密码），它会存进钥匙串。
set -euo pipefail
cd "$(dirname "$0")/.."

LOCAL_ONLY=false
[[ "${1:-}" == --local ]] && LOCAL_ONLY=true

PROFILE_NAME="SyTools Developer ID"
# 先检查证书和描述文件都在，缺了就直接说清楚缺什么（别等到导出时报一堆看不懂的错）。
if ! security find-identity -v -p codesigning | grep -q "Developer ID Application: .*(2C345V8J42)"; then
  echo "钥匙串里没有 Developer ID Application 证书（团队 2C345V8J42）。换了 Mac 或重装系统时，要从备份导入证书（.p12），或者在开发者网站重新生成一张。" >&2
  exit 1
fi
if ! grep -rl --include="*.provisionprofile" "<string>$PROFILE_NAME</string>" "$HOME/Library/Developer/Xcode/UserData/Provisioning Profiles" >/dev/null 2>&1; then
  echo "没有找到描述文件「$PROFILE_NAME」。在开发者网站 › Profiles 下载后，拷到 ~/Library/Developer/Xcode/UserData/Provisioning Profiles。" >&2
  exit 1
fi

BUILD="$PWD/build"
DERIVED="$BUILD/DerivedData.noindex"
ARCHIVE="$BUILD/Archives.noindex/SyTools.xcarchive"
EXPORT="$BUILD/Export.noindex"
LSREGISTER=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister

# 构建产物都在 .noindex 目录里（聚焦搜索不索引），再从 LaunchServices 注销，
# 免得搜索「SyTools」时冒出多份，或者「打开方式」选中编译副本。
unregister_build_copies() {
  local product
  for product in "$ARCHIVE"/Products/Applications/SyTools.app(N) "$EXPORT"/SyTools.app(N) \
                 "$DERIVED"/Build/Intermediates.noindex/ArchiveIntermediates/SyTools/InstallationBuildProductsLocation/Applications/SyTools.app(N); do
    "$LSREGISTER" -u "$product" 2>/dev/null || true
  done
}

rm -rf "$ARCHIVE" "$EXPORT"
# 归档时就用 Developer ID 手动签名（不用开发证书，开发证书每年也要靠 Xcode 登录续期）。
# 不加 -allowProvisioningUpdates：不联网向苹果要证书和描述文件。
xcodebuild -project SyTools.xcodeproj -scheme SyTools -configuration Release \
  -derivedDataPath "$DERIVED" -archivePath "$ARCHIVE" archive \
  CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY="Developer ID Application" \
  PROVISIONING_PROFILE_SPECIFIER="$PROFILE_NAME" DEVELOPMENT_TEAM=2C345V8J42 \
  | grep -E "error:|ARCHIVE (SUCCEEDED|FAILED)"
export_log=$(xcodebuild -exportArchive -archivePath "$ARCHIVE" -exportPath "$EXPORT" \
  -exportOptionsPlist Config/ExportOptions.plist 2>&1) || true
print -r -- "$export_log" | grep -E "error:|EXPORT (SUCCEEDED|FAILED)" || true
APP="$EXPORT/SyTools.app"
[[ -d "$APP" ]] || { echo "没有找到导出结果：$APP" >&2; exit 1; }
unregister_build_copies

# 只结束 /Applications 里正在运行的那一份（按 PID），不影响调试版等其他同名进程。
# 正则锚定在命令行开头：只匹配这个可执行文件本身，不会误中命令行里碰巧含有这个路径的 shell 等进程。
# 结束进程失败（例如进程刚好已经退出）不中断安装，否则会出现「旧版已关掉、新版没装上」。
for pid in $(pgrep -f "^/Applications/SyTools.app/Contents/MacOS/SyTools( |$)" || true); do
  kill "$pid" 2>/dev/null || true
done
sleep 1
rm -rf /Applications/SyTools.app
ditto "$APP" /Applications/SyTools.app
unregister_build_copies
open /Applications/SyTools.app
echo "已安装到 /Applications/SyTools.app"

$LOCAL_ONLY && exit 0
exec scripts/share.sh
