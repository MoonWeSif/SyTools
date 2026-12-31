#!/bin/zsh
# 把 App 做成 DMG 并签名：scripts/make-dmg.sh <SyTools.app> <输出.dmg>
# 打开后左边是 App，右边是「应用程序」文件夹。公证不在这里做，由发版脚本 scripts/ci-release.sh 做。
# 签名默认用钥匙串里的 Developer ID 证书；SIGN_IDENTITY=- 只做临时签名，给没有证书的人用。
set -euo pipefail
APP="${1:?用法：scripts/make-dmg.sh <SyTools.app> <输出.dmg>}" OUTPUT="${2:?缺少输出文件}"
APP="${APP:A}" OUTPUT="${OUTPUT:A}"
cd "$(dirname "$0")/.."

IDENTITY="${SIGN_IDENTITY:-Developer ID Application}"
VOLUME_NAME=SyTools
LINK="应用程序"
[[ -d "$APP/Contents" ]] || { echo "找不到 App：$APP" >&2; exit 1; }
[[ "$OUTPUT" == *.dmg ]] || { echo "输出文件要以 .dmg 结尾：$OUTPUT" >&2; exit 1; }

WORK=$(mktemp -d "${TMPDIR:-/tmp}/sytools-dmg.XXXXXX")
DEVICE=""
detach() {
  [[ -n "$DEVICE" ]] || return 0
  # 刚写完时系统可能还占着，多试几次。
  local attempt
  for attempt in 1 2 3 4 5 6; do
    hdiutil detach "$DEVICE" -quiet 2>/dev/null && { DEVICE=""; return 0; }
    sleep 2
  done
  hdiutil detach "$DEVICE" -force -quiet && DEVICE=""
}
cleanup() { detach || true; rm -rf "${WORK:?}"; }
trap cleanup EXIT

# 先做一个能写的磁盘，放好内容和窗口布局，再压缩成只读的。
size=$(( $(du -sm "$APP" | cut -f1) + 40 ))
hdiutil create -quiet -size "${size}m" -fs APFS -volname "$VOLUME_NAME" -type UDIF "$WORK/draft.dmg"
hdiutil attach "$WORK/draft.dmg" -nobrowse -noautoopen -plist > "$WORK/attach.plist"
for index in 0 1 2 3 4 5; do
  DEVICE=$(plutil -extract "system-entities.0.dev-entry" raw "$WORK/attach.plist")
  MOUNT=$(plutil -extract "system-entities.$index.mount-point" raw "$WORK/attach.plist" 2>/dev/null) && break
done
[[ -d "${MOUNT:-}" ]] || { echo "磁盘没有挂载上" >&2; exit 1; }

ditto --noqtn "$APP" "$MOUNT/${APP:t}"
ln -s /Applications "$MOUNT/$LINK"
xcrun swift scripts/dmg-window.swift "$MOUNT" "${APP:t}" "$LINK"
codesign --verify --deep --strict "$MOUNT/${APP:t}"
sync
detach

mkdir -p "${OUTPUT:h}"
hdiutil convert "$WORK/draft.dmg" -quiet -format ULMO -ov -o "$OUTPUT"
if [[ "$IDENTITY" == - ]]; then
  codesign --sign - "$OUTPUT"
else
  codesign --sign "$IDENTITY" --timestamp "$OUTPUT"
fi
codesign --verify --strict "$OUTPUT"
hdiutil verify -quiet "$OUTPUT"
echo "已生成 $OUTPUT（$(( $(stat -f %z "$OUTPUT") / 1000000 )) MB）"
