#!/bin/zsh
# 运行单元测试：scripts/test.sh [额外的 xcodebuild 参数，例如 -only-testing:SyToolsTests/FolderOrderTests]
# 和 build.sh 用同一个不被 Spotlight 索引的目录，测完把编译产物从 LaunchServices 注销（原因见 build.sh）。
set -uo pipefail
cd "$(dirname "$0")/.."

DERIVED="$PWD/build/DerivedData.noindex"
LSREGISTER=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister

xcodebuild -project SyTools.xcodeproj -scheme SyTools -derivedDataPath "$DERIVED" -allowProvisioningUpdates test "$@" 2>&1 \
  | grep -E "\.swift:[0-9]+:[0-9]+: error:|✘|Test run with|\*\* TEST"
result=${pipestatus[1]}

for product in "$DERIVED"/Build/Products/{Debug,Release}/SyTools.app(N); do
  "$LSREGISTER" -u "$product" 2>/dev/null || true
done
exit $result
