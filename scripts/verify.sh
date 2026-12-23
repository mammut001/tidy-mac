#!/bin/bash
# 提交前的一键检查：工程文件与磁盘一致 → 全量测试（测试宿主自动隔离，不碰真实目录）。
# 用法：bash scripts/verify.sh
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."

python3 scripts/check-project.py
python3 scripts/release_checks.py sparkle-pin
python3 scripts/test_ed25519_verify.py
python3 scripts/test_release_appcast.py
python3 scripts/test_release_checks.py
python3 scripts/test_build_local_helper.py
python3 scripts/test_publish_release.py

mkdir -p build/verify
rm -rf build/verify/TestResults.xcresult build/verify/xcodebuild.log
xcodebuild -project TidyMac.xcodeproj -scheme TidyMac -configuration Debug \
    -destination 'platform=macOS' -derivedDataPath build/TestDerivedData \
    -onlyUsePackageVersionsFromResolvedFile \
    -resultBundlePath build/verify/TestResults.xcresult \
    CODE_SIGNING_ALLOWED=NO test 2>&1 | tee build/verify/xcodebuild.log
