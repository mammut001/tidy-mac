#!/usr/bin/env bash
# 把源码里的界面文字同步进 TidyMac/Resources/Localizable.xcstrings，并列出缺的译文。
#
# 用法：scripts/l10n-sync.sh [--prune]
#   --prune  删掉源码已经不用（stale）的条目
#
# 原理：编译时 Swift 编译器会为每个文件输出 .stringsdata（SwiftUI 字面量、String(localized:) 都在里面），
# 再用 Xcode 自带的 xcstringstool sync 合并进目录——和 Xcode 界面里的「同步」完全一样。
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
DERIVED="build/L10nDerivedData"
CATALOG="TidyMac/Resources/Localizable.xcstrings"

xcodebuild -project TidyMac.xcodeproj -scheme TidyMac -configuration Debug \
    -destination 'platform=macOS' -derivedDataPath "$DERIVED" \
    CODE_SIGNING_ALLOWED=NO SWIFT_EMIT_LOC_STRINGS=YES build > build/l10n-build.log 2>&1 \
    || { grep -E "error:" build/l10n-build.log | head -20; exit 1; }

STRINGSDATA=$(find "$DERIVED/Build/Intermediates.noindex/TidyMac.build" -name '*.stringsdata' -path '*Objects-normal*')
# shellcheck disable=SC2086
xcrun xcstringstool sync "$CATALOG" --stringsdata $STRINGSDATA

python3 "$ROOT/scripts/l10n_tool.py" ${1:+"$1"} report
