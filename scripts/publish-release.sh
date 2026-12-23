#!/usr/bin/env bash
# 核对并发布已经由 scripts/make-release.sh 构建好的版本：
#   默认 dry-run（只做全部预检并打印发布计划，不打 tag、不推送、不创建 release）。
#   只有显式传入 --publish 才会执行：打 annotated tag → 只推送该 tag →
#   gh release create --verify-tag（显式两个文件，不用 --target、不用通配符）→
#   轮询线上 appcast → 单次下载 zip → 校验长度、sha256、EdDSA 公钥签名、codesign、stapler。
#
# 用法：scripts/publish-release.sh <X.Y.Z> <build> [--notes-file PATH] [--publish]
#
# 预检还会核对 build/release/BUILD-SOURCE.json（make-release.sh 写入）：记录的提交必须是 HEAD、
# zip 的 sha256 必须对得上，否则拒绝发布——防止把别的提交构建的包打到新 tag 上。
# 打 tag 之后某一步失败（推送、gh release create）时，tag 已经指向 HEAD，直接重跑同一条命令即可从失败处继续。
# release 已经建好（这个版本已公开）之后复核失败时，重跑同一条命令只会重跑线上复核，不再打 tag、不再上传；
# 真要撤回就 gh release edit <tag> --draft，让 releases/latest 回落到上一个 release。
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

REPO_SLUG="mammut001/tidy-mac"
KEYCHAIN_ACCOUNT="tidymac"
PLACEHOLDER="REPLACE_WITH_TIDYMAC_SPARKLE_PUBLIC_KEY"
OUT="build/release"
DERIVED="build/ReleaseDerivedData"
FEED_URL="https://github.com/$REPO_SLUG/releases/latest/download/appcast.xml"
CHECKS=(python3 scripts/release_checks.py)
POLL_ATTEMPTS="${TIDYMAC_PUBLISH_POLL_ATTEMPTS:-12}"
POLL_INTERVAL="${TIDYMAC_PUBLISH_POLL_INTERVAL:-5}"
SIGN_UPDATE="${TIDYMAC_SIGN_UPDATE:-$DERIVED/SourcePackages/artifacts/sparkle/Sparkle/bin/sign_update}"

VERSION=""
BUILD_NUMBER=""
NOTES_FILE=""
PUBLISH=0

# release 一旦创建成功，这个版本就已经公开了：之后的任何失败（appcast 轮询超时、下载断了、
# sha256 / 签名 / codesign / stapler 没过）都要在退出时说清楚，而不是只留一句短错误。
RELEASE_LIVE=0

while [[ $# -gt 0 ]]; do
    case "$1" in
        --publish)
            PUBLISH=1
            shift
            ;;
        --notes-file)
            NOTES_FILE="${2:-}"
            [[ -n "$NOTES_FILE" ]] || { echo "--notes-file 需要路径参数" >&2; exit 2; }
            shift 2
            ;;
        -h|--help)
            echo "Usage: $0 <X.Y.Z> <integer build number> [--notes-file PATH] [--publish]"
            exit 0
            ;;
        *)
            if [[ -z "$VERSION" ]]; then
                VERSION="${1#v}"
            elif [[ -z "$BUILD_NUMBER" ]]; then
                BUILD_NUMBER="$1"
            else
                echo "未知参数：$1" >&2
                echo "Usage: $0 <X.Y.Z> <integer build number> [--notes-file PATH] [--publish]" >&2
                exit 2
            fi
            shift
            ;;
    esac
done

if [[ ! "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ || ! "$BUILD_NUMBER" =~ ^[0-9]+$ ]]; then
    echo "Usage: $0 <X.Y.Z> <integer build number> [--notes-file PATH] [--publish]" >&2
    exit 2
fi

TAG="v$VERSION"
ZIP="$OUT/TidyMac-$VERSION-macos.zip"
APPCAST="$OUT/appcast.xml"
DOWNLOAD_URL="https://github.com/$REPO_SLUG/releases/download/$TAG/TidyMac-$VERSION-macos.zip"
NOTES_FILE="${NOTES_FILE:-docs/release-notes/$VERSION.md}"

if [[ ! -s "$NOTES_FILE" ]]; then
    echo "缺少发布说明文件或内容为空：${NOTES_FILE}（可用 --notes-file 指定）" >&2
    exit 1
fi

PUBLIC_KEY="$(tr -d '[:space:]' < config/sparkle-public-ed-key.txt 2>/dev/null || true)"
if [[ -z "$PUBLIC_KEY" || "$PUBLIC_KEY" == "$PLACEHOLDER" ]]; then
    echo "config/sparkle-public-ed-key.txt 里还是占位符或为空" >&2
    exit 1
fi

# ---- 预检（dry-run 与 --publish 都执行） ----
echo "==> 预检 $TAG (build $BUILD_NUMBER)"

TMP_DIR="$(mktemp -d)"
# 退出时总是清掉临时目录；如果 release 已经建好（这个版本已经公开），再说明白现在是什么状态。
on_exit() {
    local status=$?
    rm -rf "$TMP_DIR"
    if [[ "$status" != 0 && "$RELEASE_LIVE" == 1 ]]; then
        echo "" >&2
        echo "!! ${VERSION} (build ${BUILD_NUMBER}) 的 GitHub release 已经在线上，也就是已经公开了。" >&2
        echo "   装了旧版的用户在默认设置下会在 6 小时内看到并下载它。" >&2
        echo "   - 只是线上复核没通过（appcast 还没更新、下载断了、CDN 太慢）：" >&2
        echo "     直接重跑同一条命令，会跳过 tag 和上传，只重跑线上复核：$0 $VERSION $BUILD_NUMBER --publish" >&2
        echo "   - 如果 sha256、签名、codesign 或 stapler 核对真的失败了（包本身有问题），把这个 release 撤回草稿：" >&2
        echo "     gh release edit $TAG --repo $REPO_SLUG --draft" >&2
        echo "     撤回后 releases/latest 会回落到上一个 release，不会再把这个包发给用户；" >&2
        echo "     已经下载到用户机器上的副本收不回来。" >&2
    fi
    exit "$status"
}
trap on_exit EXIT

if [[ -n "$(git status --porcelain)" ]]; then
    echo "工作区有未提交的改动，拒绝发布：" >&2
    git status --short >&2
    exit 1
fi

BRANCH="$(git branch --show-current)"
if [[ "$BRANCH" != "main" ]]; then
    echo "当前分支是 '$BRANCH'，必须在 'main' 分支上发布" >&2
    exit 1
fi

git fetch --quiet origin main || { echo "git fetch origin main 失败" >&2; exit 1; }
HEAD_SHA="$(git rev-parse HEAD)"
ORIGIN_SHA="$(git rev-parse origin/main)"
if [[ "$HEAD_SHA" != "$ORIGIN_SHA" ]]; then
    echo "HEAD ($HEAD_SHA) 与 origin/main ($ORIGIN_SHA) 不一致，拒绝发布" >&2
    exit 1
fi

if git rev-parse -q --verify "refs/tags/$TAG" >/dev/null; then
    LOCAL_TAG_COMMIT="$(git rev-parse -q --verify "refs/tags/$TAG^{commit}")"
else
    LOCAL_TAG_COMMIT=""
fi

# 远端 tag 可能指向 annotated tag 对象，取解引用后的提交（ls-remote 的 ^{} 行）。
# 注意要用通配符模式，git ls-remote 传精确 ref 时不输出 ^{} 行；awk 里再按完整 ref 名过滤。
REMOTE_TAGS="$(git ls-remote --tags origin "refs/tags/${TAG}*" || true)"
REMOTE_TAG_COMMIT="$(awk -v t="refs/tags/$TAG" '$2 == t "^{}" {print $1; exit}' <<<"$REMOTE_TAGS")"
if [[ -z "$REMOTE_TAG_COMMIT" ]]; then
    REMOTE_TAG_COMMIT="$(awk -v t="refs/tags/$TAG" '$2 == t {print $1; exit}' <<<"$REMOTE_TAGS")"
fi

# 上次在打 tag 之后失败（例如 gh release create 断了）时，允许从失败的那一步继续：
# tag 必须已经指向 HEAD_SHA，且线上确实还没有这个 release。
RESUME=0
# release 已经发布（不是草稿、资产齐全）时，只重跑发布后的线上复核：不再打 tag、不再上传。
VERIFY_ONLY=0
if [[ -n "$LOCAL_TAG_COMMIT" && "$LOCAL_TAG_COMMIT" != "$HEAD_SHA" ]]; then
    echo "本地已存在 tag ${TAG}（指向 ${LOCAL_TAG_COMMIT}，不是 HEAD ${HEAD_SHA}），请换新的版本号" >&2
    exit 1
fi
if [[ -n "$REMOTE_TAG_COMMIT" && "$REMOTE_TAG_COMMIT" != "$HEAD_SHA" ]]; then
    echo "远端已存在 tag ${TAG}（指向 ${REMOTE_TAG_COMMIT}，不是 HEAD ${HEAD_SHA}），请换新的版本号" >&2
    exit 1
fi
if [[ -n "$LOCAL_TAG_COMMIT" || -n "$REMOTE_TAG_COMMIT" ]]; then
    RELEASE_JSON="$TMP_DIR/release-view.json"
    if gh release view "$TAG" --repo "$REPO_SLUG" --json isDraft,assets > "$RELEASE_JSON" 2>/dev/null; then
        if "${CHECKS[@]}" published-release --json-file "$RELEASE_JSON" \
            --require-asset "TidyMac-$VERSION-macos.zip" --require-asset "appcast.xml"; then
            VERIFY_ONLY=1
            RELEASE_LIVE=1
            echo "==> tag ${TAG} 与 GitHub release 都已经发布：只重跑线上复核，不再打 tag、不再上传"
        else
            echo "tag ${TAG} 与 GitHub release 都已经存在：这个版本已发布过，请换新的版本号和 build 号。" >&2
            echo "  如果上次是在上传资产的中途断掉（release 只建了一半），先运行 gh release view $TAG --repo $REPO_SLUG 确认，" >&2
            echo "  删掉这个不完整的 release（gh release delete $TAG --repo $REPO_SLUG --yes，保留 tag）后再重跑本脚本。" >&2
            exit 1
        fi
    else
        RESUME=1
        echo "==> tag ${TAG} 已存在且指向 HEAD（${HEAD_SHA}），但还没有 GitHub release：从失败的那一步继续"
    fi
fi

"${CHECKS[@]}" project --version "$VERSION" --build "$BUILD_NUMBER"

# 校验 build 号严格大于线上 appcast 的 sparkle:version。
# 续跑时线上 appcast 可能已经是这一版（上次上传到一半），此时放行。
LIVE_PRE_APPCAST="$TMP_DIR/live-pre-appcast.xml"
curl -sSLf "$FEED_URL" -o "$LIVE_PRE_APPCAST" \
    || { echo "无法读取线上 appcast：$FEED_URL" >&2; exit 1; }
LIVE_PRE_VERSION="$("${CHECKS[@]}" appcast-info --appcast "$LIVE_PRE_APPCAST" --print-field shortVersionString)"
LIVE_PRE_BUILD="$("${CHECKS[@]}" appcast-info --appcast "$LIVE_PRE_APPCAST" --print-field version)"
if [[ "$RESUME" == 1 && "$LIVE_PRE_VERSION" == "$VERSION" && "$LIVE_PRE_BUILD" == "$BUILD_NUMBER" ]]; then
    echo "==> 线上 appcast 已经是 $VERSION ($BUILD_NUMBER)，续跑不再要求 build 号更大"
elif [[ "$VERIFY_ONLY" == 1 ]]; then
    echo "==> 这个 release 已经发布：线上 appcast 可能已经是 $VERSION ($BUILD_NUMBER)，不再要求 build 号更大"
else
    "${CHECKS[@]}" appcast-info --appcast "$LIVE_PRE_APPCAST" --require-live-build-lt "$BUILD_NUMBER"
fi

# 校验 HEAD 的 verify 工作流已 completed/success。
CI_JSON="$TMP_DIR/ci-runs.json"
gh run list --repo "$REPO_SLUG" --commit "$HEAD_SHA" --workflow verify.yml \
    --json status,conclusion,workflowName > "$CI_JSON" \
    || { echo "无法读取 GitHub Actions 运行记录" >&2; exit 1; }
"${CHECKS[@]}" ci-run --json-file "$CI_JSON" --workflow verify.yml

# 校验 build/release 里只有本次要上传的 zip 和 appcast，且 EdDSA 签名与本地 zip 匹配；
# BUILD-SOURCE.json 必须记录 HEAD_SHA，zip 的 sha256 也要对得上（防止上传别的提交构建的包）。
"${CHECKS[@]}" release-dir --dir "$OUT" --version "$VERSION" --build "$BUILD_NUMBER" \
    --repo-slug "$REPO_SLUG" --public-key "$PUBLIC_KEY" --expect-commit "$HEAD_SHA"

echo "==> 预检通过（HEAD=${HEAD_SHA}）"

if [[ "$PUBLISH" != 1 ]]; then
    echo
    echo "[DRY-RUN] 未传入 --publish，不执行任何写入操作。正式发布将执行："
    if [[ "$VERIFY_ONLY" == 1 ]]; then
        echo "  （这个 release 已经发布：只重跑线上复核，不创建 tag、不推送、不上传）"
    else
        if [[ "$RESUME" != 1 ]]; then
            echo "  1. git tag -a $TAG -m \"Release $TAG (build $BUILD_NUMBER)\" $HEAD_SHA"
        fi
        if [[ -z "$REMOTE_TAG_COMMIT" ]]; then
            echo "  2. git push origin refs/tags/$TAG"
        fi
        echo "  3. gh release create $TAG --repo $REPO_SLUG --verify-tag --title \"Tidy Mac $TAG\" --notes-file $NOTES_FILE $ZIP $APPCAST"
    fi
    echo "  4. 轮询 $FEED_URL 直到出现 $VERSION ($BUILD_NUMBER)"
    echo "  5. 下载一次线上 zip 并校验：长度、sha256、EdDSA 公钥签名、sign_update --verify（若可用）、codesign、stapler validate"
    exit 0
fi

# ---- 正式发布（续跑时跳过已经完成的步骤，已发布时只做复核） ----
if [[ "$VERIFY_ONLY" == 1 ]]; then
    echo "==> 跳过打 tag、推送与上传：${TAG} 已经在线上，只重跑发布后复核"
else
    if [[ "$RESUME" != 1 ]]; then
        echo "==> 创建 annotated tag $TAG 并推送到 origin"
        git tag -a "$TAG" -m "Release $TAG (build $BUILD_NUMBER)" "$HEAD_SHA"
    elif [[ -z "$LOCAL_TAG_COMMIT" ]]; then
        echo "==> 远端已有 tag ${TAG}，补建本地 tag"
        git tag -a "$TAG" -m "Release $TAG (build $BUILD_NUMBER)" "$HEAD_SHA"
    fi
    if [[ -z "$REMOTE_TAG_COMMIT" ]]; then
        git push origin "refs/tags/$TAG" \
            || { echo "推送 tag 失败；修好后重跑同一条命令会从这一步继续（tag $TAG 已指向 ${HEAD_SHA}）。" >&2; exit 1; }
    fi

    echo "==> 创建 GitHub release 并上传两个显式文件"
    if ! gh release create "$TAG" --repo "$REPO_SLUG" --verify-tag \
        --title "Tidy Mac $TAG" --notes-file "$NOTES_FILE" \
        "$ZIP" "$APPCAST"; then
        echo "gh release create 失败；tag $TAG 已经指向 ${HEAD_SHA}，修好后重跑同一条命令会从这一步继续，不用换版本号。" >&2
        exit 1
    fi
    RELEASE_LIVE=1
fi

# ---- 发布后复核（绝不在上传完成前请求资源 URL） ----
echo "==> 轮询线上 appcast：$FEED_URL"
LIVE_APPCAST="$TMP_DIR/live-appcast.xml"
READY=0
for ((attempt = 1; attempt <= POLL_ATTEMPTS; attempt++)); do
    if curl -sSLf "$FEED_URL" -o "$LIVE_APPCAST" \
        && "${CHECKS[@]}" appcast-info --appcast "$LIVE_APPCAST" \
            --expect-version "$VERSION" \
            --expect-build "$BUILD_NUMBER" \
            --expect-url "$DOWNLOAD_URL" >/dev/null 2>&1; then
        READY=1
        break
    fi
    if ((attempt < POLL_ATTEMPTS && POLL_INTERVAL > 0)); then
        sleep "$POLL_INTERVAL"
    fi
done
if [[ "$READY" != 1 ]]; then
    echo "线上 appcast 在 ${POLL_ATTEMPTS} 次轮询后仍未更新到 $VERSION ($BUILD_NUMBER)" >&2
    exit 1
fi

LIVE_URL="$("${CHECKS[@]}" appcast-info --appcast "$LIVE_APPCAST" --print-field url)"
LIVE_LENGTH="$("${CHECKS[@]}" appcast-info --appcast "$LIVE_APPCAST" --print-field length)"
LIVE_SIG="$("${CHECKS[@]}" appcast-info --appcast "$LIVE_APPCAST" --print-field edSignature)"

echo "==> 单次下载线上 zip 并复核：$LIVE_URL"
DL_ZIP="$TMP_DIR/downloaded.zip"
curl -sSLf "$LIVE_URL" -o "$DL_ZIP"
"${CHECKS[@]}" zip-match --local "$ZIP" --remote "$DL_ZIP" --expect-length "$LIVE_LENGTH"
python3 scripts/ed25519_verify.py --public-key-b64 "$PUBLIC_KEY" --signature-b64 "$LIVE_SIG" --file "$DL_ZIP"
if [[ -x "$SIGN_UPDATE" ]]; then
    "$SIGN_UPDATE" --account "$KEYCHAIN_ACCOUNT" --verify "$DL_ZIP" "$LIVE_SIG" \
        || { echo "sign_update --verify 拒绝了线上 zip 签名" >&2; exit 1; }
fi

UNZIP_DIR="$TMP_DIR/unzipped"
mkdir -p "$UNZIP_DIR"
ditto -x -k "$DL_ZIP" "$UNZIP_DIR"
LIVE_APP="$UNZIP_DIR/Tidy Mac.app"
[[ -d "$LIVE_APP" ]] || { echo "线上 zip 解压后找不到 'Tidy Mac.app'" >&2; exit 1; }
codesign --verify --deep --strict "$LIVE_APP"
xcrun stapler validate "$LIVE_APP"

echo "==> 发布与线上复核全部通过：$TAG (build $BUILD_NUMBER)"
