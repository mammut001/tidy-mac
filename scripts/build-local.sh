#!/bin/bash
# 生成固定位置的本机试用应用；不安装登录项、不请求通知、不启动应用。
# 默认不嵌入正式 Sparkle 更新公钥（避免未发布构建被线上正式版自动覆盖）；
# 只有显式传 --with-updates 且不是 --dev / --validation / --preview 时才嵌入。
set -euo pipefail

project_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$project_root"

# 工程文件漏了源文件时，xcodebuild 会在链接阶段才报错；先核对一遍。
python3 scripts/check-project.py

bundle_id="com.example.TidyMac.dev"
derived="build/RunDerivedData"
app_name="Tidy Mac.app"
manifest_name="LOCAL-BUILD.json"
# 试用包默认不含开发探针（--tech-spike / --dev-flow / --autosort-demo …）：
# 它们会读写指定目录，不该出现在用户日常运行的应用里。需要时加 --dev。
compilation_conditions="DEBUG"
dev=0
validation=0
preview=0
with_updates=0
force=0
while [[ $# -gt 0 ]]; do
    case "$1" in
        --validation)
            bundle_id="com.example.TidyMac.m6validation"
            derived="build/M6ValidationDerivedData"
            app_name="Tidy Mac Validation.app"
            manifest_name="VALIDATION-BUILD.json"
            validation=1
            shift
            ;;
        --dev)
            compilation_conditions="DEBUG DEV_TOOLS"
            dev=1
            shift
            ;;
        --preview)
            # 独立预览：另一个应用 ID → 另一个沙盒容器，碰不到正在使用的那份的设置、授权与记录；
            # 不带更新公钥，预览版不会检查或安装更新。
            bundle_id="com.example.TidyMac.preview"
            derived="build/PreviewDerivedData"
            app_name="Tidy Mac Preview.app"
            manifest_name="PREVIEW-BUILD.json"
            preview=1
            shift
            ;;
        --with-updates)
            with_updates=1
            shift
            ;;
        --force)
            force=1
            shift
            ;;
        *)
            echo 'Usage: bash scripts/build-local.sh [--validation] [--dev] [--preview] [--with-updates] [--force]' >&2
            exit 2
            ;;
    esac
done

# 应用内更新公钥决策：默认不嵌入，只有显式 --with-updates 且非 --dev/--validation/--preview 才嵌入。
decide_args=(--key-file "config/sparkle-public-ed-key.txt")
[[ "$with_updates" == 1 ]] && decide_args+=(--with-updates)
[[ "$dev" == 1 ]] && decide_args+=(--dev)
[[ "$validation" == 1 ]] && decide_args+=(--validation)
[[ "$preview" == 1 ]] && decide_args+=(--preview)
sparkle_key="$(python3 scripts/build_local_helper.py decide-key "${decide_args[@]}")"
sparkle_args=()
if [[ -n "$sparkle_key" ]]; then
    sparkle_args=("TIDYMAC_SPARKLE_PUBLIC_KEY=$sparkle_key")
fi

mkdir -p build
build_log="build/${manifest_name%.json}.log"
# 先在 xcodebuild 之前检查目标：正在运行、团队签名、build 号更高的目标会被拒绝，
# 免得等整轮构建跑完才失败。安装时还会再核对一次。
preflight_args=(--dest "build/$app_name")
[[ "$force" == 1 ]] && preflight_args+=(--force)
python3 scripts/build_local_helper.py preflight "${preflight_args[@]}"

if ! xcodebuild -project TidyMac.xcodeproj -scheme TidyMac -configuration Debug \
    -destination 'platform=macOS' -derivedDataPath "$derived" \
    -onlyUsePackageVersionsFromResolvedFile \
    "PRODUCT_BUNDLE_IDENTIFIER=$bundle_id" \
    "SWIFT_ACTIVE_COMPILATION_CONDITIONS=$compilation_conditions" ${sparkle_args[@]+"${sparkle_args[@]}"} build > "$build_log" 2>&1; then
    tail -60 "$build_log"
    exit 1
fi

install_args=(
    --source "$derived/Build/Products/Debug/TidyMac.app"
    --dest "build/$app_name"
    --manifest "build/$manifest_name"
)
if [[ "$with_updates" == 1 ]]; then
    install_args+=(--expect-updates --expected-key "$sparkle_key")
fi
if [[ "$force" == 1 ]]; then
    install_args+=(--force)
fi
python3 scripts/build_local_helper.py install "${install_args[@]}"
