#!/usr/bin/env python3
"""scripts/publish-release.sh 的隔离端到端测试（使用本地裸仓库 + PATH stub，绝不碰真实网络或钥匙串）。"""
import base64
import hashlib
import io
import json
import os
from pathlib import Path
import shutil
import stat
import subprocess
import sys
import tempfile
import unittest
import zipfile

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import ed25519_verify as ed  # noqa: E402
import release_appcast as ra  # noqa: E402

REPO_ROOT = Path(__file__).resolve().parent.parent
SCRIPTS_DIR = REPO_ROOT / "scripts"

# 用 RFC 8032 测试向量 #3：把一个固定字节串当作"zip 内容"，测试无需私钥即可完成真实 Ed25519 验签！
PUB_HEX = "fc51cd8e6218a1a38da47ed00230f0580816ed13ba3303ac5deb911548908025"
MSG_BYTES = bytes.fromhex("af82")
SIG_HEX = (
    "6291d657deec24024827e69c3abe01a30ce548a284743a445e3680d7db5ac3ac"
    "18ff9b538d16f290ae67f760984dc6594a7c15e9716ed28dc027beceea1ec40a"
)
PUB_B64 = base64.b64encode(bytes.fromhex(PUB_HEX)).decode("ascii")
SIG_B64 = base64.b64encode(bytes.fromhex(SIG_HEX)).decode("ascii")

OLD_APPCAST = """<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle"><channel>
<item>
  <sparkle:version>7</sparkle:version>
  <sparkle:shortVersionString>0.3.2</sparkle:shortVersionString>
  <sparkle:minimumSystemVersion>26.0</sparkle:minimumSystemVersion>
  <enclosure url="https://github.com/mammut001/tidy-mac/releases/download/v0.3.2/TidyMac-0.3.2-macos.zip" length="10" sparkle:edSignature="OLD" type="application/octet-stream" />
</item>
</channel></rss>"""


def _write_exec(path: Path, body: str) -> None:
    path.write_text(body, encoding="utf-8")
    path.chmod(path.stat().st_mode | stat.S_IXUSR)


class PublishReleaseScriptTests(unittest.TestCase):
    def _setup_sandbox(self, tmp: Path):
        bare = tmp / "origin.git"
        work = tmp / "repo"
        stubs = tmp / "bin"
        log_file = tmp / "calls.log"
        live_appcast = tmp / "live-appcast.xml"
        live_zip = tmp / "live.zip"
        stubs.mkdir()
        live_appcast.write_text(OLD_APPCAST, encoding="utf-8")
        live_zip.write_bytes(MSG_BYTES)

        # 复制脚本到临时仓库
        (work / "scripts").mkdir(parents=True)
        for name in (
            "publish-release.sh",
            "release_checks.py",
            "ed25519_verify.py",
            "release_appcast.py",
        ):
            dst = work / "scripts" / name
            shutil.copy2(SCRIPTS_DIR / name, dst)
            if name.endswith(".sh"):
                dst.chmod(dst.stat().st_mode | stat.S_IXUSR)

        (work / "config").mkdir()
        (work / "config" / "sparkle-public-ed-key.txt").write_text(PUB_B64 + "\n", encoding="utf-8")
        (work / "project.yml").write_text(
            '        MARKETING_VERSION: "0.3.3"\n        CURRENT_PROJECT_VERSION: "8"\n',
            encoding="utf-8",
        )
        (work / "docs" / "release-notes").mkdir(parents=True)
        (work / "docs" / "release-notes" / "0.3.3.md").write_text("- 新版本测试说明\n", encoding="utf-8")
        (work / ".gitignore").write_text("build/\n", encoding="utf-8")

        subprocess.run(["git", "init", "--bare", "-b", "main", str(bare)], check=True, capture_output=True)
        subprocess.run(["git", "init", "-b", "main", str(work)], check=True, capture_output=True)
        subprocess.run(["git", "-C", str(work), "config", "user.name", "Test"], check=True)
        subprocess.run(["git", "-C", str(work), "config", "user.email", "test@example.com"], check=True)
        subprocess.run(["git", "-C", str(work), "add", "."], check=True)
        subprocess.run(["git", "-C", str(work), "commit", "-m", "init"], check=True, capture_output=True)
        subprocess.run(["git", "-C", str(work), "remote", "add", "origin", str(bare)], check=True)
        subprocess.run(["git", "-C", str(work), "push", "-u", "origin", "main"], check=True, capture_output=True)
        head_sha = subprocess.check_output(["git", "-C", str(work), "rev-parse", "HEAD"], text=True).strip()

        # 生成 build/release 产物（用 MSG_BYTES 以匹配 RFC 8032 测试签名）
        rel = work / "build" / "release"
        rel.mkdir(parents=True)
        (rel / "TidyMac-0.3.3-macos.zip").write_bytes(MSG_BYTES)
        appcast_xml = ra.generate_appcast_xml(
            version="0.3.3",
            build="8",
            minimum_system_version="26.0",
            feed_url="https://github.com/mammut001/tidy-mac/releases/latest/download/appcast.xml",
            download_url="https://github.com/mammut001/tidy-mac/releases/download/v0.3.3/TidyMac-0.3.3-macos.zip",
            full_notes_url="https://github.com/mammut001/tidy-mac/releases/tag/v0.3.3",
            length=len(MSG_BYTES),
            signature=SIG_B64,
            notes_markdown="- 新版本测试说明\n",
            pub_date="Tue, 22 Dec 2026 12:00:00 +0000",
        )
        (rel / "appcast.xml").write_text(appcast_xml, encoding="utf-8")
        # make-release.sh 会写下构建来源；publish-release.sh 要求它记录的就是 HEAD。
        (rel / "BUILD-SOURCE.json").write_text(
            json.dumps({
                "commit": head_sha,
                "version": "0.3.3",
                "build": "8",
                "zipSha256": hashlib.sha256(MSG_BYTES).hexdigest(),
            }, ensure_ascii=False, indent=2, sort_keys=True) + "\n",
            encoding="utf-8",
        )

        # 构造 PATH stub：gh、curl、codesign、xcrun、ditto
        _write_exec(
            stubs / "curl",
            f"""#!/usr/bin/env python3
import shutil, sys
args = sys.argv[1:]
url = [a for a in args if a.startswith("http")][0]
out = args[args.index("-o") + 1]
with open({str(log_file)!r}, "a", encoding="utf-8") as log:
    log.write(f"curl {{url}}\\n")
if url.endswith("appcast.xml"):
    shutil.copy2({str(live_appcast)!r}, out)
else:
    shutil.copy2({str(live_zip)!r}, out)
""",
        )
        _write_exec(
            stubs / "gh",
            f"""#!/usr/bin/env python3
import json, os, shutil, sys
args = sys.argv[1:]
with open({str(log_file)!r}, "a", encoding="utf-8") as log:
    log.write("gh " + " ".join(args) + "\\n")
if args[:2] == ["run", "list"]:
    print(json.dumps([{{"status": "completed", "conclusion": "success", "workflowName": "验证"}}]))
elif args[:2] == ["release", "view"]:
    # 只有测试显式建了这个标记文件，才认为线上已经有 release
    if not os.path.exists({str(tmp / "release-exists")!r}):
        sys.exit(1)
    # 默认是完整发布的 release；测试可用标记文件模拟草稿或缺资产
    assets = [{{"name": "TidyMac-0.3.3-macos.zip"}}, {{"name": "appcast.xml"}}]
    if os.path.exists({str(tmp / "release-draft")!r}):
        assets = []
    if os.path.exists({str(tmp / "release-missing-asset")!r}):
        assets = assets[:1]
    print(json.dumps({{
        "isDraft": os.path.exists({str(tmp / "release-draft")!r}),
        "assets": assets,
    }}))
elif args[:2] == ["release", "create"]:
    # 模拟 release 上传完成，更新线上 appcast
    if os.path.exists({str(tmp / "gh-create-fails")!r}):
        sys.exit(1)
    open({str(tmp / "release-exists")!r}, "w", encoding="utf-8").close()
    # 模拟 CDN 还没跟上：release 建好了，但 releases/latest 上的 appcast 仍是旧版本
    if not os.path.exists({str(tmp / "stale-live-appcast")!r}):
        shutil.copy2({str(rel / "appcast.xml")!r}, {str(live_appcast)!r})
else:
    sys.exit(1)
""",
        )
        _write_exec(
            stubs / "codesign",
            f"""#!/usr/bin/env python3
import sys
with open({str(log_file)!r}, "a", encoding="utf-8") as log:
    log.write("codesign " + " ".join(sys.argv[1:]) + "\\n")
""",
        )
        _write_exec(
            stubs / "xcrun",
            f"""#!/usr/bin/env python3
import sys
with open({str(log_file)!r}, "a", encoding="utf-8") as log:
    log.write("xcrun " + " ".join(sys.argv[1:]) + "\\n")
""",
        )
        _write_exec(
            stubs / "ditto",
            f"""#!/usr/bin/env python3
import os, sys
# 仅模拟解压出 "Tidy Mac.app" 目录
if "-x" in sys.argv:
    os.makedirs(os.path.join(sys.argv[-1], "Tidy Mac.app"), exist_ok=True)
""",
        )
        env = dict(os.environ)
        env["PATH"] = f"{stubs}:{env['PATH']}"
        env["TIDYMAC_PUBLISH_POLL_ATTEMPTS"] = "3"
        env["TIDYMAC_PUBLISH_POLL_INTERVAL"] = "0"
        return work, bare, log_file, env

    def test_dry_run_makes_no_writes_and_no_tag(self):
        with tempfile.TemporaryDirectory() as td:
            work, bare, log_file, env = self._setup_sandbox(Path(td))
            res = subprocess.run(
                ["bash", "scripts/publish-release.sh", "0.3.3", "8"],
                cwd=work, env=env, capture_output=True, text=True,
            )
            self.assertEqual(res.returncode, 0, res.stderr + res.stdout)
            self.assertIn("[DRY-RUN]", res.stdout)
            logs = log_file.read_text(encoding="utf-8")
            self.assertNotIn("gh release create", logs)
            # 确认本地与远端均未创建 tag
            local_tags = subprocess.check_output(["git", "-C", str(work), "tag", "--list"], text=True).strip()
            remote_tags = subprocess.check_output(["git", "-C", str(bare), "tag", "--list"], text=True).strip()
            self.assertEqual(local_tags, "")
            self.assertEqual(remote_tags, "")

    def test_publish_creates_annotated_tag_uploads_explicit_files_and_verifies(self):
        with tempfile.TemporaryDirectory() as td:
            work, bare, log_file, env = self._setup_sandbox(Path(td))
            res = subprocess.run(
                ["bash", "scripts/publish-release.sh", "0.3.3", "8", "--publish"],
                cwd=work, env=env, capture_output=True, text=True,
            )
            self.assertEqual(res.returncode, 0, res.stderr + res.stdout)
            self.assertIn("发布与线上复核全部通过", res.stdout)

            # 确认是 annotated tag 且已推到远端
            tag_type = subprocess.check_output(
                ["git", "-C", str(bare), "cat-file", "-t", "v0.3.3"], text=True
            ).strip()
            self.assertEqual(tag_type, "tag")

            logs = log_file.read_text(encoding="utf-8").splitlines()
            create_lines = [l for l in logs if l.startswith("gh release create")]
            self.assertEqual(len(create_lines), 1)
            self.assertIn("--verify-tag", create_lines[0])
            self.assertNotIn("--target", create_lines[0])
            self.assertIn("build/release/TidyMac-0.3.3-macos.zip", create_lines[0])
            self.assertIn("build/release/appcast.xml", create_lines[0])

            # 确保资产 URL 只在 release create 之后被请求，且只下载一次
            create_idx = logs.index(create_lines[0])
            zip_downloads = [i for i, l in enumerate(logs) if l.endswith("TidyMac-0.3.3-macos.zip") and l.startswith("curl ")]
            self.assertEqual(len(zip_downloads), 1)
            self.assertGreater(zip_downloads[0], create_idx)
            self.assertTrue(any(l.startswith("codesign --verify --deep --strict") for l in logs))
            self.assertTrue(any(l.startswith("xcrun stapler validate") for l in logs))

    def test_preflight_blocks_dirty_tree_and_stale_zip(self):
        with tempfile.TemporaryDirectory() as td:
            work, _, log_file, env = self._setup_sandbox(Path(td))
            (work / "dirty.txt").write_text("oops\n", encoding="utf-8")
            res = subprocess.run(
                ["bash", "scripts/publish-release.sh", "0.3.3", "8"],
                cwd=work, env=env, capture_output=True, text=True,
            )
            self.assertNotEqual(res.returncode, 0)
            self.assertIn("未提交", res.stderr)
            (work / "dirty.txt").unlink()

            (work / "build" / "release" / "TidyMac-0.3.2-macos.zip").write_bytes(b"stale")
            res2 = subprocess.run(
                ["bash", "scripts/publish-release.sh", "0.3.3", "8"],
                cwd=work, env=env, capture_output=True, text=True,
            )
            self.assertNotEqual(res2.returncode, 0)
            self.assertIn("必须是且仅是", res2.stderr)
            self.assertNotIn("gh release create", log_file.read_text(encoding="utf-8"))

    def test_preflight_blocks_local_tag_pointing_elsewhere(self):
        with tempfile.TemporaryDirectory() as td:
            work, _, _, env = self._setup_sandbox(Path(td))
            # tag 指向一个不是 HEAD 的提交（例如上一版代码）：不能当成续跑
            subprocess.run(["git", "-C", str(work), "tag", "-a", "v0.3.3", "-m", "x", "HEAD"], check=True)
            subprocess.run(
                ["git", "-C", str(work), "commit", "--allow-empty", "-m", "fix B"],
                check=True, capture_output=True,
            )
            subprocess.run(["git", "-C", str(work), "push", "origin", "main"], check=True, capture_output=True)
            res = subprocess.run(
                ["bash", "scripts/publish-release.sh", "0.3.3", "8"],
                cwd=work, env=env, capture_output=True, text=True,
            )
            self.assertNotEqual(res.returncode, 0)
            self.assertIn("已存在 tag v0.3.3", res.stderr)

    def test_preflight_blocks_published_tag(self):
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            work, _, _, env = self._setup_sandbox(tmp)
            subprocess.run(["git", "-C", str(work), "tag", "-a", "v0.3.3", "-m", "x", "HEAD"], check=True)
            # 线上已经有这个 release，但还是草稿：不能当成「只重跑复核」
            (tmp / "release-exists").write_text("", encoding="utf-8")
            (tmp / "release-draft").write_text("", encoding="utf-8")
            res = subprocess.run(
                ["bash", "scripts/publish-release.sh", "0.3.3", "8"],
                cwd=work, env=env, capture_output=True, text=True,
            )
            self.assertNotEqual(res.returncode, 0)
            self.assertIn("已经存在", res.stderr)

    def test_preflight_blocks_release_with_missing_assets(self):
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            work, _, _, env = self._setup_sandbox(tmp)
            subprocess.run(["git", "-C", str(work), "tag", "-a", "v0.3.3", "-m", "x", "HEAD"], check=True)
            # 上传只做了一半：release 建好了，但 appcast.xml 还没传上去
            (tmp / "release-exists").write_text("", encoding="utf-8")
            (tmp / "release-missing-asset").write_text("", encoding="utf-8")
            res = subprocess.run(
                ["bash", "scripts/publish-release.sh", "0.3.3", "8"],
                cwd=work, env=env, capture_output=True, text=True,
            )
            self.assertNotEqual(res.returncode, 0)
            self.assertIn("已经存在", res.stderr)
            self.assertIn("gh release delete", res.stderr)

    def test_published_release_rerun_only_verifies(self):
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            work, bare, log_file, env = self._setup_sandbox(tmp)
            # 第一次正常发布：release 已经完整地在线上了
            res = subprocess.run(
                ["bash", "scripts/publish-release.sh", "0.3.3", "8", "--publish"],
                cwd=work, env=env, capture_output=True, text=True,
            )
            self.assertEqual(res.returncode, 0, res.stderr + res.stdout)

            # 重跑同一条命令：只复核，不再建 tag、不再上传
            log_file.write_text("", encoding="utf-8")
            res2 = subprocess.run(
                ["bash", "scripts/publish-release.sh", "0.3.3", "8", "--publish"],
                cwd=work, env=env, capture_output=True, text=True,
            )
            self.assertEqual(res2.returncode, 0, res2.stderr + res2.stdout)
            self.assertIn("只重跑线上复核", res2.stdout)
            self.assertIn("发布与线上复核全部通过", res2.stdout)
            logs = log_file.read_text(encoding="utf-8").splitlines()
            self.assertEqual([l for l in logs if l.startswith("gh release create")], [])
            self.assertEqual(
                subprocess.check_output(["git", "-C", str(work), "tag", "--list"], text=True).strip(), "v0.3.3"
            )
            self.assertEqual(
                subprocess.check_output(["git", "-C", str(bare), "tag", "--list"], text=True).strip(), "v0.3.3"
            )

    def test_dry_run_of_published_release_plans_verify_only(self):
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            work, _, log_file, env = self._setup_sandbox(tmp)
            subprocess.run(["git", "-C", str(work), "tag", "-a", "v0.3.3", "-m", "x", "HEAD"], check=True)
            (tmp / "release-exists").write_text("", encoding="utf-8")
            res = subprocess.run(
                ["bash", "scripts/publish-release.sh", "0.3.3", "8"],
                cwd=work, env=env, capture_output=True, text=True,
            )
            self.assertEqual(res.returncode, 0, res.stderr + res.stdout)
            self.assertIn("[DRY-RUN]", res.stdout)
            self.assertIn("只重跑线上复核", res.stdout)
            self.assertNotIn("gh release create", log_file.read_text(encoding="utf-8"))

    def test_poll_timeout_says_release_is_public_and_rerun_recovers(self):
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            work, bare, log_file, env = self._setup_sandbox(tmp)
            # CDN 还没跟上：release 建好了，releases/latest 上的 appcast 还是旧的
            (tmp / "stale-live-appcast").write_text("", encoding="utf-8")
            res = subprocess.run(
                ["bash", "scripts/publish-release.sh", "0.3.3", "8", "--publish"],
                cwd=work, env=env, capture_output=True, text=True,
            )
            self.assertNotEqual(res.returncode, 0)
            self.assertIn("轮询", res.stderr)
            # 失败时必须说清楚：这个版本已经公开，以及怎么重试 / 怎么撤回
            self.assertIn("已经公开", res.stderr)
            self.assertIn("--draft", res.stderr)
            self.assertIn("gh release edit v0.3.3 --repo mammut001/tidy-mac --draft", res.stderr)

            # CDN 追上之后重跑同一条命令：不再打 tag、不再上传，只复核
            (tmp / "stale-live-appcast").unlink()
            shutil.copy2(work / "build" / "release" / "appcast.xml", tmp / "live-appcast.xml")
            log_file.write_text("", encoding="utf-8")
            res2 = subprocess.run(
                ["bash", "scripts/publish-release.sh", "0.3.3", "8", "--publish"],
                cwd=work, env=env, capture_output=True, text=True,
            )
            self.assertEqual(res2.returncode, 0, res2.stderr + res2.stdout)
            self.assertIn("只重跑线上复核", res2.stdout)
            self.assertIn("发布与线上复核全部通过", res2.stdout)
            logs = log_file.read_text(encoding="utf-8").splitlines()
            self.assertEqual([l for l in logs if l.startswith("gh release create")], [])
            # 线上 zip 仍然只下载一次
            self.assertEqual(
                len([l for l in logs if l.startswith("curl ") and l.endswith("TidyMac-0.3.3-macos.zip")]), 1
            )
            remote_commit = subprocess.check_output(
                ["git", "-C", str(bare), "rev-parse", "refs/tags/v0.3.3^{commit}"], text=True
            ).strip()
            head_sha = subprocess.check_output(["git", "-C", str(work), "rev-parse", "HEAD"], text=True).strip()
            self.assertEqual(remote_commit, head_sha)

    def test_preflight_blocks_zip_from_another_commit(self):
        with tempfile.TemporaryDirectory() as td:
            work, _, log_file, env = self._setup_sandbox(Path(td))
            # 模拟「make-release.sh 在提交 A 上跑过，之后 fix B 合进来」：BUILD-SOURCE.json 记录的是别的提交
            source_path = work / "build" / "release" / "BUILD-SOURCE.json"
            source = json.loads(source_path.read_text(encoding="utf-8"))
            source["commit"] = "0" * 40
            source_path.write_text(json.dumps(source), encoding="utf-8")
            res = subprocess.run(
                ["bash", "scripts/publish-release.sh", "0.3.3", "8"],
                cwd=work, env=env, capture_output=True, text=True,
            )
            self.assertNotEqual(res.returncode, 0)
            self.assertIn("BUILD-SOURCE.json", res.stderr)
            self.assertIn("不是当前 HEAD", res.stderr)
            self.assertNotIn("gh release create", log_file.read_text(encoding="utf-8"))

    def test_preflight_blocks_missing_build_source(self):
        with tempfile.TemporaryDirectory() as td:
            work, _, _, env = self._setup_sandbox(Path(td))
            (work / "build" / "release" / "BUILD-SOURCE.json").unlink()
            res = subprocess.run(
                ["bash", "scripts/publish-release.sh", "0.3.3", "8"],
                cwd=work, env=env, capture_output=True, text=True,
            )
            self.assertNotEqual(res.returncode, 0)
            self.assertIn("BUILD-SOURCE.json", res.stderr)
            self.assertIn("make-release.sh", res.stderr)

    def test_publish_resumes_after_gh_release_create_failure(self):
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            work, bare, log_file, env = self._setup_sandbox(tmp)
            (tmp / "gh-create-fails").write_text("", encoding="utf-8")
            res = subprocess.run(
                ["bash", "scripts/publish-release.sh", "0.3.3", "8", "--publish"],
                cwd=work, env=env, capture_output=True, text=True,
            )
            self.assertNotEqual(res.returncode, 0)
            self.assertIn("重跑同一条命令", res.stderr)
            # tag 已经打在 HEAD 上并推到远端，但还没有 release
            head_sha = subprocess.check_output(["git", "-C", str(work), "rev-parse", "HEAD"], text=True).strip()
            local_commit = subprocess.check_output(
                ["git", "-C", str(work), "rev-parse", "refs/tags/v0.3.3^{commit}"], text=True
            ).strip()
            remote_commit = subprocess.check_output(
                ["git", "-C", str(bare), "rev-parse", "refs/tags/v0.3.3^{commit}"], text=True
            ).strip()
            self.assertEqual(local_commit, head_sha)
            self.assertEqual(remote_commit, head_sha)

            # 修好之后直接重跑同一条命令：不换版本号，从 gh release create 继续
            (tmp / "gh-create-fails").unlink()
            log_file.write_text("", encoding="utf-8")
            res2 = subprocess.run(
                ["bash", "scripts/publish-release.sh", "0.3.3", "8", "--publish"],
                cwd=work, env=env, capture_output=True, text=True,
            )
            self.assertEqual(res2.returncode, 0, res2.stderr + res2.stdout)
            self.assertIn("发布与线上复核全部通过", res2.stdout)
            self.assertIn("从失败的那一步继续", res2.stdout)
            logs = log_file.read_text(encoding="utf-8").splitlines()
            self.assertEqual(len([l for l in logs if l.startswith("gh release create")]), 1)
            # tag 已经推过，不再重复推送
            self.assertEqual(
                subprocess.check_output(["git", "-C", str(work), "tag", "--list"], text=True).strip(), "v0.3.3"
            )

    def test_publish_resumes_when_only_local_tag_left(self):
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            work, bare, log_file, env = self._setup_sandbox(tmp)
            # 模拟「tag 建好了，git push 失败」：本地有 tag，远端没有
            subprocess.run(["git", "-C", str(work), "tag", "-a", "v0.3.3", "-m", "x", "HEAD"], check=True)
            res = subprocess.run(
                ["bash", "scripts/publish-release.sh", "0.3.3", "8", "--publish"],
                cwd=work, env=env, capture_output=True, text=True,
            )
            self.assertEqual(res.returncode, 0, res.stderr + res.stdout)
            self.assertIn("发布与线上复核全部通过", res.stdout)
            remote_commit = subprocess.check_output(
                ["git", "-C", str(bare), "rev-parse", "refs/tags/v0.3.3^{commit}"], text=True
            ).strip()
            head_sha = subprocess.check_output(["git", "-C", str(work), "rev-parse", "HEAD"], text=True).strip()
            self.assertEqual(remote_commit, head_sha)

    def test_dry_run_reports_resume_plan_without_writes(self):
        with tempfile.TemporaryDirectory() as td:
            work, bare, log_file, env = self._setup_sandbox(Path(td))
            subprocess.run(["git", "-C", str(work), "tag", "-a", "v0.3.3", "-m", "x", "HEAD"], check=True)
            res = subprocess.run(
                ["bash", "scripts/publish-release.sh", "0.3.3", "8"],
                cwd=work, env=env, capture_output=True, text=True,
            )
            self.assertEqual(res.returncode, 0, res.stderr + res.stdout)
            self.assertIn("从失败的那一步继续", res.stdout)
            self.assertNotIn("git tag -a v0.3.3", res.stdout)
            self.assertNotIn("gh release create", log_file.read_text(encoding="utf-8"))
            self.assertEqual(
                subprocess.check_output(["git", "-C", str(bare), "tag", "--list"], text=True).strip(), ""
            )


if __name__ == "__main__":
    unittest.main()
