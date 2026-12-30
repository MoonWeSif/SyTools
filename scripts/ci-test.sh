#!/bin/zsh
# GitHub Actions 里的编译和测试（.github/workflows/ci.yml）：不签名，不需要开发者账号。
# 本机也能跑：scripts/ci-test.sh [额外的 xcodebuild 参数]
#
# 测试超过 STALL_SECONDS 秒没有任何新输出，就当作卡住：列出没跑完的测试，留下线程快照，然后结束。
set -uo pipefail
cd "$(dirname "$0")/.."

OUTPUT="$PWD/build/CI"
DERIVED="$PWD/build/DerivedData.noindex"
STALL_SECONDS=${STALL_SECONDS:-180}
rm -rf "$OUTPUT"
mkdir -p "$OUTPUT"

# 临时签名的 App 开着强化运行时，系统会拒绝加载测试包，所以关掉。
settings=(
  -project SyTools.xcodeproj -scheme SyTools -configuration Debug -derivedDataPath "$DERIVED"
  CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY=- CODE_SIGN_ENTITLEMENTS= DEVELOPMENT_TEAM= ENABLE_HARDENED_RUNTIME=NO
)
problems='\.swift:[0-9]+:[0-9]+: error:|^error:|✘|\*\* (TEST|BUILD)'

echo "编译"
SECONDS=0
xcodebuild build-for-testing "${settings[@]}" "$@" > "$OUTPUT/build.log" 2>&1
result=$?
grep -E "$problems" "$OUTPUT/build.log" || tail -40 "$OUTPUT/build.log"
echo "编译用时 ${SECONDS} 秒"
[[ $result == 0 ]] || exit $result

echo "测试"
SECONDS=0
log="$OUTPUT/test.log"
: > "$log"
xcodebuild test-without-building "${settings[@]}" -resultBundlePath "$OUTPUT/Tests.xcresult" "$@" > "$log" 2>&1 &
runner=$!

shown=0
stalled=0
last_change=$(date +%s)
show_new_lines() {
  local total=$(wc -l < "$log")
  (( total > shown )) || return 1
  sed -n "$((shown + 1)),${total}p" "$log" | grep -E "$problems|(✔|◇) Suite|Test run with"
  shown=$total
  return 0
}

while kill -0 $runner 2>/dev/null; do
  sleep 5
  if show_new_lines; then
    last_change=$(date +%s)
  elif (( $(date +%s) - last_change >= STALL_SECONDS )); then
    stalled=1
    echo "::error::测试 ${STALL_SECONDS} 秒没有动静，当作卡住处理"
    # 只认这次编译出来的 App，不会碰到装在「应用程序」里的那个。
    for host in $(pgrep -f "^$DERIVED/Build/Products/Debug/SyTools.app/Contents/MacOS/SyTools"); do
      sample $host 5 -file "$OUTPUT/sample-$host.txt" > /dev/null 2>&1
      ps -o pid,etime,time,%cpu,state -p $host
    done
    kill $runner
    break
  fi
done
wait $runner
result=$?
show_new_lines

if [[ $stalled == 1 ]]; then
  result=1
  echo "没跑完的测试："
  # 开始过、但没有通过、失败或跳过记录的，就是没跑完的。带参数的测试按名字算。
  awk '
    /^◇ Test .* started\.$/ && !/^◇ Test (run started|case passing)/ { name=$0; sub(/^◇ Test /, "", name); sub(/ started\.$/, "", name); open[name]=1 }
    /^(✔|✘) Test / { name=$0; sub(/^[^ ]+ Test /, "", name); sub(/ (passed|failed) after .*$/, "", name); sub(/ with [0-9]+ test cases?$/, "", name); delete open[name] }
    END { for (name in open) print "  " name }
  ' "$log"
fi
echo "测试用时 ${SECONDS} 秒"
exit $result
