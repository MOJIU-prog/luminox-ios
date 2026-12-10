#!/usr/bin/env bash
# =============================================================================
# Scriba iOS 工程校验 —— 云端与本地共用同一份
# 设计原则：
#   1. 不中途 exit，全部检查跑完再汇总（一次看到所有问题，不是修一个冒一个）
#   2. 图标带 alpha 时「自动压平」而不是报错中断（iOS 要求无 alpha，
#      Windows 上导出 PNG 极易带上 alpha 通道，压平是无损可接受的）
# =============================================================================

set -uo pipefail

APP_DIR="${APP_DIR:-ScribaMobile}"
PROJ="ScribaMobile.xcodeproj"
fail=0
ok()  { echo "  OK   $1"; }
no()  { echo "  FAIL $1"; fail=1; }

echo "=== 1. 必需文件 ==="
for f in \
  "$PROJ/project.pbxproj" \
  "$PROJ/xcshareddata/xcschemes/ScribaMobile.xcscheme" \
  "$APP_DIR/Info.plist" \
  "$APP_DIR/ScribaApp.swift" \
  "$APP_DIR/RootViewController.swift" \
  "$APP_DIR/LocalHTTPServer.swift" \
  "$APP_DIR/Assets.xcassets/AppIcon.appiconset/Contents.json" \
  "$APP_DIR/www/index.html"
do
  if [ -f "$f" ]; then ok "$f"; else no "缺少 $f"; fi
done

echo ""
echo "=== 2. www 资源 ==="
N=$(find "$APP_DIR/www" -type f 2>/dev/null | wc -l | tr -d ' ')
echo "  文件数：$N"
if [ "$N" -ge 1 ]; then ok "www 非空"; else no "www 为空"; fi
S=$(wc -c < "$APP_DIR/www/index.html" 2>/dev/null | tr -d ' ')
echo "  index.html：$S 字节"
if [ "${S:-0}" -gt 100000 ]; then ok "index.html 体积正常"; else no "index.html 过小，可能被截断"; fi

echo ""
echo "=== 3. Info.plist 合法性 ==="
if plutil -lint "$APP_DIR/Info.plist"; then ok "plist 合法"; else no "plist 非法"; fi

echo ""
echo "=== 4. ATS 配置 ==="
if plutil -extract NSAppTransportSecurity.NSAllowsArbitraryLoads raw "$APP_DIR/Info.plist" >/dev/null 2>&1; then
  no "出现了 NSAllowsArbitraryLoads（不应有）"
else
  ok "没有 NSAllowsArbitraryLoads"
fi
LN=$(plutil -extract NSAppTransportSecurity.NSAllowsLocalNetworking raw "$APP_DIR/Info.plist" 2>/dev/null || echo "")
if [ "$LN" = "true" ]; then ok "NSAllowsLocalNetworking = true"; else no "NSAllowsLocalNetworking 不是 true（本地页面会加载失败）"; fi

echo ""
echo "=== 5. 图标：带 alpha 就自动压平 ==="
for f in "$APP_DIR"/Assets.xcassets/AppIcon.appiconset/*.png; do
  [ -f "$f" ] || continue
  A=$(sips -g hasAlpha "$f" 2>/dev/null | awk '/hasAlpha/{print $2}')
  if [ "$A" = "yes" ]; then
    echo "  发现 alpha：$(basename "$f") → 压平中"
    sips -s format jpeg -s formatOptions 100 "$f" --out /tmp/_flat.jpg >/dev/null 2>&1
    sips -s format png /tmp/_flat.jpg --out "$f" >/dev/null 2>&1
    A2=$(sips -g hasAlpha "$f" 2>/dev/null | awk '/hasAlpha/{print $2}')
    if [ "$A2" = "no" ]; then ok "$(basename "$f") 已压平"; else no "$(basename "$f") 压平失败"; fi
  else
    ok "$(basename "$f") 无 alpha"
  fi
done

echo ""
echo "=== 6. shared scheme ==="
if [ -f "$PROJ/xcshareddata/xcschemes/ScribaMobile.xcscheme" ]; then
  ok "ScribaMobile.xcscheme 存在"
else
  no "缺 shared scheme，xcodebuild -scheme 会失败"
fi

echo ""
if [ "$fail" -ne 0 ]; then
  echo "===== 校验失败 ====="
  exit 1
fi
echo "===== 校验全部通过 ====="
