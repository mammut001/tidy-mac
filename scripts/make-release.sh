#!/usr/bin/env bash
# 构建一次可应用内更新的发布：Release 构建 → zip → Sparkle EdDSA 签名 → appcast.xml。
# 做法与 Kanjo 的 scripts/make-appcast.sh 相同。
#
# 用法：scripts/make-release.sh <version> <build-number>
#   例：scripts/make-release.sh 0.2.0 2
#
# 第一次发布前（一次性）：
#   1. 生成签名密钥（私钥存在钥匙串账号 "tidymac"，不会离开这台 Mac）：
#        build/ReleaseDerivedData/SourcePackages/artifacts/sparkle/Sparkle/bin/generate_keys --account tidymac
#      把打印出的公钥写进 config/sparkle-public-ed-key.txt。
#   2. 在 GitHub 上建好 mammut001/tidy-mac（或改下面的 REPO_SLUG 与 project.yml 的 TIDYMAC_SPARKLE_FEED_URL）。
#
# 产物：build/release/TidyMac-<version>-macos.zip 与 build/release/appcast.xml，
# 两个一起作为 v<version> release 的资源上传；SUFeedURL 指向 releases/latest/download/appcast.xml。
#
# 签名：Developer ID（Hardened Runtime + 时间戳），Sparkle 的嵌套组件由内向外重签；
# 然后用 notarytool 公证并 staple，再压 zip。身份与公证配置可用环境变量覆盖：
#   TIDYMAC_CODESIGN_IDENTITY（默认钥匙串里第一个 "Developer ID Application"）
#   TIDYMAC_NOTARY_PROFILE（默认 kanjo-notary：同一个开发者账号）
#   TIDYMAC_SKIP_NOTARIZE=1 只签名不公证（本地试验用，不能发布）
#   TIDYMAC_ALLOW_DIRTY=1 跳过「工作区干净、HEAD 已在 origin/main 上」检查（只用于本地试验）：
#       自动改成只签名不公证，并在 build/release 里留下 UNPUBLISHABLE 标记，不能发布。
#
# 发布前核对：工作区干净、HEAD 在 origin/main 上、v<版本> 还没有 tag、project.yml 的版本与参数一致、
# build 号严格大于已发布的最大 build 号；构建后核对 Info.plist 的版本/build/公钥/更新源；
# 最终 zip 会解开重新验签、验公证（stapler / spctl）并用 sign_update --verify 校验写进 appcast 的签名。
# 这些纯逻辑核对在 scripts/release_checks.py（单测 scripts/test_release_checks.py，verify.sh 会跑）。
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
REPO_SLUG="mammut001/tidy-mac"
KEYCHAIN_ACCOUNT="tidymac"
PLACEHOLDER="REPLACE_WITH_TIDYMAC_SPARKLE_PUBLIC_KEY"
DERIVED="build/ReleaseDerivedData"
OUT="build/release"
CHECKS=(python3 scripts/release_checks.py)
FEED_URL="https://github.com/$REPO_SLUG/releases/latest/download/appcast.xml"

VERSION="${1:-}"; BUILD_NUMBER="${2:-}"
VERSION="${VERSION#v}"
if [[ ! "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ || ! "$BUILD_NUMBER" =~ ^[0-9]+$ ]]; then
    echo "Usage: $0 <X.Y.Z> <integer build number>" >&2
    exit 2
fi

PUBLIC_KEY="$(tr -d '[:space:]' < config/sparkle-public-ed-key.txt 2>/dev/null || true)"
if [[ -z "$PUBLIC_KEY" || "$PUBLIC_KEY" == "$PLACEHOLDER" ]]; then
    echo "config/sparkle-public-ed-key.txt 里还是占位符：先运行 generate_keys --account $KEYCHAIN_ACCOUNT（见脚本开头）。" >&2
    exit 1
fi

# ---- 发布前核对：只发布已经在 origin/main 上的、干净的、版本号一致的提交 ----
UNPUBLISHABLE=0
if [[ "${TIDYMAC_ALLOW_DIRTY:-0}" == 1 ]]; then
    UNPUBLISHABLE=1
    export TIDYMAC_SKIP_NOTARIZE=1
    echo "!! TIDYMAC_ALLOW_DIRTY=1：跳过 git 状态检查，只签名不公证，产物不能发布" >&2
else
    if [[ -n "$(git status --porcelain)" ]]; then
        echo "工作区有未提交的改动，拒绝发布（本地试验可设 TIDYMAC_ALLOW_DIRTY=1，产物不能发布）：" >&2
        git status --short >&2
        exit 1
    fi
    git fetch --quiet origin main || { echo "git fetch origin main 失败，无法确认 HEAD 已在 origin/main 上" >&2; exit 1; }
    if ! git merge-base --is-ancestor HEAD origin/main; then
        echo "HEAD 还不在 origin/main 上：先合并/推送，再发布（v$VERSION 要对应远端上的那个提交）。" >&2
        exit 1
    fi
    if git rev-parse -q --verify "refs/tags/v$VERSION" >/dev/null; then
        echo "tag v$VERSION 已经存在：这个版本已发布过，请换新的版本号和 build 号。" >&2
        exit 1
    fi
fi
"${CHECKS[@]}" project --version "$VERSION" --build "$BUILD_NUMBER"
# 在删除旧产物之前读旧 appcast（同版本号的旧条目会被忽略）。
"${CHECKS[@]}" build-floor --version "$VERSION" --build "$BUILD_NUMBER" --tags-from-git --appcast "$OUT/appcast.xml"

IDENTITY="${TIDYMAC_CODESIGN_IDENTITY:-}"
if [[ -z "$IDENTITY" ]]; then
    IDENTITY="$(security find-identity -v -p codesigning | awk -F'"' '/Developer ID Application/ {print $2; exit}')"
fi
[[ -n "$IDENTITY" ]] || { echo "no Developer ID Application identity in the keychain" >&2; exit 1; }
NOTARY_PROFILE="${TIDYMAC_NOTARY_PROFILE:-kanjo-notary}"

mkdir -p "$OUT"
# 清掉上一次（可能失败的）运行留下的产物，免得旧 appcast / 别的版本的 zip 被误传。screenshots 等不动。
rm -f "$OUT"/appcast.xml "$OUT"/notary.json "$OUT"/UNPUBLISHABLE "$OUT"/TidyMac-*-macos.zip
if [[ "$UNPUBLISHABLE" == 1 || "${TIDYMAC_SKIP_NOTARIZE:-0}" == 1 ]]; then
    echo "未公证 / 未核对 git 状态的试验产物，不能发布。" > "$OUT/UNPUBLISHABLE"
fi
echo "==> building Release $VERSION ($BUILD_NUMBER)"
xcodebuild -project TidyMac.xcodeproj -scheme TidyMac -configuration Release \
    -destination 'platform=macOS' -derivedDataPath "$DERIVED" \
    "MARKETING_VERSION=$VERSION" "CURRENT_PROJECT_VERSION=$BUILD_NUMBER" \
    "TIDYMAC_SPARKLE_PUBLIC_KEY=$PUBLIC_KEY" \
    "SWIFT_ACTIVE_COMPILATION_CONDITIONS=" build > "$OUT/build.log" 2>&1 || { tail -40 "$OUT/build.log"; exit 1; }

BUILT="$DERIVED/Build/Products/Release/TidyMac.app"
STAGE="$OUT/stage"
rm -rf "$STAGE"; mkdir -p "$STAGE"
APP="$STAGE/Tidy Mac.app"
ditto "$BUILT" "$APP"

# 构建产物必须正是要发布的那份：版本、build 号、公钥、更新源都对，没有残留占位符。
"${CHECKS[@]}" plist --plist "$APP/Contents/Info.plist" --version "$VERSION" --build "$BUILD_NUMBER" \
    --public-key "$PUBLIC_KEY" --feed-url "$FEED_URL"

# 主程序的 entitlements 取 Xcode 展开后的那份（$(PRODUCT_BUNDLE_IDENTIFIER) 已替换）。
ENTITLEMENTS="$OUT/TidyMac.entitlements.plist"
codesign -d --entitlements - --xml "$BUILT" > "$ENTITLEMENTS" 2>/dev/null
# 调试用的 get-task-allow 会让公证直接拒绝（plutil 会把键名里的点当成路径，所以用 PlistBuddy）。
/usr/libexec/PlistBuddy -c "Delete :com.apple.security.get-task-allow" "$ENTITLEMENTS" >/dev/null 2>&1 || true
if grep -q "get-task-allow" "$ENTITLEMENTS"; then
    echo "could not strip get-task-allow from $ENTITLEMENTS" >&2
    exit 1
fi

echo "==> signing with $IDENTITY"
SIGN=(codesign --force --options runtime --timestamp --sign "$IDENTITY")
xattr -cr "$APP"
FW="$APP/Contents/Frameworks/Sparkle.framework"
# Sparkle 由内向外重签；Downloader.xpc 自带沙盒 + 网络 entitlements，必须保留。
"${SIGN[@]}" "$FW/Versions/B/XPCServices/Installer.xpc"
"${SIGN[@]}" --preserve-metadata=entitlements "$FW/Versions/B/XPCServices/Downloader.xpc"
"${SIGN[@]}" "$FW/Versions/B/Autoupdate"
"${SIGN[@]}" "$FW/Versions/B/Updater.app"
"${SIGN[@]}" "$FW"
"${SIGN[@]}" --entitlements "$ENTITLEMENTS" "$APP"
codesign --verify --deep --strict "$APP"

# 沙盒与「应用本体无网络权限」是产品约束，发布包也要守住。
ENT="$(codesign -d --entitlements - --xml "$STAGE/Tidy Mac.app" 2>/dev/null)"
grep -q "com.apple.security.app-sandbox" <<<"$ENT" || { echo "release is not sandboxed" >&2; exit 1; }
if grep -q "com.apple.security.network" <<<"$ENT"; then
    echo "release has a network entitlement; updates must go through Sparkle's XPC services" >&2
    exit 1
fi

ZIP="$OUT/TidyMac-$VERSION-macos.zip"
rm -f "$ZIP"
ditto -c -k --sequesterRsrc --keepParent "$APP" "$ZIP"

if [[ "${TIDYMAC_SKIP_NOTARIZE:-0}" != 1 ]]; then
    echo "==> notarizing with profile '$NOTARY_PROFILE' (takes a few minutes)"
    xcrun notarytool submit "$ZIP" --keychain-profile "$NOTARY_PROFILE" --wait --output-format json > "$OUT/notary.json"
    python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print("    status:", d.get("status")); sys.exit(0 if d.get("status")=="Accepted" else 1)' "$OUT/notary.json" \
        || { echo "notarization failed; see: xcrun notarytool log <id> --keychain-profile $NOTARY_PROFILE" >&2; exit 1; }
    xcrun stapler staple "$APP"
    spctl --assess --type execute -vv "$APP"
    # 压进 zip 的必须是 staple 过的那份。
    rm -f "$ZIP"
    ditto -c -k --sequesterRsrc --keepParent "$APP" "$ZIP"
fi

SIGN_UPDATE="$DERIVED/SourcePackages/artifacts/sparkle/Sparkle/bin/sign_update"
[[ -x "$SIGN_UPDATE" ]] || { echo "sign_update not found at $SIGN_UPDATE" >&2; exit 1; }
SIGNATURE="$("$SIGN_UPDATE" --account "$KEYCHAIN_ACCOUNT" -p "$ZIP" | tail -n 1 | tr -d '[:space:]')"
[[ ${#SIGNATURE} -ge 40 ]] || { echo "unexpected sign_update output" >&2; exit 1; }

# 对最终 zip 做一次独立复核：解开后重新验签、验公证，并核对 Info.plist 与 appcast 里的签名。
VERIFY_DIR="$(mktemp -d)"
trap 'rm -rf "$VERIFY_DIR"' EXIT
ditto -x -k "$ZIP" "$VERIFY_DIR"
FINAL_APP="$VERIFY_DIR/Tidy Mac.app"
[[ -d "$FINAL_APP" ]] || { echo "final zip does not contain 'Tidy Mac.app'" >&2; exit 1; }
codesign --verify --deep --strict "$FINAL_APP"
"${CHECKS[@]}" plist --plist "$FINAL_APP/Contents/Info.plist" --version "$VERSION" --build "$BUILD_NUMBER" \
    --public-key "$PUBLIC_KEY" --feed-url "$FEED_URL"
if [[ "${TIDYMAC_SKIP_NOTARIZE:-0}" != 1 ]]; then
    xcrun stapler validate "$FINAL_APP"
    spctl --assess --type execute -vv "$FINAL_APP"
fi
"$SIGN_UPDATE" --account "$KEYCHAIN_ACCOUNT" --verify "$ZIP" "$SIGNATURE" \
    || { echo "sign_update --verify rejected the signature for $ZIP" >&2; exit 1; }
rm -rf "$VERIFY_DIR"; trap - EXIT

LENGTH="$(stat -f %z "$ZIP")"
DOWNLOAD_URL="https://github.com/$REPO_SLUG/releases/download/v$VERSION/TidyMac-$VERSION-macos.zip"
NOTES_URL="https://github.com/$REPO_SLUG/releases/tag/v$VERSION"
PUB_DATE="$(LC_ALL=C date -u '+%a, %d %b %Y %H:%M:%S +0000')"

cat > "$OUT/appcast.xml" <<XML
<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
  <channel>
    <title>Tidy Mac</title>
    <link>https://github.com/$REPO_SLUG/releases/latest/download/appcast.xml</link>
    <description>Tidy Mac — in-app updates.</description>
    <item>
      <title>Version $VERSION</title>
      <pubDate>$PUB_DATE</pubDate>
      <sparkle:version>$BUILD_NUMBER</sparkle:version>
      <sparkle:shortVersionString>$VERSION</sparkle:shortVersionString>
      <sparkle:minimumSystemVersion>26.0</sparkle:minimumSystemVersion>
      <sparkle:releaseNotesLink>$NOTES_URL</sparkle:releaseNotesLink>
      <enclosure url="$DOWNLOAD_URL" length="$LENGTH" sparkle:edSignature="$SIGNATURE" type="application/octet-stream" />
    </item>
  </channel>
</rss>
XML
xmllint --noout "$OUT/appcast.xml"

echo
if [[ -e "$OUT/UNPUBLISHABLE" ]]; then
    echo "DO NOT UPLOAD: 这是未公证或未核对 git 状态的试验产物（见 $OUT/UNPUBLISHABLE）。"
    exit 0
fi
echo "Upload to the v$VERSION release of $REPO_SLUG:"
echo "  $ZIP"
echo "  $OUT/appcast.xml"
