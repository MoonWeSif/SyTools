#!/bin/zsh
# 编译 SyTools：scripts/build.sh [Debug|Release]，默认 Debug。
#
# 编译产物放在 build/DerivedData.noindex：目录名以 .noindex 结尾，Spotlight 不会索引它，
# 搜索「SyTools」时就不会冒出调试版和 Release 的编译副本。
# Xcode 每次编译还会把产物登记到 LaunchServices（构建日志里的 RegisterWithLaunchServices），
# 这里编译完再注销掉：Release 副本和 /Applications 里那份是同一个 bundle ID，
# 不注销的话，「打开方式」和按 bundle ID 打开时可能选中编译副本。
set -euo pipefail
cd "$(dirname "$0")/.."

CONFIG="${1:-Debug}"
[[ "$CONFIG" == Debug || "$CONFIG" == Release ]] || { echo "用法：scripts/build.sh [Debug|Release]" >&2; exit 2; }

DERIVED="$PWD/build/DerivedData.noindex"
LSREGISTER=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister

xcodebuild -project SyTools.xcodeproj -scheme SyTools -configuration "$CONFIG" \
  -derivedDataPath "$DERIVED" -allowProvisioningUpdates build | grep -E "error:|BUILD (SUCCEEDED|FAILED)"

APP="$DERIVED/Build/Products/$CONFIG/SyTools.app"
[[ -d "$APP" ]] || { echo "没有找到编译结果：$APP" >&2; exit 1; }
# 两种配置的产物都注销：第一次全新编译时出现过调试版在注销后又被登记回去，没能稳定复现，
# 所以每次编译顺手把另一份也再注销一遍。
for product in "$DERIVED"/Build/Products/{Debug,Release}/SyTools.app(N); do
  "$LSREGISTER" -u "$product" 2>/dev/null || true
done
echo "编译结果：$APP"
