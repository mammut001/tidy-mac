#!/usr/bin/env bash
# 构建一次可应用内更新的发布：Release 构建 → zip → Sparkle EdDSA 签名 → appcast.xml。
# 做法与 Kanjo 的 scripts/make-appcast.sh 相同。
#
# 用法：scripts/make-release.sh <version> <build-number> [notes-file]
#   例：scripts/make-release.sh 0.2.0 2 docs/release-notes/0.2.0.md
#   不传 notes-file 时默认读 TIDYMAC_NOTES_FILE 或 docs/release-notes/<version>.md（缺失或为空直接中止）。
#
# 第一次发布前（一次性）：
#   1. 生成签名密钥（私钥存在钥匙串账号 "tidymac"，不会离开这台 Mac）：
#        build/ReleaseDerivedData/SourcePackages/artifacts/sparkle/Sparkle/bin/generate_keys --account tidymac
#      把打印出的公钥写进 config/sparkle-public-ed-key.txt，并把私钥备份到本机以外的安全位置（丢失后老用户无法自动更新）。
#   2. 在 GitHub 上建好 mammut001/tidy-mac（或改下面的 REPO_SLUG 与 project.yml 的 TIDYMAC_SPARKLE_FEED_URL）。
#
# 产物：build/release/TidyMac-<version>-macos.zip 与 build/release/appcast.xml（外加记录构建提交与 zip sha256 的
# build/release/BUILD-SOURCE.json），由 scripts/publish-release.sh <version> <build-number>（先 dry-run，确认后加 --publish）
# 打 tag 并上传。
# 另存符号文件：build/release/dSYMs/TidyMac-<version>-<build>.dSYM.zip（不要上传到公开 release，也不要删除）。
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
# build 号严格大于已发布的最大 build 号；xcodebuild 成功后立刻再核对 HEAD 与工作区（构建期间源码被改过就中止）；
# 构建后核对 Info.plist 的版本/build/公钥/更新源；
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

VERSION="${1:-}"; BUILD_NUMBER="${2:-}"; NOTES_ARG="${3:-}"
VERSION="${VERSION#v}"
if [[ ! "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ || ! "$BUILD_NUMBER" =~ ^[0-9]+$ ]]; then
    echo "Usage: $0 <X.Y.Z> <integer build number> [notes-file]" >&2
    exit 2
fi

NOTES_FILE="${NOTES_ARG:-${TIDYMAC_NOTES_FILE:-docs/release-notes/$VERSION.md}}"
if [[ ! -s "$NOTES_FILE" ]]; then
    echo "缺少发布说明文件或内容为空：${NOTES_FILE}（可用第三个参数或 TIDYMAC_NOTES_FILE 指定）" >&2
    exit 1
fi

# 发布说明是唯一一份到构建后期才读的源码文件：先拷一份到临时目录，之后只用这份拷贝生成 appcast，
# 免得构建期间别的 session 改了这个文件，appcast 里的说明和构建时的那份对不上。
NOTES_TMP="$(mktemp -d)"
trap 'rm -rf "$NOTES_TMP"' EXIT
NOTES_COPY="$NOTES_TMP/release-notes.md"
cp "$NOTES_FILE" "$NOTES_COPY"

PUBLIC_KEY="$(tr -d '[:space:]' < config/sparkle-public-ed-key.txt 2>/dev/null || true)"
if [[ -z "$PUBLIC_KEY" || "$PUBLIC_KEY" == "$PLACEHOLDER" ]]; then
    echo "config/sparkle-public-ed-key.txt 里还是占位符：先运行 generate_keys --account ${KEYCHAIN_ACCOUNT}（见脚本开头）。" >&2
    exit 1
fi

GENERATE_KEYS="$DERIVED/SourcePackages/artifacts/sparkle/Sparkle/bin/generate_keys"
verify_keychain_public_key() {
    local kc_pub
    kc_pub="$("$GENERATE_KEYS" --account "$KEYCHAIN_ACCOUNT" -p | tail -n 1 | tr -d '[:space:]')"
    if [[ -z "$kc_pub" || "$kc_pub" != "$PUBLIC_KEY" ]]; then
        echo "钥匙串账号 '$KEYCHAIN_ACCOUNT' 的 Sparkle 公钥与 config/sparkle-public-ed-key.txt 不一致！" >&2
        echo "  钥匙串：$kc_pub" >&2
        echo "  配置文件：$PUBLIC_KEY" >&2
        exit 1
    fi
}
if [[ -x "$GENERATE_KEYS" ]]; then
    verify_keychain_public_key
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

# 记下这次构建对应的提交，最后写进 BUILD-SOURCE.json：publish-release.sh 靠它确认 zip 来自它要打 tag 的那个提交。
# 放在 git 检查之后、构建之前——之后 main 上再合别的提交，产物就和 HEAD 对不上了。
SOURCE_COMMIT="$(git rev-parse HEAD)"
"${CHECKS[@]}" project --version "$VERSION" --build "$BUILD_NUMBER"
"${CHECKS[@]}" sparkle-pin
# 在删除旧产物之前读旧 appcast（同版本号的旧条目会被忽略）。
"${CHECKS[@]}" build-floor --version "$VERSION" --build "$BUILD_NUMBER" --tags-from-git --appcast "$OUT/appcast.xml"

IDENTITY="${TIDYMAC_CODESIGN_IDENTITY:-}"
if [[ -z "$IDENTITY" ]]; then
    IDENTITY="$(security find-identity -v -p codesigning | awk -F'"' '/Developer ID Application/ {print $2; exit}')"
fi
[[ -n "$IDENTITY" ]] || { echo "no Developer ID Application identity in the keychain" >&2; exit 1; }
NOTARY_PROFILE="${TIDYMAC_NOTARY_PROFILE:-kanjo-notary}"

mkdir -p "$OUT"
# 清掉上一次（可能失败的）运行留下的产物，免得旧 appcast / 别的版本的 zip 被误传。screenshots 和 dSYMs/ 不动。
rm -f "$OUT"/appcast.xml "$OUT"/notary.json "$OUT"/UNPUBLISHABLE "$OUT"/BUILD-SOURCE.json "$OUT"/TidyMac-*-macos.zip
if [[ "$UNPUBLISHABLE" == 1 || "${TIDYMAC_SKIP_NOTARIZE:-0}" == 1 ]]; then
    echo "未公证 / 未核对 git 状态的试验产物，不能发布。" > "$OUT/UNPUBLISHABLE"
fi
echo "==> building Release $VERSION ($BUILD_NUMBER)"
xcodebuild -project TidyMac.xcodeproj -scheme TidyMac -configuration Release \
    -destination 'platform=macOS' -derivedDataPath "$DERIVED" \
    -onlyUsePackageVersionsFromResolvedFile \
    "MARKETING_VERSION=$VERSION" "CURRENT_PROJECT_VERSION=$BUILD_NUMBER" \
    "TIDYMAC_SPARKLE_PUBLIC_KEY=$PUBLIC_KEY" \
    "SWIFT_ACTIVE_COMPILATION_CONDITIONS=" build > "$OUT/build.log" 2>&1 || { tail -40 "$OUT/build.log"; exit 1; }

# xcodebuild 一成功就核对源码树：构建期间别的 session 在这个 checkout 里改了源码或切了分支，
# 编出来的 app 就不再是 SOURCE_COMMIT 那份（哪怕它之后又改回去、树又干净了）。
# 只查这一次：之后改源码影响不到已经编好的 app，再查只会白扔一份已公证的产物。
if [[ "$UNPUBLISHABLE" != 1 ]]; then
    "${CHECKS[@]}" build-tree --expect-commit "$SOURCE_COMMIT" \
        || { echo "构建期间的源码变动已使这份产物无法对应 ${SOURCE_COMMIT}，本次不写 BUILD-SOURCE.json。" >&2; exit 1; }
fi

# 构建完成后确保钥匙串私钥与随包公钥一致（防止首次构建前 DERIVED 不存在跳过预检）。
[[ -x "$GENERATE_KEYS" ]] || { echo "generate_keys not found at $GENERATE_KEYS" >&2; exit 1; }
verify_keychain_public_key

BUILT="$DERIVED/Build/Products/Release/TidyMac.app"
DSYM_SRC="$DERIVED/Build/Products/Release/TidyMac.app.dSYM"
STAGE="$OUT/stage"
rm -rf "$STAGE"; mkdir -p "$STAGE"
APP="$STAGE/Tidy Mac.app"
ditto "$BUILT" "$APP"

# 构建产物必须正是要发布的那份：版本、build 号、公钥、更新源和 Sparkle 锁定版本都对，没有残留占位符。
"${CHECKS[@]}" plist --plist "$APP/Contents/Info.plist" --version "$VERSION" --build "$BUILD_NUMBER" \
    --public-key "$PUBLIC_KEY" --feed-url "$FEED_URL"
"${CHECKS[@]}" sparkle-pin --framework "$APP/Contents/Frameworks/Sparkle.framework"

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
# Sparkle 由内向外重签；Sparkle 2.10.1 默认不给 Downloader.xpc 加沙盒（entitlements 为空字典），
# 用 --preserve-metadata=entitlements 只是原样保留上游配置。签完逐项验签并检查 entitlements。
"${SIGN[@]}" "$FW/Versions/B/XPCServices/Installer.xpc"
"${SIGN[@]}" --preserve-metadata=entitlements "$FW/Versions/B/XPCServices/Downloader.xpc"
"${SIGN[@]}" "$FW/Versions/B/Autoupdate"
"${SIGN[@]}" "$FW/Versions/B/Updater.app"
"${SIGN[@]}" "$FW"
"${SIGN[@]}" --entitlements "$ENTITLEMENTS" "$APP"
codesign --verify --deep --strict "$APP"

ENT_TMP="$(mktemp -d)"
for comp in \
    "$FW/Versions/B/XPCServices/Installer.xpc" \
    "$FW/Versions/B/XPCServices/Downloader.xpc" \
    "$FW/Versions/B/Autoupdate" \
    "$FW/Versions/B/Updater.app" \
    "$FW"; do
    codesign --verify --strict "$comp"
    comp_name="$(basename "$comp")"
    ent_file="$ENT_TMP/$comp_name.entitlements.xml"
    codesign -d --entitlements - --xml "$comp" > "$ent_file" 2>/dev/null || true
    "${CHECKS[@]}" sparkle-entitlements --name "$comp_name" --xml-file "$ent_file"
done
rm -rf "$ENT_TMP"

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

# 对最终 zip 做一次独立复核：解开后重新验签、验公证，校验 Info.plist、EdDSA（钥匙串 + 纯 Python 公钥）与 dSYM UUID。
VERIFY_DIR="$(mktemp -d)"
trap 'rm -rf "${VERIFY_DIR:-}" "$NOTES_TMP"' EXIT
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
FINAL_PUB_KEY="$(/usr/libexec/PlistBuddy -c 'Print :SUPublicEDKey' "$FINAL_APP/Contents/Info.plist")"
python3 scripts/ed25519_verify.py --public-key-b64 "$FINAL_PUB_KEY" --signature-b64 "$SIGNATURE" --file "$ZIP"

# 核对并归档 dSYM（绝不上传到公开 release，也不要在清理时删除）。
[[ -d "$DSYM_SRC" ]] || { echo "dSYM not found at $DSYM_SRC" >&2; exit 1; }
"${CHECKS[@]}" dsym-match --dsym "$DSYM_SRC" --binary "$FINAL_APP/Contents/MacOS/TidyMac"
DSYM_DIR="$OUT/dSYMs"
mkdir -p "$DSYM_DIR"
DSYM_ZIP="$DSYM_DIR/TidyMac-$VERSION-$BUILD_NUMBER.dSYM.zip"
DSYM_TMP="$DSYM_ZIP.tmp.$$"
rm -f "$DSYM_TMP"
ditto -c -k --sequesterRsrc --keepParent "$DSYM_SRC" "$DSYM_TMP"
mv -f "$DSYM_TMP" "$DSYM_ZIP"

python3 scripts/release_appcast.py \
    --plist "$FINAL_APP/Contents/Info.plist" \
    --zip "$ZIP" \
    --signature "$SIGNATURE" \
    --notes "$NOTES_COPY" \
    --repo-slug "$REPO_SLUG" \
    --output "$OUT/appcast.xml"
xmllint --noout "$OUT/appcast.xml"

# 记录这份产物的来源：publish-release.sh 会要求这里的 commit 等于它要打 tag 的 HEAD，
# 并核对 zip 的 sha256，避免把别的提交构建的 zip 发布到新 tag 上。
python3 - "$OUT" "$SOURCE_COMMIT" "$VERSION" "$BUILD_NUMBER" "$ZIP" <<'PY'
import hashlib, json, os, sys

out, commit, version, build, zip_path = sys.argv[1:6]
h = hashlib.sha256()
with open(zip_path, "rb") as f:
    for chunk in iter(lambda: f.read(1024 * 1024), b""):
        h.update(chunk)
source = {"commit": commit, "version": version, "build": build, "zipSha256": h.hexdigest()}
tmp = os.path.join(out, "BUILD-SOURCE.json.tmp")
with open(tmp, "w", encoding="utf-8") as f:
    json.dump(source, f, ensure_ascii=False, indent=2, sort_keys=True)
    f.write("\n")
os.replace(tmp, os.path.join(out, "BUILD-SOURCE.json"))
PY
rm -rf "$VERIFY_DIR" "$NOTES_TMP"; trap - EXIT

echo
echo "已归档符号文件（仅本机留存，不要上传到公开 release）：$DSYM_ZIP"
if [[ -e "$OUT/UNPUBLISHABLE" ]]; then
    echo "DO NOT UPLOAD: 这是未公证或未核对 git 状态的试验产物（见 $OUT/UNPUBLISHABLE）。"
    exit 0
fi
echo "下一步：先执行 dry-run 核对发布计划，再加 --publish 正式发布："
echo "  bash scripts/publish-release.sh $VERSION $BUILD_NUMBER --notes-file $NOTES_FILE"
echo "  (待上传文件：$ZIP 与 $OUT/appcast.xml；不要上传 $DSYM_ZIP)"
