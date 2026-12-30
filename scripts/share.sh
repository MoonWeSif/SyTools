#!/bin/zsh
# 把 install.sh 刚装的那一版（build/Export.noindex/SyTools.app）提交苹果公证，
# 通过后附上公证票据，打包到 iCloud 云盘 › SyTools › SyTools.zip，给其他 Mac 用。
#
# install.sh 装完会自动调用这个脚本。公证一般几分钟，新账号头几次可能要几个小时；
# 等不到结果时，过后再单独运行 scripts/share.sh，会接着等同一次提交，不会重复提交。
# 需要先配置一次公证凭据（见 install.sh 开头的说明）。
set -euo pipefail
cd "$(dirname "$0")/.."

EXPORT="$PWD/build/Export.noindex"
APP="$EXPORT/SyTools.app"
ID_FILE="$EXPORT/notary-submission"
PROFILE="${SYTOOLS_NOTARY_PROFILE:-SyTools}"
TIMEOUT="${SYTOOLS_NOTARY_TIMEOUT:-30m}"
ICLOUD_DRIVE="$HOME/Library/Mobile Documents/com~apple~CloudDocs"

notary() { xcrun notarytool "$@" --keychain-profile "$PROFILE"; }

[[ -d "$APP" ]] || { echo "没有找到 $APP，先运行 scripts/install.sh。" >&2; exit 1; }
if ! notary history >/dev/null 2>&1; then
  echo "还没配置公证（见 install.sh 开头的说明），不打包给其他 Mac。"
  exit 0
fi

if [[ -s "$ID_FILE" ]]; then
  submission=$(<"$ID_FILE")
  echo "接着等之前那次公证（$submission）…"
else
  ZIP="$EXPORT/SyTools-notarize.zip"
  ditto -c -k --keepParent "$APP" "$ZIP"
  out=$(notary submit "$ZIP" --output-format plist 2>/dev/null) || { rm -f "$ZIP"; echo "提交公证失败。" >&2; exit 1; }
  rm -f "$ZIP"
  submission=$(plutil -extract id raw - <<< "$out")
  print -r -- "$submission" > "$ID_FILE"
  echo "已提交公证（$submission），一般几分钟…"
fi

notary wait "$submission" --timeout "$TIMEOUT" >/dev/null 2>&1 || true
# 等待期间又装了新版本（install.sh 会换掉导出目录和提交记录）：这次提交已经过时，不再处理。
if [[ "$(cat "$ID_FILE" 2>/dev/null)" != "$submission" ]]; then
  echo "等待期间装了新版本，这次提交已过时，交给新版本那次公证。"
  exit 0
fi
notary_status=$(notary info "$submission" --output-format plist 2>/dev/null | plutil -extract status raw - 2>/dev/null || echo "查询失败")
case "$notary_status" in
  Accepted) ;;
  "In Progress")
    echo "苹果还没处理完（已等 $TIMEOUT）。本机的新版本不受影响；过后运行 scripts/share.sh 接着等。"
    exit 0 ;;
  "查询失败")
    # 网络一时连不上（代理、断网）：提交还在，下次接着查，不算公证失败。
    echo "这次没查到公证状态（网络问题？）。提交还在，过后运行 scripts/share.sh 接着查。" >&2
    exit 1 ;;
  *)
    echo "公证没有通过（状态：$notary_status）。" >&2
    echo "查看原因：xcrun notarytool log $submission --keychain-profile $PROFILE" >&2
    [[ "$notary_status" == Invalid || "$notary_status" == Rejected ]] && rm -f "$ID_FILE"
    exit 1 ;;
esac

# 票据刚生成时可能还查不到，稍等重试几次。
for attempt in 1 2 3 4 5; do
  xcrun stapler staple -q "$APP" 2>/dev/null && break
  (( attempt == 5 )) && { echo "公证已通过，但附加票据失败，稍后再运行 scripts/share.sh。" >&2; exit 1; }
  sleep 10
done
rm -f "$ID_FILE"
echo "公证通过。"

if [[ -d "$ICLOUD_DRIVE" ]]; then
  mkdir -p "$ICLOUD_DRIVE/SyTools"
  # 先在本地打包再整个移进去，免得 iCloud 同步到半个文件。
  ditto -c -k --keepParent "$APP" "$EXPORT/SyTools.zip"
  mv -f "$EXPORT/SyTools.zip" "$ICLOUD_DRIVE/SyTools/SyTools.zip"
  echo "已放到 iCloud 云盘 › SyTools › SyTools.zip，其他 Mac 下载解压后拖进「应用程序」即可。"
else
  echo "这台 Mac 没开 iCloud 云盘，公证过的版本在 $APP。"
fi
