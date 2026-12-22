#!/bin/bash
# 发版:构建 arm64 DMG(2026-11-02 用户裁定「不管 Intel」,不再 universal)
#   → EdDSA 签名 → 生成含 <description> 的 appcast.xml → 打印上传步骤。
#
#   bash Tools/release.sh 1.3.1.4
#   bash Tools/release.sh 1.3.1.4 --notes "- 修复 xxx"
#   bash Tools/release.sh 1.3.1.4 --notes-file notes.md
#   bash Tools/release.sh 1.3.1.4 --appcast-only    # 仅刷新既有 DMG 的 appcast.xml（免重编）
#
# 为什么是一条脚本而不是手敲五步:发版最容易错的就是"忘了签名 / 版本号没涨 / appcast 指向旧包 /
# 忘了给 Sparkle 写 <description> 更新日志"——那几种错都不会当场报错,而是等到用户点「检查更新…」才炸。
# 所以这里把口径写死:版本号必须显式传(不猜)、构建号自动用时间戳(单调递增,Sparkle 就靠它比大小)、
# 签名由 sign_update 实测、appcast 由 Tools/appcast_notes.py 统一生成并校验 XML 与更新日志。
set -euo pipefail

cd "$(dirname "$0")/.."
VERSION=""
NOTES_FILE="${GLANCE_NOTES_FILE:-}"
NOTES_INLINE="${GLANCE_NOTES:-}"
APPCAST_ONLY=0
ALLOW_EMPTY_NOTES=0
BUILD_OVERRIDE=""

while [ $# -gt 0 ]; do
  case "$1" in
    --notes-file)
      [ $# -ge 2 ] || { echo "✗ --notes-file 需要传文件路径"; exit 1; }
      NOTES_FILE="$2"
      shift 2
      ;;
    --notes)
      [ $# -ge 2 ] || { echo "✗ --notes 需要传日志文本"; exit 1; }
      NOTES_INLINE="$2"
      shift 2
      ;;
    --build)
      [ $# -ge 2 ] || { echo "✗ --build 需要传构建号"; exit 1; }
      BUILD_OVERRIDE="$2"
      shift 2
      ;;
    --appcast-only)
      APPCAST_ONLY=1
      shift
      ;;
    --allow-empty-notes)
      ALLOW_EMPTY_NOTES=1
      shift
      ;;
    -*)
      echo "✗ 未知参数: $1（支持 --notes / --notes-file / --appcast-only / --build / --allow-empty-notes）"
      exit 1
      ;;
    *)
      if [ -z "$VERSION" ]; then
        VERSION="$1"
      else
        echo "✗ 多余的位置参数: $1"
        exit 1
      fi
      shift
      ;;
  esac
done

[ -n "$VERSION" ] || { echo "用法:bash Tools/release.sh <版本号,如 1.3.1.4> [--notes \"...\"] [--notes-file <文件>] [--appcast-only]"; exit 1; }
TAG="v$VERSION"
PROJECT="Glance.xcodeproj"

# Sparkle 官方工具(sign_update / generate_appcast)。默认放缓存目录,不在仓库里。
TOOLS="${SPARKLE_TOOLS:-$HOME/Library/Caches/glance-sparkle}"
SPARKLE_VERSION="2.10.0"

if [ "$APPCAST_ONLY" != "1" ]; then
  echo "== 0/4 架构校验(发版要挡:键没人读 / 模块越界一律不许发出 ✓)"
  swift Tools/check-architecture.swift || { echo "✗ 架构校验没过,先修再发版"; exit 1; }
fi

echo "== 0/4 准备 Sparkle 工具"
if [ ! -x "$TOOLS/bin/sign_update" ]; then
  mkdir -p "$TOOLS"
  echo "   下载 Sparkle $SPARKLE_VERSION 工具到 $TOOLS"
  curl -sL "https://github.com/sparkle-project/Sparkle/releases/download/$SPARKLE_VERSION/Sparkle-$SPARKLE_VERSION.tar.xz" \
    | tar xJ -C "$TOOLS"
fi

DMG_PATH="$HOME/Desktop/Glance-$VERSION.dmg"
if [ "$APPCAST_ONLY" = "1" ]; then
  [ -f "$DMG_PATH" ] || { echo "✗ --appcast-only 找不到已有 DMG: $DMG_PATH"; exit 1; }
  if [ -n "$BUILD_OVERRIDE" ]; then
    BUILD="$BUILD_OVERRIDE"
  else
    BUILD=$(grep -m1 'CURRENT_PROJECT_VERSION = ' "$PROJECT/project.pbxproj" | sed 's/.*= \([0-9]*\);/\1/' | tr -d ' ')
  fi
  [ -n "$BUILD" ] || { echo "✗ 无法确定构建号，请传 --build <构建号>"; exit 1; }
  echo "== 1-2/4 复用已有 DMG（--appcast-only）: 版本 $VERSION / 构建 $BUILD"
else
  echo "== 1/4 写版本号 + 构建号(时间戳)"
  # ⚠️ 2026-09-15 病例:这里原来写的是
  #     PlistBuddy -c "Set :CFBundleShortVersionString $VERSION" Sources/Glance/Info.plist || true
  #   —— 那份局部 Info.plist 里**只有 Sparkle 的三个 SU* 键**,没有版本键 ✗;
  #   PlistBuddy 报错被 `|| true` **吞掉** ✗ ⇒ 版本号从未写进去 ⇒ 工程里写死的
  #   MARKETING_VERSION = 0.1.0 永远是它 ⇒ 包永远叫 Glance-0.1.0.dmg
  #   ⇒ release.sh 按 $VERSION 去找包必然 "no such file" ✗。第一次发版成功纯属巧合。
  # 现在:两个版本号都写**工程设置**(pbxproj 才是权威来源),并在打包后**断言**,
  # 让"包名对不上"这类错误当场炸,而不是等用户点「检查更新…」才发现。
  BUILD="${BUILD_OVERRIDE:-$(date +%Y%m%d%H%M)}"
  sed -i '' "s/MARKETING_VERSION = [0-9.]*;/MARKETING_VERSION = $VERSION;/g" "$PROJECT/project.pbxproj"
  sed -i '' "s/CURRENT_PROJECT_VERSION = [0-9]*;/CURRENT_PROJECT_VERSION = $BUILD;/g" "$PROJECT/project.pbxproj"
  grep -q "MARKETING_VERSION = $VERSION;" "$PROJECT/project.pbxproj" || { echo "✗ 版本号没写进工程设置,中止"; exit 1; }
  echo "   版本 $VERSION / 构建 $BUILD"

  echo "== 2/4 构建 DMG"
  bash Tools/make-dmg.sh "$HOME/Desktop" "$VERSION" | tail -3
fi

echo "== 3/4 EdDSA 签名 + 生成 appcast（含 Sparkle <description> 更新日志）"
# ⚠️ 这里**不用** Sparkle 的 generate_appcast(2026-09-15 病例):
# 它在归档里那个 App 的 Info.plist 缺 SUPublicEDKey、或它自己判断"不该签"时,
# 会**静默**生成一份没有 sparkle:edSignature 的 appcast(退出码 0、没有警告)——
# 结果就是:更新检查永远"没有新版本",而且沿着 appcast 一路查都看不出问题。
# 改成显式两步:sign_update 出签名 → Tools/appcast_notes.py 生成并校验带 <description> 的 XML。
if [ -n "${GLANCE_ED_KEY:-}" ]; then
  SIG_ARGS=(--ed-key-file "$GLANCE_ED_KEY")     # CI/多机:私钥文件
else
  SIG_ARGS=(--account glance)                    # 本机:登录钥匙串(首次会弹一次"始终允许")
fi
SIG=$("$TOOLS/bin/sign_update" "$DMG_PATH" "${SIG_ARGS[@]}")
echo "   签名:$SIG"

# 最低系统版本直接从工程设置读 —— 不要现去 xcodebuild 问一遍:
# 一旦那条命令失败,$() 会退化成空串,拼出来的路径就成了 "/Glance.app/...",
# PlistBuddy 会**真的在根目录创建** /Glance.app 再报"文件不存在"(2026-09-15 踩过两次)。
MIN_SYS=$(grep -m1 'MACOSX_DEPLOYMENT_TARGET = ' "$PROJECT/project.pbxproj" | sed 's/.*= \(.*\);/\1/' | tr -d ' ')
[ -n "$MIN_SYS" ] || MIN_SYS="14.0"

NOTES_ARGS=(--changelog "CHANGELOG.md")
[ -n "$NOTES_FILE" ] && NOTES_ARGS+=(--notes-file "$NOTES_FILE")
[ -n "$NOTES_INLINE" ] && NOTES_ARGS+=(--notes "$NOTES_INLINE")
[ "$ALLOW_EMPTY_NOTES" = "1" ] || NOTES_ARGS+=(--require-notes)

python3 Tools/appcast_notes.py \
  --version "$VERSION" \
  --build "$BUILD" \
  --min-sys "$MIN_SYS" \
  --tag "$TAG" \
  --dmg "$DMG_PATH" \
  --sig "$SIG" \
  --repo "cheney12138/glance" \
  --app "Glance" \
  --out "$HOME/Desktop/appcast.xml" \
  "${NOTES_ARGS[@]}"

echo "== 4/4 上传(gh 没装就照下面两条手点)"
if [ "$APPCAST_ONLY" = "1" ]; then
cat <<EOF

  产物:
    $HOME/Desktop/appcast.xml

  仅覆盖更新既有 release 的 appcast.xml:
    gh release upload $TAG "$HOME/Desktop/appcast.xml" --clobber --repo cheney12138/glance
EOF
else
cat <<EOF

  产物:
    $HOME/Desktop/Glance-$VERSION.dmg
    $HOME/Desktop/appcast.xml

  装了 gh 的话两条命令就够:
    gh release create $TAG "$HOME/Desktop/Glance-$VERSION.dmg" "$HOME/Desktop/appcast.xml" \\
      --title "Glance $VERSION" --notes "…"

  没装 gh:到 https://github.com/cheney12138/glance/releases/new 新建 $TAG,
  把**两个文件都**传上去当资产(appcast.xml 必须在最新那一版上 —— app 里的 SUFeedURL
  指向 releases/latest/download/appcast.xml,少传它更新就会断)。


    ⚠️ 发版说明**只写 3 条以内、用户能感知的变化** —— 逐条罗列修复的长篇没意义 ✗
       (用户 2026-09-23:「不用补充发版说明, 还都是中文的, 长篇大论, 又没什么意义」)
       完整改动交给 compare 链接:.../compare/v上版本...v这一版
  发完之后,别忘了把版本号/构建号这两处改动提交(否则下次发版会从旧号继续涨)。
EOF
fi
