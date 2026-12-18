#!/bin/bash
# 提交前的一键检查：工程文件与磁盘一致 → 全量测试（测试宿主自动隔离，不碰真实目录）。
# 用法：bash scripts/verify.sh
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."

python3 scripts/check-project.py
python3 scripts/test_release_checks.py

xcodebuild -project TidyMac.xcodeproj -scheme TidyMac -configuration Debug \
    -destination 'platform=macOS' -derivedDataPath build/TestDerivedData \
    CODE_SIGNING_ALLOWED=NO test
