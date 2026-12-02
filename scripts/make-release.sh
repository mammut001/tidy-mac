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
# 签名：默认 ad-hoc。设了 TIDYMAC_CODESIGN_IDENTITY（Developer ID）就用它签；
# 公证需要另外开启 Hardened Runtime 并跑 notarytool，这一步还没接入。
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
REPO_SLUG="mammut001/tidy-mac"
KEYCHAIN_ACCOUNT="tidymac"
PLACEHOLDER="REPLACE_WITH_TIDYMAC_SPARKLE_PUBLIC_KEY"
DERIVED="build/ReleaseDerivedData"
OUT="build/release"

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

SIGN_ARGS=()
if [[ -n "${TIDYMAC_CODESIGN_IDENTITY:-}" ]]; then
    SIGN_ARGS=("CODE_SIGN_IDENTITY=$TIDYMAC_CODESIGN_IDENTITY")
fi

mkdir -p "$OUT"
echo "==> building Release $VERSION ($BUILD_NUMBER)"
xcodebuild -project TidyMac.xcodeproj -scheme TidyMac -configuration Release \
    -destination 'platform=macOS' -derivedDataPath "$DERIVED" \
    "MARKETING_VERSION=$VERSION" "CURRENT_PROJECT_VERSION=$BUILD_NUMBER" \
    "TIDYMAC_SPARKLE_PUBLIC_KEY=$PUBLIC_KEY" \
    ${SIGN_ARGS[@]+"${SIGN_ARGS[@]}"} build > "$OUT/build.log" 2>&1 || { tail -40 "$OUT/build.log"; exit 1; }

BUILT="$DERIVED/Build/Products/Release/TidyMac.app"
STAGE="$OUT/stage"
rm -rf "$STAGE"; mkdir -p "$STAGE"
ditto "$BUILT" "$STAGE/Tidy Mac.app"
codesign --verify --deep --strict "$STAGE/Tidy Mac.app"

# 沙盒与「应用本体无网络权限」是产品约束，发布包也要守住。
ENT="$(codesign -d --entitlements - --xml "$STAGE/Tidy Mac.app" 2>/dev/null)"
grep -q "com.apple.security.app-sandbox" <<<"$ENT" || { echo "release is not sandboxed" >&2; exit 1; }
if grep -q "com.apple.security.network" <<<"$ENT"; then
    echo "release has a network entitlement; updates must go through Sparkle's XPC services" >&2
    exit 1
fi

ZIP="$OUT/TidyMac-$VERSION-macos.zip"
rm -f "$ZIP"
ditto -c -k --sequesterRsrc --keepParent "$STAGE/Tidy Mac.app" "$ZIP"

SIGN_UPDATE="$DERIVED/SourcePackages/artifacts/sparkle/Sparkle/bin/sign_update"
[[ -x "$SIGN_UPDATE" ]] || { echo "sign_update not found at $SIGN_UPDATE" >&2; exit 1; }
SIGNATURE="$("$SIGN_UPDATE" --account "$KEYCHAIN_ACCOUNT" -p "$ZIP" | tail -n 1 | tr -d '[:space:]')"
[[ ${#SIGNATURE} -ge 40 ]] || { echo "unexpected sign_update output" >&2; exit 1; }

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
echo "Upload to the v$VERSION release of $REPO_SLUG:"
echo "  $ZIP"
echo "  $OUT/appcast.xml"
