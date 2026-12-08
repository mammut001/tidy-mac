#!/bin/bash
# 生成固定位置的本机试用应用；不安装登录项、不请求通知、不启动应用。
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
preview=0
while [[ $# -gt 0 ]]; do
    case "$1" in
        --validation)
            bundle_id="com.example.TidyMac.m6validation"
            derived="build/M6ValidationDerivedData"
            app_name="Tidy Mac Validation.app"
            manifest_name="VALIDATION-BUILD.json"
            shift
            ;;
        --dev)
            compilation_conditions="DEBUG DEV_TOOLS"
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
        *)
            echo 'Usage: bash scripts/build-local.sh [--validation] [--dev] [--preview]' >&2
            exit 2
            ;;
    esac
done

# 应用内更新的公钥：文件里是真实公钥才传进去，否则保留占位符（更新不启用）。
sparkle_args=()
sparkle_key_file="config/sparkle-public-ed-key.txt"
if [[ -f "$sparkle_key_file" && "$preview" != 1 ]]; then
    sparkle_key="$(tr -d '[:space:]' < "$sparkle_key_file")"
    if [[ -n "$sparkle_key" && "$sparkle_key" != "REPLACE_WITH_TIDYMAC_SPARKLE_PUBLIC_KEY" ]]; then
        sparkle_args=("TIDYMAC_SPARKLE_PUBLIC_KEY=$sparkle_key")
    fi
fi

mkdir -p build
build_log="build/${manifest_name%.json}.log"
if ! xcodebuild -project TidyMac.xcodeproj -scheme TidyMac -configuration Debug \
    -destination 'platform=macOS' -derivedDataPath "$derived" \
    "PRODUCT_BUNDLE_IDENTIFIER=$bundle_id" \
    "SWIFT_ACTIVE_COMPILATION_CONDITIONS=$compilation_conditions" ${sparkle_args[@]+"${sparkle_args[@]}"} build > "$build_log" 2>&1; then
    tail -60 "$build_log"
    exit 1
fi

python3 - "$derived/Build/Products/Debug/TidyMac.app" "build/$app_name" "build/$manifest_name" <<'PY'
from pathlib import Path
import datetime, json, os, plistlib, shutil, subprocess, sys, tempfile

source, destination, manifest = [Path(p).resolve() for p in sys.argv[1:]]
subprocess.run(['codesign', '--verify', '--deep', '--strict', str(source)], check=True)
entitlements = subprocess.run(
    ['codesign', '-d', '--entitlements', '-', '--xml', str(source)],
    capture_output=True, check=True
)
permissions = plistlib.loads(entitlements.stdout)
for key in ['com.apple.security.app-sandbox', 'com.apple.security.files.user-selected.read-write',
            'com.apple.security.files.bookmarks.app-scope']:
    if permissions.get(key) is not True:
        raise SystemExit('Missing required entitlement: ' + key)
for key in ['com.apple.security.network.client', 'com.apple.security.network.server']:
    if permissions.get(key):
        raise SystemExit('Unexpected network entitlement: ' + key)

stage = Path(tempfile.mkdtemp(prefix='.tidymac-local-', dir=destination.parent))
backup = stage / 'Previous.app'
try:
    candidate = stage / destination.name
    shutil.copytree(source, candidate, symlinks=True)
    subprocess.run(['codesign', '--verify', '--deep', '--strict', str(candidate)], check=True)
    if destination.exists():
        os.replace(destination, backup)
    try:
        os.replace(candidate, destination)
    except BaseException:
        if backup.exists():
            os.replace(backup, destination)
        raise
finally:
    shutil.rmtree(stage)

info = plistlib.loads((destination / 'Contents/Info.plist').read_bytes())
revision = subprocess.check_output(['git', 'rev-parse', '--short', 'HEAD'], text=True).strip()
dirty = bool(subprocess.check_output(['git', 'status', '--porcelain'], text=True).strip())
metadata = {
    'builtAtUTC': datetime.datetime.now(datetime.timezone.utc).isoformat(),
    'appPath': str(destination), 'bundleIdentifier': info['CFBundleIdentifier'],
    'version': info['CFBundleShortVersionString'], 'minimumOS': info['LSMinimumSystemVersion'],
    'sourceRevision': revision, 'workingTreeDirty': dirty,
    'signature': 'ad-hoc; local trial only; not notarized',
    'sandboxVerified': True, 'networkEntitlements': False,
    'inAppUpdates': info.get('SUPublicEDKey', '') not in ('', 'REPLACE_WITH_TIDYMAC_SPARKLE_PUBLIC_KEY'),
}
manifest.write_text(json.dumps(metadata, ensure_ascii=False, indent=2) + '\n')
print('已生成：' + str(destination))
print('构建记录：' + str(manifest))
print('沙盒与签名检查通过；未注册登录项、未请求通知、未启动应用。')
PY
