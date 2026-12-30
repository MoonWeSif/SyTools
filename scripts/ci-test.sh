#!/bin/zsh
# GitHub Actions 里的编译和测试（.github/workflows/ci.yml）：不签名，不需要开发者账号。
# 本机也能跑：scripts/ci-test.sh [额外的 xcodebuild 参数]
set -uo pipefail
cd "$(dirname "$0")/.."

OUTPUT="$PWD/build/CI"
rm -rf "$OUTPUT"
mkdir -p "$OUTPUT"

# 临时签名的 App 开着强化运行时，系统会拒绝加载测试包，所以关掉。
xcodebuild test -project SyTools.xcodeproj -scheme SyTools -configuration Debug \
  -derivedDataPath "$PWD/build/DerivedData.noindex" -resultBundlePath "$OUTPUT/Tests.xcresult" \
  CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY=- CODE_SIGN_ENTITLEMENTS= DEVELOPMENT_TEAM= ENABLE_HARDENED_RUNTIME=NO \
  "$@" > "$OUTPUT/xcodebuild.log" 2>&1
result=$?

grep -E "\.swift:[0-9]+:[0-9]+: error:|^error:|✘|Test run with|\*\* (TEST|BUILD)" "$OUTPUT/xcodebuild.log" || tail -40 "$OUTPUT/xcodebuild.log"
exit $result
