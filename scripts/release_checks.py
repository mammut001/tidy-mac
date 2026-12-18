#!/usr/bin/env python3
"""make-release.sh 的发布前后核对，抽成独立脚本以便单测（见 scripts/test_release_checks.py）。

子命令（出错时打印原因并以非 0 退出）：
  project  --version X.Y.Z --build N [--file project.yml]
      project.yml 里的 MARKETING_VERSION / CURRENT_PROJECT_VERSION 必须等于要发布的版本，
      否则打出来的包和提交到仓库的源码不是同一个版本。
  build-floor --version X.Y.Z --build N [--appcast PATH] [--tags-from-git]
      build 号必须严格大于所有已发布 tag 里 project.yml 的 build 号，也大于现有 appcast 里别的版本的
      sparkle:version（Sparkle 比较 CFBundleVersion，不变大就不会提示更新）。
  plist    --plist Info.plist --version X.Y.Z --build N --public-key KEY --feed-url URL
      构建产物的 Info.plist 必须正是要发布的那份：版本、build 号、公钥、更新源，且没有残留占位符。
"""
from __future__ import annotations

import argparse
import plistlib
import re
import subprocess
import sys
import xml.etree.ElementTree as ET

SPARKLE_NS = "http://www.andymatuschak.org/xml-namespaces/sparkle"
PLACEHOLDER_KEY = "REPLACE_WITH_TIDYMAC_SPARKLE_PUBLIC_KEY"


def yml_values(text: str, key: str) -> list[str]:
    """project.yml 里所有 `key: value`（去掉引号）。"""
    return [
        m.group(1)
        for m in re.finditer(r'^\s*' + re.escape(key) + r'\s*:\s*"?([^"\s#]+)"?\s*(?:#.*)?$', text, re.M)
    ]


def check_project_yml(text: str, version: str, build: str) -> list[str]:
    errors: list[str] = []
    for key, want in (("MARKETING_VERSION", version), ("CURRENT_PROJECT_VERSION", build)):
        got = yml_values(text, key)
        if not got:
            errors.append(f"project.yml 里找不到 {key}")
        elif any(v != want for v in got):
            errors.append(f"project.yml 的 {key} 是 {sorted(set(got))}，与要发布的 {want} 不一致；先改 project.yml 并提交")
    return errors


def appcast_items(xml_text: str) -> list[tuple[str, str]]:
    """appcast 里每个 item 的 (shortVersionString, sparkle:version)。"""
    root = ET.fromstring(xml_text)
    items: list[tuple[str, str]] = []
    for item in root.iter("item"):
        short = item.findtext(f"{{{SPARKLE_NS}}}shortVersionString") or ""
        build = item.findtext(f"{{{SPARKLE_NS}}}version") or ""
        items.append((short.strip(), build.strip()))
    return items


def check_build_floor(version: str, build: int, tag_builds: list[int], appcast: list[tuple[str, str]]) -> list[str]:
    """build 必须严格大于所有已发布 build。同版本号的 appcast 条目来自没发布成功的上一次运行，不算。"""
    prior = list(tag_builds)
    for short, b in appcast:
        if short == version:
            continue
        if b.isdigit():
            prior.append(int(b))
    if prior and build <= max(prior):
        return [f"build 号 {build} 必须大于已发布的最大 build 号 {max(prior)}（Sparkle 靠它判断是否更新）"]
    return []


def check_plist(info: dict, version: str, build: str, public_key: str, feed_url: str) -> list[str]:
    errors: list[str] = []
    expected = {
        "CFBundleShortVersionString": version,
        "CFBundleVersion": build,
        "SUPublicEDKey": public_key,
        "SUFeedURL": feed_url,
    }
    for key, want in expected.items():
        got = info.get(key)
        if got is None:
            errors.append(f"Info.plist 缺少 {key}")
        elif str(got) != want:
            errors.append(f"Info.plist 的 {key} 是 {got!r}，应为 {want!r}")
    for key, value in info.items():
        if isinstance(value, str) and ("$(" in value or PLACEHOLDER_KEY in value):
            errors.append(f"Info.plist 的 {key} 还留着占位符：{value!r}")
    return errors


def git(*args: str) -> str:
    return subprocess.run(["git", *args], check=True, capture_output=True, text=True).stdout


def tag_builds_from_git() -> list[int]:
    builds: list[int] = []
    for tag in git("tag", "--list", "v*").split():
        try:
            text = git("show", f"{tag}:project.yml")
        except subprocess.CalledProcessError:
            continue
        builds += [int(v) for v in yml_values(text, "CURRENT_PROJECT_VERSION") if v.isdigit()]
    return builds


def report(errors: list[str]) -> int:
    for e in errors:
        print(f"release check failed: {e}", file=sys.stderr)
    return 1 if errors else 0


def main(argv: list[str]) -> int:
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = p.add_subparsers(dest="cmd", required=True)

    a = sub.add_parser("project")
    a.add_argument("--version", required=True)
    a.add_argument("--build", required=True)
    a.add_argument("--file", default="project.yml")

    b = sub.add_parser("build-floor")
    b.add_argument("--version", required=True)
    b.add_argument("--build", required=True, type=int)
    b.add_argument("--appcast")
    b.add_argument("--tags-from-git", action="store_true")

    c = sub.add_parser("plist")
    c.add_argument("--plist", required=True)
    c.add_argument("--version", required=True)
    c.add_argument("--build", required=True)
    c.add_argument("--public-key", required=True)
    c.add_argument("--feed-url", required=True)

    args = p.parse_args(argv)
    if args.cmd == "project":
        with open(args.file, encoding="utf-8") as f:
            return report(check_project_yml(f.read(), args.version, args.build))
    if args.cmd == "build-floor":
        tags = tag_builds_from_git() if args.tags_from_git else []
        items: list[tuple[str, str]] = []
        if args.appcast:
            try:
                with open(args.appcast, encoding="utf-8") as f:
                    items = appcast_items(f.read())
            except FileNotFoundError:
                pass
            except ET.ParseError as e:
                return report([f"现有 appcast 不是合法 XML（{e}），删掉后重试"])
        return report(check_build_floor(args.version, args.build, tags, items))
    with open(args.plist, "rb") as f:
        info = plistlib.load(f)
    return report(check_plist(info, args.version, args.build, args.public_key, args.feed_url))


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
