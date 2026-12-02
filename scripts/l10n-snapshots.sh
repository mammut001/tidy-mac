#!/usr/bin/env bash
# 每种界面语言各跑一遍快照与布局测试，图片输出到 build/L10n-Previews/<lang>/。
# 布局测试（UIAppearanceTests）会检查菜单栏面板高度等上限：译文过长时在这里失败。
#
# 用法：scripts/l10n-snapshots.sh [lang ...]   默认 zh-Hans en fr ja ko hi
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
LANGS=("$@")
[[ ${#LANGS[@]} -eq 0 ]] && LANGS=(zh-Hans en fr ja ko hi)
status=0
for lang in "${LANGS[@]}"; do
    out="$ROOT/build/L10n-Previews/$lang"
    rm -rf "$out"; mkdir -p "$out"
    TEST_RUNNER_TIDYMAC_SNAPSHOT_DIR="$out" TEST_RUNNER_TIDYMAC_UI_PREVIEW_DIR="$out" \
    xcodebuild -project TidyMac.xcodeproj -scheme TidyMac -destination 'platform=macOS' \
        -derivedDataPath build/TestDerivedData CODE_SIGNING_ALLOWED=NO \
        -testLanguage "$lang" test \
        -only-testing:TidyMacTests/SnapshotTests -only-testing:TidyMacTests/UIAppearanceTests \
        > "$out/test.log" 2>&1
    result=$(grep -E "Test run with" "$out/test.log" | tail -1)
    echo "$lang: ${result:-no result (see $out/test.log)}"
    grep -q "TEST SUCCEEDED" "$out/test.log" || status=1
done
exit $status
