#!/usr/bin/env python3
"""build-local.sh 的安全检查、更新公钥决策与原子替换逻辑（便于单元测试）。

子命令：
  decide-key --key-file PATH [--with-updates] [--dev] [--validation] [--preview]
      决定本次本地构建是否嵌入 Sparkle 公钥：默认不嵌入；--dev / --validation / --preview 永远不嵌入；
      显式传 --with-updates 且不是上述模式时，返回真实公钥。
  install --source APP --dest APP --manifest JSON [--expect-updates] [--expected-key KEY] [--force]
      校验新构建的签名、沙盒、网络权限和 SUPublicEDKey；检查目标路径是否正在运行、
      是否是 Developer ID 签名、或 build 号是否高于新构建；通过后原子替换并重写 manifest。
  preflight --dest APP --build N [--force]
      只做安装前的目标检查（正在运行 / 团队签名 / build 号更高），供 build-local.sh 在 xcodebuild 之前调用。
"""
from __future__ import annotations

import argparse
import datetime
import json
import os
from pathlib import Path
import plistlib
import re
import shutil
import subprocess
import sys
import tempfile
from typing import Callable

PLACEHOLDER_KEY = "REPLACE_WITH_TIDYMAC_SPARKLE_PUBLIC_KEY"


def decide_sparkle_key(
    *,
    with_updates: bool,
    dev: bool,
    validation: bool,
    preview: bool,
    key_file: str,
) -> str | None:
    """返回要传入 xcodebuild 的 TIDYMAC_SPARKLE_PUBLIC_KEY；不嵌入时返回 None。"""
    if with_updates and (dev or validation or preview):
        modes = [name for flag, name in ((dev, "--dev"), (validation, "--validation"), (preview, "--preview")) if flag]
        raise ValueError(f"--with-updates 不能与 {' / '.join(modes)} 同时使用（调试、验收和预览包绝不能嵌入正式更新公钥）")
    if not with_updates:
        return None
    if not os.path.isfile(key_file):
        raise ValueError(f"找不到公钥文件：{key_file}")
    key = Path(key_file).read_text(encoding="utf-8").strip()
    if not key or key == PLACEHOLDER_KEY:
        raise ValueError(f"{key_file} 里没有真实的 Sparkle 公钥")
    return key


def check_built_update_key(info: dict, *, expect_updates: bool, expected_key: str | None = None) -> list[str]:
    """构建后回读 Info.plist，确认 SUPublicEDKey 与所选模式严格一致。"""
    got = str(info.get("SUPublicEDKey", "")).strip()
    is_real = got not in ("", PLACEHOLDER_KEY) and "$(" not in got
    if expect_updates:
        if not is_real:
            return [f"选择了 --with-updates，但构建产物 Info.plist 的 SUPublicEDKey 无效：{got!r}"]
        if expected_key and got != expected_key:
            return [f"构建产物 Info.plist 的 SUPublicEDKey 与公钥文件不一致"]
    else:
        if is_real:
            return ["未选择 --with-updates，但构建产物 Info.plist 却嵌入了真实的 SUPublicEDKey（拒绝继续安装）"]
    return []


def parse_codesign_signature(stderr_text: str) -> dict[str, str | None]:
    """解析 `codesign -dv` 的 stderr，区分 team 签名（如 Developer ID）与 ad-hoc。"""
    team = None
    m_team = re.search(r"^TeamIdentifier=(.+)$", stderr_text, re.M)
    if m_team:
        val = m_team.group(1).strip()
        if val and val != "not set":
            team = val
    signature = None
    m_sig = re.search(r"^Signature=(.+)$", stderr_text, re.M)
    if m_sig:
        signature = m_sig.group(1).strip()
    if team:
        kind = f"team-signed (TeamIdentifier={team})"
    elif signature == "adhoc":
        kind = "ad-hoc"
    elif "code object is not signed" in stderr_text:
        kind = "unsigned"
    else:
        kind = signature or "unknown"
    return {"teamIdentifier": team, "signature": signature, "kind": kind}


def _parse_build_version(raw: str | None) -> tuple[int, ...] | None:
    if not raw:
        return None
    cleaned = str(raw).strip()
    if not cleaned:
        return None
    parts = cleaned.split(".")
    if all(p.isdigit() for p in parts):
        return tuple(int(p) for p in parts)
    return None


def find_running_pids(dest: Path, ps_output: str) -> list[int]:
    """从 `ps -axo pid=,comm=` 输出找出可执行文件位于 dest/Contents/MacOS/ 下的进程 PID。"""
    prefixes = {str(dest / "Contents/MacOS") + "/"}
    try:
        prefixes.add(str(dest.resolve() / "Contents/MacOS") + "/")
    except OSError:
        pass
    my_pid = os.getpid()
    hits: list[int] = []
    for line in ps_output.splitlines():
        line = line.strip()
        if not line:
            continue
        parts = line.split(None, 1)
        if len(parts) != 2 or not parts[0].isdigit():
            continue
        pid, comm = int(parts[0]), parts[1].strip()
        if pid == my_pid:
            continue
        if any(comm.startswith(prefix) for prefix in prefixes):
            hits.append(pid)
    return hits


def inspect_existing_destination(
    dest: Path,
    new_build_raw: str | None,
    *,
    force: bool,
    ps_runner: Callable[[], str] | None = None,
    codesign_runner: Callable[[Path], str] | None = None,
) -> tuple[list[str], dict[str, str | None]]:
    """检查目标路径是否可安全覆盖，返回 (错误列表, 被替换应用的签名/版本信息)。"""
    replaced: dict[str, str | None] = {
        "signature": None,
        "version": None,
        "build": None,
    }
    if not dest.exists():
        return [], replaced

    errors: list[str] = []
    # 1) 检查是否有进程正在从目标包内运行
    if ps_runner is None:
        ps_out = subprocess.run(["ps", "-axo", "pid=,comm="], capture_output=True, text=True, check=False).stdout
    else:
        ps_out = ps_runner()
    pids = find_running_pids(dest, ps_out)
    if pids and not force:
        errors.append(
            f"{dest} 正在运行（PID {pids}）；先按 ⌘Q 或在菜单栏退出再覆盖（确需覆盖可加 --force）"
        )

    # 2) 检查已有应用的签名身份（避免把 Developer ID 公证版覆盖成 ad-hoc）
    if codesign_runner is None:
        cs = subprocess.run(["codesign", "-dv", str(dest)], capture_output=True, text=True, check=False)
        cs_err = (cs.stderr or "") + (cs.stdout or "")
    else:
        cs_err = codesign_runner(dest)
    sig_info = parse_codesign_signature(cs_err)
    replaced["signature"] = sig_info["kind"]
    if sig_info["teamIdentifier"] and not force:
        errors.append(
            f"{dest} 当前是团队签名/正式发布包（{sig_info['kind']}），拒绝用本地试用构建覆盖；确需覆盖可加 --force"
        )

    # 3) 检查 CFBundleVersion，拒绝降级（除非 --force）。
    #    相等不算降级：project.yml 的 build 号在发布前不变，本机重复构建同一个版本号是常态；
    #    目标若是正式发布包，上面的团队签名检查已经拦住了。
    plist_path = dest / "Contents/Info.plist"
    if plist_path.is_file():
        try:
            old_info = plistlib.loads(plist_path.read_bytes())
        except Exception:
            old_info = {}
        old_ver = old_info.get("CFBundleShortVersionString")
        old_build = old_info.get("CFBundleVersion")
        replaced["version"] = str(old_ver) if old_ver is not None else None
        replaced["build"] = str(old_build) if old_build is not None else None
        old_parsed = _parse_build_version(old_build)
        new_parsed = _parse_build_version(new_build_raw)
        if old_parsed is not None and new_parsed is not None and old_parsed > new_parsed and not force:
            errors.append(
                f"{dest} 当前 build 号 {old_build}（版本 {old_ver or '未知'}）高于新构建的 {new_build_raw}，"
                "拒绝降级；确需覆盖可加 --force"
            )

    return errors, replaced


def project_build_number(project_yml_text: str) -> str | None:
    """从 project.yml 读取 CURRENT_PROJECT_VERSION（build-local.sh 不覆盖它，构建出来的就是这个值）。"""
    m = re.search(r'^\s*CURRENT_PROJECT_VERSION\s*:\s*"?([^"\s#]+)"?\s*(?:#.*)?$', project_yml_text, re.M)
    return m.group(1).strip() if m else None


def preflight_destination(
    dest: Path,
    new_build_raw: str | None,
    *,
    force: bool,
    ps_runner: Callable[[], str] | None = None,
    codesign_runner: Callable[[Path], str] | None = None,
) -> list[str]:
    """构建之前先做一遍目标检查，免得等 xcodebuild 跑完才拒绝。"""
    errors, _ = inspect_existing_destination(
        dest,
        new_build_raw,
        force=force,
        ps_runner=ps_runner,
        codesign_runner=codesign_runner,
    )
    return errors


def verify_source_bundle(source: Path, *, expect_updates: bool, expected_key: str | None) -> dict:
    subprocess.run(["codesign", "--verify", "--deep", "--strict", str(source)], check=True)
    entitlements = subprocess.run(
        ["codesign", "-d", "--entitlements", "-", "--xml", str(source)],
        capture_output=True,
        check=True,
    )
    permissions = plistlib.loads(entitlements.stdout)
    for key in [
        "com.apple.security.app-sandbox",
        "com.apple.security.files.user-selected.read-write",
        "com.apple.security.files.bookmarks.app-scope",
    ]:
        if permissions.get(key) is not True:
            raise SystemExit("Missing required entitlement: " + key)
    for key in ["com.apple.security.network.client", "com.apple.security.network.server"]:
        if permissions.get(key):
            raise SystemExit("Unexpected network entitlement: " + key)

    info = plistlib.loads((source / "Contents/Info.plist").read_bytes())
    key_errors = check_built_update_key(info, expect_updates=expect_updates, expected_key=expected_key)
    if key_errors:
        raise SystemExit("\n".join(key_errors))
    return info


def install_bundle_safely(
    source: Path,
    destination: Path,
    manifest: Path,
    *,
    expect_updates: bool,
    expected_key: str | None,
    force: bool,
    skip_codesign_verify: bool = False,
    ps_runner: Callable[[], str] | None = None,
    codesign_runner: Callable[[Path], str] | None = None,
) -> dict:
    if skip_codesign_verify:
        info = plistlib.loads((source / "Contents/Info.plist").read_bytes())
        key_errors = check_built_update_key(info, expect_updates=expect_updates, expected_key=expected_key)
        if key_errors:
            raise SystemExit("\n".join(key_errors))
    else:
        info = verify_source_bundle(source, expect_updates=expect_updates, expected_key=expected_key)

    errors, replaced = inspect_existing_destination(
        destination,
        str(info.get("CFBundleVersion", "")),
        force=force,
        ps_runner=ps_runner,
        codesign_runner=codesign_runner,
    )
    if errors:
        raise SystemExit("\n".join(errors))

    destination.parent.mkdir(parents=True, exist_ok=True)
    stage = Path(tempfile.mkdtemp(prefix=".tidymac-local-", dir=destination.parent))
    backup = stage / "Previous.app"
    try:
        candidate = stage / destination.name
        shutil.copytree(source, candidate, symlinks=True)
        if not skip_codesign_verify:
            subprocess.run(["codesign", "--verify", "--deep", "--strict", str(candidate)], check=True)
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

    installed_info = plistlib.loads((destination / "Contents/Info.plist").read_bytes())
    revision = subprocess.check_output(["git", "rev-parse", "--short", "HEAD"], text=True).strip()
    dirty = bool(subprocess.check_output(["git", "status", "--porcelain"], text=True).strip())
    in_app_updates = installed_info.get("SUPublicEDKey", "") not in ("", PLACEHOLDER_KEY)
    metadata = {
        "builtAtUTC": datetime.datetime.now(datetime.timezone.utc).isoformat(),
        "appPath": str(destination),
        "bundleIdentifier": installed_info["CFBundleIdentifier"],
        "version": installed_info["CFBundleShortVersionString"],
        "build": str(installed_info.get("CFBundleVersion", "")),
        "minimumOS": installed_info["LSMinimumSystemVersion"],
        "sourceRevision": revision,
        "workingTreeDirty": dirty,
        "signature": "ad-hoc; local trial only; not notarized",
        "sandboxVerified": not skip_codesign_verify,
        "networkEntitlements": False,
        "inAppUpdates": in_app_updates,
        "replacedSignature": replaced["signature"],
        "replacedVersion": replaced["version"],
        "replacedBuild": replaced["build"],
        "forced": force,
    }
    manifest.write_text(json.dumps(metadata, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
    return metadata


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = parser.add_subparsers(dest="cmd", required=True)

    d = sub.add_parser("decide-key")
    d.add_argument("--key-file", default="config/sparkle-public-ed-key.txt")
    d.add_argument("--with-updates", action="store_true")
    d.add_argument("--dev", action="store_true")
    d.add_argument("--validation", action="store_true")
    d.add_argument("--preview", action="store_true")

    ins = sub.add_parser("install")
    ins.add_argument("--source", required=True)
    ins.add_argument("--dest", required=True)
    ins.add_argument("--manifest", required=True)
    ins.add_argument("--expect-updates", action="store_true")
    ins.add_argument("--expected-key")
    ins.add_argument("--force", action="store_true")

    pre = sub.add_parser("preflight")
    pre.add_argument("--dest", required=True)
    pre.add_argument("--build", help="新构建的 build 号；省略时读 project.yml 的 CURRENT_PROJECT_VERSION")
    pre.add_argument("--project-yml", default="project.yml")
    pre.add_argument("--force", action="store_true")

    args = parser.parse_args(argv)
    if args.cmd == "preflight":
        new_build = args.build
        if new_build is None:
            try:
                with open(args.project_yml, encoding="utf-8") as fh:
                    new_build = project_build_number(fh.read())
            except FileNotFoundError:
                print(f"找不到 {args.project_yml}，请用 --build 指定 build 号", file=sys.stderr)
                return 2
        errors = preflight_destination(Path(args.dest).resolve(), new_build, force=args.force)
        if errors:
            print("\n".join(errors), file=sys.stderr)
            return 1
        return 0
    if args.cmd == "decide-key":
        try:
            key = decide_sparkle_key(
                with_updates=args.with_updates,
                dev=args.dev,
                validation=args.validation,
                preview=args.preview,
                key_file=args.key_file,
            )
        except ValueError as exc:
            print(str(exc), file=sys.stderr)
            return 2
        if key:
            print(key)
        return 0

    install_bundle_safely(
        Path(args.source).resolve(),
        Path(args.dest).resolve(),
        Path(args.manifest).resolve(),
        expect_updates=args.expect_updates,
        expected_key=args.expected_key,
        force=args.force,
    )
    print("已生成：" + str(Path(args.dest).resolve()))
    print("构建记录：" + str(Path(args.manifest).resolve()))
    print("沙盒与签名检查通过；未注册登录项、未请求通知、未启动应用。")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
