#!/bin/zsh
# 在本机发版，云端一直分不到机器时用：scripts/release-local.sh <标签> [--no-publish]
# 平时推送标签后由 GitHub 自动发版（.github/workflows/release.yml），成品和这里的一样。
#
# 1. 取出标签指向的那个提交，单独编译，不受本机没提交的改动影响。
# 2. 这个提交在云端测试通过过就不再测，否则在本机跑一遍全部测试。
# 3. 打包、签名、公证、做成 DMG，放在 build/Release。
# 4. 输入版本号确认后发到 Releases，并取消云端还在排队的那次发版。
#
# --no-publish：只做到第 3 步。标签还没推送时用当前提交，可以拿来试打包。
# 要用到钥匙串里的 Developer ID 证书、描述文件和公证凭据（见 install.sh 开头），以及登录过的 gh。
set -euo pipefail
cd "$(dirname "$0")/.."

(( $# >= 1 )) || { echo "用法：scripts/release-local.sh <标签> [--no-publish]" >&2; exit 2; }
TAG="$1"
PUBLISH=true
case "${2:-}" in
  "") ;;
  --no-publish) PUBLISH=false ;;
  *) echo "不认识的参数：$2" >&2; exit 2 ;;
esac
export GH_REPO=MoonWeSif/SyTools
NOTARY_PROFILE="${SYTOOLS_NOTARY_PROFILE:-SyTools}"
OUTPUT="$PWD/build/Release"
WORK="$PWD/build/LocalRelease.noindex"
SOURCE="$WORK/source"
LSREGISTER=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
fail() { echo "$1" >&2; exit 1; }

# 先把缺的东西一次查清楚，别等到打包一半才发现。
gh auth status >/dev/null 2>&1 || fail "gh 还没登录，先运行 gh auth login。"
security find-identity -v -p codesigning | grep -q "Developer ID Application: .*(2C345V8J42)" \
  || fail "钥匙串里没有 Developer ID Application 证书（团队 2C345V8J42）。"
grep -rl --include="*.provisionprofile" "<string>SyTools Developer ID</string>" "$HOME/Library/Developer/Xcode/UserData/Provisioning Profiles" >/dev/null 2>&1 \
  || fail "没有找到描述文件「SyTools Developer ID」。"
xcrun notarytool history --keychain-profile "$NOTARY_PROFILE" >/dev/null 2>&1 \
  || fail "公证凭据用不了：没配置过（见 install.sh 开头）、屏幕锁着，或者连不上苹果的服务器。"

released() { gh release view "$TAG" >/dev/null 2>&1; }
released && fail "$TAG 已经发布过了。"
if COMMIT=$(gh api "repos/$GH_REPO/commits/refs/tags/$TAG" --jq .sha 2>/dev/null); then
  git cat-file -e "$COMMIT^{commit}" 2>/dev/null || fail "本机没有标签 $TAG 指向的提交，先运行 git fetch origin。"
  # 和云端一样，只发布 main 上的提交。
  [[ "$(gh api "repos/$GH_REPO/compare/$COMMIT...main" --jq .status)" == (ahead|identical) ]] || fail "标签 $TAG 指向的提交不在 main 上。"
  # 构建号和云端那次发版用同一个。
  BUILD_NUMBER=$(gh run list --workflow release.yml --branch "$TAG" --limit 1 --json number --jq '.[0].number // empty')
  [[ -n "$BUILD_NUMBER" ]] || fail "GitHub 上没有 $TAG 的发版记录，等推送标签后的那次运行出现再试。"
elif $PUBLISH; then
  fail "GitHub 上没有标签 $TAG。先推送标签：git tag $TAG && git push origin $TAG"
else
  COMMIT=$(git rev-parse HEAD) BUILD_NUMBER=1
  echo "标签 $TAG 还没推送，用当前提交试打包。"
fi

cleanup() {
  # 编译副本和正式版是同一个标识，从系统登记里去掉，免得「打开方式」选中它。
  local product
  for product in "$WORK"/**/SyTools.app(N/); do "$LSREGISTER" -u "$product" 2>/dev/null || true; done
  git worktree remove --force "$SOURCE" 2>/dev/null || true
  rm -rf "${WORK:?}"
  git worktree prune
}
trap cleanup EXIT
cleanup
mkdir -p "$WORK"
# 公证要等几分钟，期间不让 Mac 睡眠或自动锁屏：锁屏后读不到钥匙串里的公证凭据。
caffeinate -di -w $$ &
git worktree add --quiet --detach "$SOURCE" "$COMMIT"
[[ -x "$SOURCE/scripts/package-release.sh" ]] || fail "$TAG 这个版本还没有本机发版要用的脚本。"
echo "版本 $TAG，提交 ${COMMIT:0:7}，构建号 $BUILD_NUMBER"

passed=$(gh api "repos/$GH_REPO/commits/$COMMIT/check-runs" --jq '[.check_runs[] | select((.name | endswith("编译和测试")) and .conclusion == "success")] | length' 2>/dev/null) || passed=0
if (( passed > 0 )); then
  echo "这个提交在云端测试通过过，不再测"
else
  "$SOURCE/scripts/ci-test.sh" || fail "测试没有通过，不发布。"
fi

rm -rf "$OUTPUT"
"$SOURCE/scripts/package-release.sh" "$TAG" "$BUILD_NUMBER" "$WORK/package" "$OUTPUT" --keychain-profile "$NOTARY_PROFILE"
echo "成品在 build/Release"
$PUBLISH || exit 0

# 云端发版要在 GitHub 上批准，这里换成手动输入版本号。
[[ -t 0 ]] || fail "没有发布：要在终端里运行，由你输入版本号确认。"
read -r "answer?输入 $TAG 确认公开发布，其他任意内容取消："
[[ "$answer" == "$TAG" ]] || { echo "没有发布。"; exit 0; }
released && fail "云端刚刚已经发布了 $TAG，不重复发布。"
for run in $(gh run list --workflow release.yml --branch "$TAG" --json databaseId,status --jq '.[] | select(.status != "completed") | .databaseId'); do
  gh run cancel "$run" || true
done
options=(--verify-tag --generate-notes --title "SyTools ${TAG#v}")
[[ "$TAG" == *-* ]] && options+=(--prerelease)
gh release create "$TAG" "$OUTPUT"/* "${options[@]}"
