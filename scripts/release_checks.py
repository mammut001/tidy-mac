#!/usr/bin/env python3
"""make-release.sh 与 publish-release.sh 的发布前后核对，抽成独立脚本以便单测（见 scripts/test_release_checks.py）。

子命令（出错时打印原因并以非 0 退出）：
  project  --version X.Y.Z --build N [--file project.yml]
      project.yml 里的 MARKETING_VERSION / CURRENT_PROJECT_VERSION 必须等于要发布的版本，
      否则打出来的包和提交到仓库的源码不是同一个版本。
  build-floor --version X.Y.Z --build N [--appcast PATH] [--tags-from-git]
      build 号必须严格大于所有已发布 tag 里 project.yml 的 build 号，也大于现有 appcast 里别的版本的
      sparkle:version（Sparkle 比较 CFBundleVersion，不变大就不会提示更新）。
  plist    --plist Info.plist --version X.Y.Z --build N --public-key KEY --feed-url URL
      构建产物的 Info.plist 必须正是要发布的那份：版本、build 号、公钥、更新源，且没有残留占位符。
  dsym-match --dsym PATH --binary PATH
      比对 dSYM 与最终包内二进制的 dwarfdump --uuid，每个架构都必须完全一致。
  sparkle-pin [--project-yml project.yml] [--resolved Package.resolved] [--framework Sparkle.framework]
      核对 Package.resolved 锁定了 Sparkle 且满足 project.yml 的 from 范围，并可选核对包内框架版本。
  sparkle-entitlements --name NAME --xml-file PATH
      核对重签后的 Sparkle 嵌套组件没有 get-task-allow；Downloader.xpc 若带沙盒则必须带 network.client。
  release-dir --dir build/release --version X.Y.Z --build N --repo-slug SLUG --public-key KEY [--expect-commit SHA]
      发布前核对 build/release 里只有目标 zip 和 appcast.xml（无 UNPUBLISHABLE、无旧版本 zip），
      且 appcast 字段与本地 zip、EdDSA 签名一致；传了 --expect-commit 时还要求 BUILD-SOURCE.json
      记录的提交等于它、zip 的 sha256 与记录一致（证明 zip 是由当前 HEAD 构建的）。
  build-tree --expect-commit SHA
      xcodebuild 成功之后立刻核对：HEAD 仍是构建开始时记下的 SHA，工作区仍然干净。构建期间别的
      session 改了源码或切了分支时，编出来的 app 就不是这个提交，zip 不能当它发布。
  published-release --json-file PATH --require-asset NAME [--require-asset NAME ...]
      核对 `gh release view TAG --json isDraft,assets` 的输出：release 必须已经发布（不是草稿）
      且带着指定的资产，才允许只重跑发布后的线上复核。
  appcast-info --appcast PATH [--print-field FIELD | --expect-version V --expect-build B --expect-url U --expect-length N --expect-signature S | --require-live-build-lt N]
      解析并核对线上或本地 appcast.xml 的最新条目。
  ci-run --json-file PATH [--workflow verify.yml]
      核对 gh run list 返回的 JSON 中，目标提交的 verify 工作流已 completed 且 conclusion 为 success。
  zip-match --local PATH --remote PATH --expect-length N
      核对下载的线上 zip 与本地 zip 的长度、sha256 以及 enclosure length 完全一致。
"""
from __future__ import annotations

import argparse
import hashlib
import json
import os
import plistlib
import re
import subprocess
import sys
import xml.etree.ElementTree as ET

SCRIPT_DIR = os.path.dirname(os.path.abspath(__file__))
if SCRIPT_DIR not in sys.path:
    sys.path.insert(0, SCRIPT_DIR)
import ed25519_verify  # noqa: E402

SPARKLE_NS = "http://www.andymatuschak.org/xml-namespaces/sparkle"
PLACEHOLDER_KEY = "REPLACE_WITH_TIDYMAC_SPARKLE_PUBLIC_KEY"
DEFAULT_RESOLVED = "TidyMac.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved"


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


def parse_dwarfdump_uuids(output: str) -> dict[str, str]:
    """解析 `dwarfdump --uuid` 输出为 {arch: UUID}（UUID 统一大写）。"""
    result: dict[str, str] = {}
    for match in re.finditer(r"UUID:\s*([0-9A-Fa-f-]+)\s*\(([^)\s]+)\)", output):
        uuid_val, arch = match.group(1).upper(), match.group(2)
        result[arch] = uuid_val
    return result


def check_dsym_uuids(dsym_uuids: dict[str, str], binary_uuids: dict[str, str]) -> list[str]:
    errors: list[str] = []
    if not dsym_uuids:
        errors.append("dSYM 里没有读取到任何架构的 UUID")
    if not binary_uuids:
        errors.append("应用二进制里没有读取到任何架构的 UUID")
    if errors:
        return errors
    all_arches = sorted(set(dsym_uuids) | set(binary_uuids))
    for arch in all_arches:
        if arch not in dsym_uuids:
            errors.append(f"dSYM 缺少架构 {arch}（应用二进制 UUID 为 {binary_uuids[arch]}）")
        elif arch not in binary_uuids:
            errors.append(f"应用二进制缺少架构 {arch}（dSYM UUID 为 {dsym_uuids[arch]}）")
        elif dsym_uuids[arch] != binary_uuids[arch]:
            errors.append(f"架构 {arch} 的 UUID 不一致：dSYM 为 {dsym_uuids[arch]}，应用二进制为 {binary_uuids[arch]}")
    return errors


def _parse_semver(raw: str) -> tuple[int, int, int] | None:
    m = re.fullmatch(r"(\d+)\.(\d+)\.(\d+)", raw.strip())
    if not m:
        return None
    return (int(m.group(1)), int(m.group(2)), int(m.group(3)))


def parse_project_sparkle_from(project_yml_text: str) -> str | None:
    """从 project.yml 的 packages.Sparkle 段读取 `from:` 版本。"""
    m = re.search(
        r"^\s*Sparkle:\s*\n(?:\s+.*\n)*?\s+from:\s*\"?([0-9]+\.[0-9]+\.[0-9]+)\"?\s*(?:#.*)?$",
        project_yml_text,
        re.M,
    )
    return m.group(1) if m else None


def parse_resolved_sparkle_version(resolved_json_text: str) -> str | None:
    data = json.loads(resolved_json_text)
    for pin in data.get("pins", []):
        if str(pin.get("identity", "")).lower() == "sparkle":
            version = pin.get("state", {}).get("version")
            return str(version).strip() if version else None
    return None


def version_satisfies_from(pinned: str, minimum: str) -> bool:
    """SwiftPM `from: X.Y.Z` 语义：X>=1 时为 [X.Y.Z, (X+1).0.0)，X==0 时为 [0.Y.Z, 0.(Y+1).0)。"""
    p = _parse_semver(pinned)
    m = _parse_semver(minimum)
    if p is None or m is None:
        return False
    if p < m:
        return False
    if m[0] >= 1:
        return p < (m[0] + 1, 0, 0)
    return p < (0, m[1] + 1, 0)


def check_sparkle_pin(
    project_yml_text: str,
    resolved_json_text: str,
    embedded_version: str | None = None,
) -> list[str]:
    errors: list[str] = []
    min_ver = parse_project_sparkle_from(project_yml_text)
    if not min_ver:
        errors.append("project.yml 里找不到 Sparkle 的 from 版本约束")
        return errors
    try:
        pinned = parse_resolved_sparkle_version(resolved_json_text)
    except json.JSONDecodeError as exc:
        return [f"Package.resolved 不是合法 JSON：{exc}"]
    if not pinned:
        errors.append("Package.resolved 里没有锁定 Sparkle 版本")
        return errors
    if not version_satisfies_from(pinned, min_ver):
        errors.append(f"Package.resolved 锁定的 Sparkle {pinned} 不满足 project.yml 的 from: {min_ver}")
    if embedded_version is not None and embedded_version.strip() != pinned:
        errors.append(f"包内 Sparkle.framework 版本是 {embedded_version!r}，与 Package.resolved 锁定的 {pinned!r} 不一致")
    return errors


def check_sparkle_component_entitlements(component_name: str, xml_bytes: bytes) -> list[str]:
    """核对 Sparkle 嵌套组件的 entitlements：不允许 get-task-allow；Downloader 若开沙盒则必须允许出站网络。"""
    stripped = xml_bytes.strip()
    if not stripped:
        return []
    try:
        ents = plistlib.loads(stripped)
    except Exception as exc:
        return [f"{component_name} 的 entitlements 解析失败：{exc}"]
    if not isinstance(ents, dict):
        return [f"{component_name} 的 entitlements 不是字典"]
    errors: list[str] = []
    if ents.get("com.apple.security.get-task-allow"):
        errors.append(f"{component_name} 残留调试权限 com.apple.security.get-task-allow")
    if component_name == "Downloader.xpc":
        if ents.get("com.apple.security.app-sandbox") is True and ents.get("com.apple.security.network.client") is not True:
            errors.append("Downloader.xpc 开启了沙盒但缺少 com.apple.security.network.client，更新将无法下载")
    return errors


def parse_appcast_latest(xml_text: str) -> dict[str, str]:
    """解析 appcast.xml 的第一个 item，返回关键字段字典。"""
    root = ET.fromstring(xml_text)
    item = root.find(".//item")
    if item is None:
        raise ValueError("appcast.xml 里没有找到 <item>")
    enclosure = item.find("enclosure")
    if enclosure is None:
        raise ValueError("appcast.xml 的 <item> 里没有找到 <enclosure>")
    return {
        "shortVersionString": (item.findtext(f"{{{SPARKLE_NS}}}shortVersionString") or "").strip(),
        "version": (item.findtext(f"{{{SPARKLE_NS}}}version") or "").strip(),
        "minimumSystemVersion": (item.findtext(f"{{{SPARKLE_NS}}}minimumSystemVersion") or "").strip(),
        "url": enclosure.attrib.get("url", "").strip(),
        "length": enclosure.attrib.get("length", "").strip(),
        "edSignature": enclosure.attrib.get(f"{{{SPARKLE_NS}}}edSignature", "").strip(),
    }


def check_appcast_item(
    item: dict[str, str],
    *,
    expect_version: str | None = None,
    expect_build: str | None = None,
    expect_url: str | None = None,
    expect_length: int | None = None,
    expect_signature: str | None = None,
    require_build_gt: int | None = None,
) -> list[str]:
    errors: list[str] = []
    if expect_version is not None and item["shortVersionString"] != expect_version:
        errors.append(f"appcast 的 shortVersionString 是 {item['shortVersionString']!r}，应为 {expect_version!r}")
    if expect_build is not None and item["version"] != expect_build:
        errors.append(f"appcast 的 sparkle:version 是 {item['version']!r}，应为 {expect_build!r}")
    if expect_url is not None and item["url"] != expect_url:
        errors.append(f"appcast 的 enclosure url 是 {item['url']!r}，应为 {expect_url!r}")
    if expect_length is not None and item["length"] != str(expect_length):
        errors.append(f"appcast 的 enclosure length 是 {item['length']!r}，应为 {str(expect_length)!r}")
    if expect_signature is not None and item["edSignature"] != expect_signature:
        errors.append("appcast 的 enclosure sparkle:edSignature 与预期不一致")
    if require_build_gt is not None:
        if not item["version"].isdigit():
            errors.append(f"线上 appcast 的 sparkle:version 不是整数：{item['version']!r}")
        elif require_build_gt <= int(item["version"]):
            errors.append(
                f"要发布的 build 号 {require_build_gt} 必须严格大于线上 appcast 的 {item['version']}"
            )
    return errors


def check_build_source(
    release_dir: str,
    *,
    expect_commit: str,
    version: str,
    build: str,
    zip_path: str,
) -> list[str]:
    """核对 make-release.sh 留下的 BUILD-SOURCE.json：zip 必须由 expect_commit 构建，且内容没被换过。"""
    path = os.path.join(release_dir, "BUILD-SOURCE.json")
    if not os.path.isfile(path):
        return [
            f"缺少 {path}：无法确认 {os.path.basename(zip_path)} 是由当前 HEAD 构建的，"
            "请重新运行 scripts/make-release.sh"
        ]
    try:
        with open(path, encoding="utf-8") as f:
            source = json.load(f)
    except (OSError, json.JSONDecodeError) as exc:
        return [f"{path} 读取失败：{exc}"]
    if not isinstance(source, dict):
        return [f"{path} 不是 JSON 对象"]
    errors: list[str] = []
    commit = str(source.get("commit", "")).strip()
    if not commit:
        errors.append(f"{path} 没有记录 commit")
    elif commit != expect_commit:
        errors.append(
            f"{path} 记录的构建提交是 {commit}，不是当前 HEAD {expect_commit}："
            "zip 来自别的提交，重新运行 scripts/make-release.sh"
        )
    for key, want in (("version", version), ("build", build)):
        got = str(source.get(key, "")).strip()
        if got != want:
            errors.append(f"{path} 记录的 {key} 是 {got!r}，应为 {want!r}")
    recorded_sha = str(source.get("zipSha256", "")).strip().lower()
    if not recorded_sha:
        errors.append(f"{path} 没有记录 zipSha256")
    else:
        actual_sha = sha256_file(zip_path)
        if actual_sha != recorded_sha:
            errors.append(
                f"{os.path.basename(zip_path)} 的 sha256（{actual_sha}）与 {path} 记录的（{recorded_sha}）不一致："
                "zip 在构建后被换过，重新运行 scripts/make-release.sh"
            )
    return errors


def check_build_tree(head_commit: str, status_porcelain: str, *, expect_commit: str) -> list[str]:
    """构建刚结束时核对源码树：HEAD 必须还是开始构建时的提交，工作区必须仍然干净。

    构建期间别的 session 在这个 checkout 里改了源码（哪怕之后又改回去），xcodebuild 就可能编进
    不属于 expect_commit 的代码；此时不能把 zip 记成这个提交。
    """
    errors: list[str] = []
    if head_commit.strip() != expect_commit:
        errors.append(
            f"构建结束时 HEAD 是 {head_commit.strip()}，不是开始构建时的 {expect_commit}："
            "构建期间切换了分支或提交，zip 与源码不一致，请重新运行 scripts/make-release.sh"
        )
    dirty = status_porcelain.strip()
    if dirty:
        errors.append(
            "构建结束时工作区有未提交的改动，zip 可能编进了不属于该提交的代码，"
            f"请重新运行 scripts/make-release.sh：\n{dirty}"
        )
    return errors


def check_published_release(release_json_text: str, required_assets: list[str]) -> list[str]:
    """核对 gh release view 的 JSON：release 已经发布（不是草稿）且带齐了资产。

    只有这种状态才允许「只重跑线上复核」：release 已经在线上，重跑不能再建 tag 或上传。
    """
    try:
        data = json.loads(release_json_text)
    except json.JSONDecodeError as exc:
        return [f"gh release view 的输出不是合法 JSON：{exc}"]
    if not isinstance(data, dict):
        return ["gh release view 的输出不是 JSON 对象"]
    if data.get("isDraft") is not False:
        return ["这个 release 还是草稿（isDraft 不是 false）：先 gh release edit 把它发布，或按上传中断处理"]
    names = set()
    assets = data.get("assets")
    if isinstance(assets, list):
        for asset in assets:
            if isinstance(asset, dict) and asset.get("name"):
                names.add(str(asset["name"]))
    missing = [name for name in required_assets if name not in names]
    if missing:
        return [f"这个 release 缺少资产 {missing}：上传不完整，按 gh release delete 后重跑处理"]
    return []


def check_release_dir(
    release_dir: str,
    version: str,
    build: str,
    repo_slug: str,
    public_key_b64: str,
    expect_commit: str | None = None,
) -> list[str]:
    errors: list[str] = []
    if not os.path.isdir(release_dir):
        return [f"发布目录不存在：{release_dir}"]
    if os.path.exists(os.path.join(release_dir, "UNPUBLISHABLE")):
        errors.append(f"{release_dir}/UNPUBLISHABLE 存在：这是试验产物，拒绝发布")

    expected_zip_name = f"TidyMac-{version}-macos.zip"
    zip_path = os.path.join(release_dir, expected_zip_name)
    appcast_path = os.path.join(release_dir, "appcast.xml")

    zips = sorted(
        name for name in os.listdir(release_dir)
        if name.startswith("TidyMac-") and name.endswith("-macos.zip")
    )
    if zips != [expected_zip_name]:
        errors.append(
            f"{release_dir} 里的发布 zip 必须是且仅是 [{expected_zip_name}]，实际是 {zips}"
        )
    if not os.path.isfile(zip_path):
        errors.append(f"缺少发布包：{zip_path}")
    if not os.path.isfile(appcast_path):
        errors.append(f"缺少 appcast：{appcast_path}")
    if errors:
        return errors

    with open(appcast_path, encoding="utf-8") as f:
        try:
            item = parse_appcast_latest(f.read())
        except (ET.ParseError, ValueError) as exc:
            return [f"appcast.xml 解析失败：{exc}"]

    expected_url = f"https://github.com/{repo_slug}/releases/download/v{version}/{expected_zip_name}"
    zip_len = os.path.getsize(zip_path)
    errors.extend(
        check_appcast_item(
            item,
            expect_version=version,
            expect_build=build,
            expect_url=expected_url,
            expect_length=zip_len,
        )
    )
    if not item["edSignature"]:
        errors.append("appcast.xml 缺少 sparkle:edSignature")
    else:
        try:
            if not ed25519_verify.verify_file(public_key_b64, item["edSignature"], zip_path):
                errors.append("本地 zip 未通过 appcast 里的 EdDSA 签名校验")
        except (OSError, ValueError) as exc:
            errors.append(f"EdDSA 签名校验出错：{exc}")
    if expect_commit:
        errors.extend(
            check_build_source(
                release_dir,
                expect_commit=expect_commit,
                version=version,
                build=build,
                zip_path=zip_path,
            )
        )
    return errors


def check_ci_runs(runs_json_text: str, workflow_hint: str = "verify.yml") -> list[str]:
    try:
        runs = json.loads(runs_json_text)
    except json.JSONDecodeError as exc:
        return [f"CI 运行记录 JSON 解析失败：{exc}"]
    if not isinstance(runs, list) or not runs:
        return [f"没有找到 HEAD 对应的 {workflow_hint} CI 运行记录"]
    for run in runs:
        if run.get("status") == "completed" and run.get("conclusion") == "success":
            return []
    summary = [f"{r.get('status')}/{r.get('conclusion')}" for r in runs]
    return [f"HEAD 的 {workflow_hint} CI 尚未全部通过：{summary}"]


def sha256_file(path: str) -> str:
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1024 * 1024), b""):
            h.update(chunk)
    return h.hexdigest()


def check_zip_match(local_path: str, remote_path: str, expect_length: int) -> list[str]:
    errors: list[str] = []
    local_len = os.path.getsize(local_path)
    remote_len = os.path.getsize(remote_path)
    if remote_len != expect_length:
        errors.append(f"下载的 zip 长度是 {remote_len}，与 appcast enclosure length {expect_length} 不一致")
    if remote_len != local_len:
        errors.append(f"下载的 zip 长度是 {remote_len}，与本地 zip 长度 {local_len} 不一致")
    local_sha = sha256_file(local_path)
    remote_sha = sha256_file(remote_path)
    if local_sha != remote_sha:
        errors.append(f"下载的 zip sha256（{remote_sha}）与本地 zip（{local_sha}）不一致")
    return errors


def read_framework_version(framework_path: str) -> str:
    candidates = [
        os.path.join(framework_path, "Versions", "Current", "Resources", "Info.plist"),
        os.path.join(framework_path, "Versions", "B", "Resources", "Info.plist"),
        os.path.join(framework_path, "Resources", "Info.plist"),
    ]
    for path in candidates:
        if os.path.isfile(path):
            with open(path, "rb") as f:
                info = plistlib.load(f)
            ver = info.get("CFBundleShortVersionString")
            if ver:
                return str(ver).strip()
    raise FileNotFoundError(f"找不到 Sparkle.framework 的 Info.plist：{framework_path}")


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

    d = sub.add_parser("dsym-match")
    d.add_argument("--dsym", required=True)
    d.add_argument("--binary", required=True)

    e = sub.add_parser("sparkle-pin")
    e.add_argument("--project-yml", default="project.yml")
    e.add_argument("--resolved", default=DEFAULT_RESOLVED)
    e.add_argument("--framework")

    f = sub.add_parser("sparkle-entitlements")
    f.add_argument("--name", required=True)
    f.add_argument("--xml-file", required=True)

    g = sub.add_parser("release-dir")
    g.add_argument("--dir", required=True)
    g.add_argument("--version", required=True)
    g.add_argument("--build", required=True)
    g.add_argument("--repo-slug", required=True)
    g.add_argument("--public-key", required=True)
    g.add_argument("--expect-commit", help="要求 BUILD-SOURCE.json 记录的构建提交等于该值（通常是 HEAD）")

    h = sub.add_parser("appcast-info")
    h.add_argument("--appcast", required=True)
    h.add_argument("--print-field", choices=["shortVersionString", "version", "minimumSystemVersion", "url", "length", "edSignature"])
    h.add_argument("--expect-version")
    h.add_argument("--expect-build")
    h.add_argument("--expect-url")
    h.add_argument("--expect-length", type=int)
    h.add_argument("--expect-signature")
    h.add_argument("--require-live-build-lt", type=int, help="要求 appcast 里的 sparkle:version 严格小于该整数")

    ci = sub.add_parser("ci-run")
    ci.add_argument("--json-file", required=True)
    ci.add_argument("--workflow", default="verify.yml")

    zm = sub.add_parser("zip-match")
    zm.add_argument("--local", required=True)
    zm.add_argument("--remote", required=True)
    zm.add_argument("--expect-length", required=True, type=int)

    bt = sub.add_parser("build-tree")
    bt.add_argument("--expect-commit", required=True)

    pr = sub.add_parser("published-release")
    pr.add_argument("--json-file", required=True)
    pr.add_argument("--require-asset", action="append", default=[])

    args = p.parse_args(argv)
    if args.cmd == "project":
        with open(args.file, encoding="utf-8") as fh:
            return report(check_project_yml(fh.read(), args.version, args.build))
    if args.cmd == "build-floor":
        tags = tag_builds_from_git() if args.tags_from_git else []
        items: list[tuple[str, str]] = []
        if args.appcast:
            try:
                with open(args.appcast, encoding="utf-8") as fh:
                    items = appcast_items(fh.read())
            except FileNotFoundError:
                pass
            except ET.ParseError as exc:
                return report([f"现有 appcast 不是合法 XML（{exc}），删掉后重试"])
        return report(check_build_floor(args.version, args.build, tags, items))
    if args.cmd == "plist":
        with open(args.plist, "rb") as fh:
            info = plistlib.load(fh)
        return report(check_plist(info, args.version, args.build, args.public_key, args.feed_url))
    if args.cmd == "dsym-match":
        dsym_out = subprocess.run(["dwarfdump", "--uuid", args.dsym], check=True, capture_output=True, text=True).stdout
        bin_out = subprocess.run(["dwarfdump", "--uuid", args.binary], check=True, capture_output=True, text=True).stdout
        return report(check_dsym_uuids(parse_dwarfdump_uuids(dsym_out), parse_dwarfdump_uuids(bin_out)))
    if args.cmd == "sparkle-pin":
        with open(args.project_yml, encoding="utf-8") as fh:
            yml_text = fh.read()
        with open(args.resolved, encoding="utf-8") as fh:
            res_text = fh.read()
        embedded = None
        if args.framework:
            try:
                embedded = read_framework_version(args.framework)
            except FileNotFoundError as exc:
                return report([str(exc)])
        return report(check_sparkle_pin(yml_text, res_text, embedded))
    if args.cmd == "sparkle-entitlements":
        with open(args.xml_file, "rb") as fh:
            return report(check_sparkle_component_entitlements(args.name, fh.read()))
    if args.cmd == "release-dir":
        return report(check_release_dir(
            args.dir, args.version, args.build, args.repo_slug, args.public_key, args.expect_commit
        ))
    if args.cmd == "appcast-info":
        try:
            with open(args.appcast, encoding="utf-8") as fh:
                item = parse_appcast_latest(fh.read())
        except (OSError, ET.ParseError, ValueError) as exc:
            return report([f"appcast 读取失败：{exc}"])
        errs = check_appcast_item(
            item,
            expect_version=args.expect_version,
            expect_build=args.expect_build,
            expect_url=args.expect_url,
            expect_length=args.expect_length,
            expect_signature=args.expect_signature,
            require_build_gt=args.require_live_build_lt,
        )
        if errs:
            return report(errs)
        if args.print_field:
            print(item[args.print_field])
        return 0
    if args.cmd == "ci-run":
        with open(args.json_file, encoding="utf-8") as fh:
            return report(check_ci_runs(fh.read(), args.workflow))
    if args.cmd == "zip-match":
        return report(check_zip_match(args.local, args.remote, args.expect_length))
    if args.cmd == "build-tree":
        head = git("rev-parse", "HEAD").strip()
        status = git("status", "--porcelain")
        return report(check_build_tree(head, status, expect_commit=args.expect_commit))
    if args.cmd == "published-release":
        with open(args.json_file, encoding="utf-8") as fh:
            return report(check_published_release(fh.read(), args.require_asset))
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
