#!/usr/bin/env python3
"""检查 TidyMac.xcodeproj 与磁盘上的源文件是否一致。

project.yml 用目录通配，工程文件由 XcodeGen 生成后提交进仓库。
漏掉文件时工程照样能打开，但那些文件不参与编译，链接阶段才报「找不到类型」；
反过来，工程里引用了已删除的文件，构建直接失败。两种情况都要在构建前拦住。

只按文件名比对（工程文件里不带完整路径）。同名文件放在不同目录时，
这个检查发现不了「引用了另一个同名文件」，但那种情况本来也不会漏编译。
"""

from pathlib import Path
import re
import subprocess
import sys

root = Path(__file__).resolve().parent.parent
pbxproj = (root / "TidyMac.xcodeproj" / "project.pbxproj").read_text(encoding="utf-8")

tracked = subprocess.run(
    ["git", "ls-files", "TidyMac", "TidyMacTests"],
    cwd=root, capture_output=True, text=True, check=True,
).stdout.split()

on_disk = {Path(path).name for path in tracked if path.endswith(".swift")}
# 只认文件引用和编译条目；`lastKnownFileType = sourcecode.swift` 这类类型标记不算文件名。
in_project = set(re.findall(r"path = ([A-Za-z0-9_.-]+\.swift)", pbxproj))
in_project |= set(re.findall(r"/\* ([A-Za-z0-9_.-]+\.swift) in (?:Sources|Resources) \*/", pbxproj))

missing = sorted(on_disk - in_project)
dangling = sorted(name for name in in_project - on_disk if not (root / "TidyMac" / name).exists()
                  and not (root / "TidyMacTests" / name).exists())

if missing or dangling:
    if missing:
        print("工程文件缺少这些源文件（它们不会参与编译）：", file=sys.stderr)
        for name in missing:
            print("  " + name, file=sys.stderr)
    if dangling:
        print("工程文件引用了磁盘上不存在的文件（构建会失败）：", file=sys.stderr)
        for name in dangling:
            print("  " + name, file=sys.stderr)
    print("重新生成工程：xcodegen generate", file=sys.stderr)
    sys.exit(1)

print(f"工程文件与磁盘一致（{len(on_disk)} 个源文件）。")
