#!/usr/bin/env python3
"""scripts/release_checks.py 的单元测试：python3 scripts/test_release_checks.py"""
import base64
import json
import os
from pathlib import Path
import plistlib
import re
import subprocess
import sys
import tempfile
import unittest

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import release_checks as rc  # noqa: E402

FEED = "https://github.com/mammut001/tidy-mac/releases/latest/download/appcast.xml"
KEY = "gPw+qEU3HDbcrMWpBouiMW9Pkwcy4JSKDIsiOiduYrw="

# RFC 8032 测试向量 #3：固定字节串当作 zip 内容，测试无需私钥即可做真实 Ed25519 验签。
PUB_HEX = "fc51cd8e6218a1a38da47ed00230f0580816ed13ba3303ac5deb911548908025"
MSG_BYTES = bytes.fromhex("af82")
SIG_HEX = (
    "6291d657deec24024827e69c3abe01a30ce548a284743a445e3680d7db5ac3ac"
    "18ff9b538d16f290ae67f760984dc6594a7c15e9716ed28dc027beceea1ec40a"
)
PUB_B64 = base64.b64encode(bytes.fromhex(PUB_HEX)).decode("ascii")
SIG_B64 = base64.b64encode(bytes.fromhex(SIG_HEX)).decode("ascii")


def write_signed_release_dir(d: str) -> str:
    """在 d 里写一份签名自洽的 zip + appcast.xml，返回 zip 路径。"""
    zip_path = os.path.join(d, "TidyMac-0.3.3-macos.zip")
    with open(zip_path, "wb") as f:
        f.write(MSG_BYTES)
    appcast = f"""<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle"><channel>
<item>
  <sparkle:version>8</sparkle:version>
  <sparkle:shortVersionString>0.3.3</sparkle:shortVersionString>
  <sparkle:minimumSystemVersion>26.0</sparkle:minimumSystemVersion>
  <enclosure url="https://github.com/mammut001/tidy-mac/releases/download/v0.3.3/TidyMac-0.3.3-macos.zip" length="{len(MSG_BYTES)}" sparkle:edSignature="{SIG_B64}" type="application/octet-stream" />
</item>
</channel></rss>"""
    with open(os.path.join(d, "appcast.xml"), "w", encoding="utf-8") as f:
        f.write(appcast)
    return zip_path

GOOD_PLIST = {
    "CFBundleShortVersionString": "0.3.3",
    "CFBundleVersion": "8",
    "SUPublicEDKey": KEY,
    "SUFeedURL": FEED,
}

APPCAST = """<?xml version="1.0"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle"><channel>
<item><sparkle:version>7</sparkle:version><sparkle:shortVersionString>0.3.2</sparkle:shortVersionString></item>
</channel></rss>"""


class PlistChecks(unittest.TestCase):
    def check(self, **override):
        info = dict(GOOD_PLIST, **override)
        return rc.check_plist(info, "0.3.3", "8", KEY, FEED)

    def test_good_plist_passes(self):
        self.assertEqual(self.check(), [])

    def test_placeholder_public_key_fails(self):
        errors = self.check(SUPublicEDKey=rc.PLACEHOLDER_KEY)
        self.assertTrue(any("SUPublicEDKey" in e for e in errors))
        self.assertTrue(any("占位符" in e for e in errors))

    def test_unexpanded_build_setting_fails(self):
        errors = self.check(CFBundleVersion="$(CURRENT_PROJECT_VERSION)")
        self.assertTrue(any("CFBundleVersion" in e for e in errors))

    def test_wrong_build_number_fails(self):
        self.assertTrue(any("CFBundleVersion" in e for e in self.check(CFBundleVersion="7")))

    def test_wrong_version_fails(self):
        self.assertTrue(any("CFBundleShortVersionString" in e for e in self.check(CFBundleShortVersionString="0.3.2")))

    def test_wrong_feed_url_fails(self):
        self.assertTrue(any("SUFeedURL" in e for e in self.check(SUFeedURL="https://example.com/appcast.xml")))

    def test_missing_key_fails(self):
        info = dict(GOOD_PLIST)
        del info["SUFeedURL"]
        self.assertTrue(any("缺少 SUFeedURL" in e for e in rc.check_plist(info, "0.3.3", "8", KEY, FEED)))

    def test_cli_reads_a_real_plist_file(self):
        with tempfile.TemporaryDirectory() as d:
            path = os.path.join(d, "Info.plist")
            with open(path, "wb") as f:
                plistlib.dump(GOOD_PLIST, f)
            args = ["plist", "--plist", path, "--version", "0.3.3", "--build", "8", "--public-key", KEY, "--feed-url", FEED]
            self.assertEqual(rc.main(args), 0)
            args[args.index("8")] = "9"
            self.assertEqual(rc.main(args), 1)


class BuildFloor(unittest.TestCase):
    def test_higher_build_passes(self):
        self.assertEqual(rc.check_build_floor("0.3.3", 8, [5, 6, 7], rc.appcast_items(APPCAST)), [])

    def test_equal_to_previous_tag_fails(self):
        self.assertTrue(rc.check_build_floor("0.3.3", 7, [5, 6, 7], []))

    def test_lower_than_appcast_fails(self):
        self.assertTrue(rc.check_build_floor("0.3.3", 7, [], rc.appcast_items(APPCAST)))

    def test_stale_appcast_of_same_version_is_ignored(self):
        # 上一次同版本运行失败留下的 appcast 不该挡住重跑。
        self.assertEqual(rc.check_build_floor("0.3.2", 7, [5, 6], rc.appcast_items(APPCAST)), [])

    def test_first_release_has_no_floor(self):
        self.assertEqual(rc.check_build_floor("0.1.0", 1, [], []), [])

    def test_appcast_items_parse(self):
        self.assertEqual(rc.appcast_items(APPCAST), [("0.3.2", "7")])


class ProjectYml(unittest.TestCase):
    YML = '        MARKETING_VERSION: "0.3.3"\n        CURRENT_PROJECT_VERSION: "8"\n'

    def test_matching_passes(self):
        self.assertEqual(rc.check_project_yml(self.YML, "0.3.3", "8"), [])

    def test_stale_project_yml_fails(self):
        self.assertTrue(rc.check_project_yml(self.YML, "0.3.4", "8"))
        self.assertTrue(rc.check_project_yml(self.YML, "0.3.3", "9"))

    def test_missing_key_fails(self):
        self.assertTrue(rc.check_project_yml("name: X\n", "0.3.3", "8"))

    def test_unquoted_value_and_comment(self):
        self.assertEqual(rc.yml_values("  CURRENT_PROJECT_VERSION: 7  # 每次发布变大\n", "CURRENT_PROJECT_VERSION"), ["7"])


class DsymUuidChecks(unittest.TestCase):
    DSYM_OUT = (
        "UUID: 866218B6-62B1-3B84-8147-3558910BC0F5 (arm64) /x/TidyMac.app.dSYM/Contents/Resources/DWARF/TidyMac\n"
        "UUID: AEB0C09F-F962-3ADC-90A7-A14B93920523 (x86_64) /x/TidyMac.app.dSYM/Contents/Resources/DWARF/TidyMac\n"
    )
    BIN_OUT = (
        "UUID: 866218b6-62b1-3b84-8147-3558910bc0f5 (arm64) /y/Tidy Mac.app/Contents/MacOS/TidyMac\n"
        "UUID: AEB0C09F-F962-3ADC-90A7-A14B93920523 (x86_64) /y/Tidy Mac.app/Contents/MacOS/TidyMac\n"
    )

    def test_matching_universal_uuids_pass(self):
        self.assertEqual(rc.check_dsym_uuids(rc.parse_dwarfdump_uuids(self.DSYM_OUT), rc.parse_dwarfdump_uuids(self.BIN_OUT)), [])

    def test_missing_arch_fails(self):
        only_arm = self.DSYM_OUT.splitlines()[0]
        errs = rc.check_dsym_uuids(rc.parse_dwarfdump_uuids(only_arm), rc.parse_dwarfdump_uuids(self.BIN_OUT))
        self.assertTrue(any("x86_64" in e for e in errs))

    def test_uuid_mismatch_fails(self):
        bad_bin = self.BIN_OUT.replace("AEB0C09F", "00000000")
        errs = rc.check_dsym_uuids(rc.parse_dwarfdump_uuids(self.DSYM_OUT), rc.parse_dwarfdump_uuids(bad_bin))
        self.assertTrue(any("x86_64" in e and "不一致" in e for e in errs))

    def test_empty_output_fails(self):
        self.assertTrue(rc.check_dsym_uuids({}, rc.parse_dwarfdump_uuids(self.BIN_OUT)))


class SparklePinChecks(unittest.TestCase):
    YML = """
packages:
  Sparkle:
    url: https://github.com/sparkle-project/Sparkle
    from: 2.6.0
"""
    RESOLVED = json.dumps({
        "pins": [{
            "identity": "sparkle",
            "state": {"version": "2.10.1"},
        }],
        "version": 3,
    })

    def test_valid_pin_and_embedded_version_pass(self):
        self.assertEqual(rc.check_sparkle_pin(self.YML, self.RESOLVED, "2.10.1"), [])

    def test_major_bump_fails_from_constraint(self):
        bad = json.dumps({"pins": [{"identity": "sparkle", "state": {"version": "3.0.0"}}]})
        self.assertTrue(rc.check_sparkle_pin(self.YML, bad))

    def test_zero_major_minor_bump_fails(self):
        self.assertFalse(rc.version_satisfies_from("0.2.0", "0.1.5"))
        self.assertTrue(rc.version_satisfies_from("0.1.9", "0.1.5"))

    def test_embedded_mismatch_fails(self):
        errs = rc.check_sparkle_pin(self.YML, self.RESOLVED, "2.9.0")
        self.assertTrue(any("2.9.0" in e for e in errs))


class SparkleEntitlementChecks(unittest.TestCase):
    def test_empty_downloader_entitlements_allowed(self):
        empty = plistlib.dumps({})
        self.assertEqual(rc.check_sparkle_component_entitlements("Downloader.xpc", empty), [])
        self.assertEqual(rc.check_sparkle_component_entitlements("Downloader.xpc", b""), [])

    def test_sandboxed_downloader_without_network_fails(self):
        bad = plistlib.dumps({"com.apple.security.app-sandbox": True})
        errs = rc.check_sparkle_component_entitlements("Downloader.xpc", bad)
        self.assertTrue(any("network.client" in e for e in errs))

    def test_sandboxed_downloader_with_network_passes(self):
        good = plistlib.dumps({
            "com.apple.security.app-sandbox": True,
            "com.apple.security.network.client": True,
        })
        self.assertEqual(rc.check_sparkle_component_entitlements("Downloader.xpc", good), [])

    def test_get_task_allow_rejected(self):
        bad = plistlib.dumps({"com.apple.security.get-task-allow": True})
        errs = rc.check_sparkle_component_entitlements("Installer.xpc", bad)
        self.assertTrue(any("get-task-allow" in e for e in errs))


class PublishChecks(unittest.TestCase):
    LIVE_APPCAST = """<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle"><channel>
<item>
  <sparkle:version>7</sparkle:version>
  <sparkle:shortVersionString>0.3.2</sparkle:shortVersionString>
  <sparkle:minimumSystemVersion>26.0</sparkle:minimumSystemVersion>
  <enclosure url="https://github.com/mammut001/tidy-mac/releases/download/v0.3.2/TidyMac-0.3.2-macos.zip" length="7633503" sparkle:edSignature="SIG" type="application/octet-stream" />
</item>
</channel></rss>"""

    def test_parse_and_compare_live_appcast(self):
        item = rc.parse_appcast_latest(self.LIVE_APPCAST)
        self.assertEqual(item["shortVersionString"], "0.3.2")
        self.assertEqual(item["version"], "7")
        self.assertEqual(item["length"], "7633503")
        self.assertEqual(rc.check_appcast_item(item, require_build_gt=8), [])
        self.assertTrue(rc.check_appcast_item(item, require_build_gt=7))

    def test_ci_run_check(self):
        ok = json.dumps([{"status": "completed", "conclusion": "success"}])
        bad = json.dumps([{"status": "completed", "conclusion": "failure"}])
        pending = json.dumps([{"status": "in_progress", "conclusion": ""}])
        self.assertEqual(rc.check_ci_runs(ok), [])
        self.assertTrue(rc.check_ci_runs(bad))
        self.assertTrue(rc.check_ci_runs(pending))
        self.assertTrue(rc.check_ci_runs("[]"))

    def test_release_dir_rejects_stale_zip_and_unpublishable(self):
        with tempfile.TemporaryDirectory() as d:
            with open(os.path.join(d, "TidyMac-0.3.2-macos.zip"), "wb") as f:
                f.write(b"old")
            with open(os.path.join(d, "TidyMac-0.3.3-macos.zip"), "wb") as f:
                f.write(b"new")
            with open(os.path.join(d, "appcast.xml"), "w", encoding="utf-8") as f:
                f.write(self.LIVE_APPCAST)
            errs = rc.check_release_dir(d, "0.3.3", "8", "mammut001/tidy-mac", KEY)
            self.assertTrue(any("必须是且仅是" in e for e in errs))
            with open(os.path.join(d, "UNPUBLISHABLE"), "w", encoding="utf-8") as f:
                f.write("bad")
            errs = rc.check_release_dir(d, "0.3.3", "8", "mammut001/tidy-mac", KEY)
            self.assertTrue(any("UNPUBLISHABLE" in e for e in errs))

    def test_build_source_requires_head_commit_and_matching_zip(self):
        head = "a" * 40
        other = "b" * 40
        with tempfile.TemporaryDirectory() as d:
            zip_path = os.path.join(d, "TidyMac-0.3.3-macos.zip")
            with open(zip_path, "wb") as f:
                f.write(b"new")
            source_path = os.path.join(d, "BUILD-SOURCE.json")
            # 没有 BUILD-SOURCE.json：无法确认 zip 来自 HEAD
            errs = rc.check_build_source(d, expect_commit=head, version="0.3.3", build="8", zip_path=zip_path)
            self.assertTrue(any("BUILD-SOURCE.json" in e and "make-release.sh" in e for e in errs))
            # 记录的是别的提交（fix B 合进来、zip 却还是 A 构建的）：拒绝
            with open(source_path, "w", encoding="utf-8") as f:
                json.dump({"commit": other, "version": "0.3.3", "build": "8",
                           "zipSha256": rc.sha256_file(zip_path)}, f)
            errs = rc.check_build_source(d, expect_commit=head, version="0.3.3", build="8", zip_path=zip_path)
            self.assertTrue(any(other in e and head in e for e in errs))
            # 记录对得上：通过
            with open(source_path, "w", encoding="utf-8") as f:
                json.dump({"commit": head, "version": "0.3.3", "build": "8",
                           "zipSha256": rc.sha256_file(zip_path)}, f)
            self.assertEqual(
                rc.check_build_source(d, expect_commit=head, version="0.3.3", build="8", zip_path=zip_path), []
            )
            # zip 在构建后被换过：sha256 对不上
            with open(zip_path, "wb") as f:
                f.write(b"tampered")
            errs = rc.check_build_source(d, expect_commit=head, version="0.3.3", build="8", zip_path=zip_path)
            self.assertTrue(any("sha256" in e for e in errs))

    def test_release_dir_with_expect_commit_rejects_zip_from_another_commit(self):
        head = "c" * 40
        with tempfile.TemporaryDirectory() as d:
            zip_path = write_signed_release_dir(d)
            with open(os.path.join(d, "BUILD-SOURCE.json"), "w", encoding="utf-8") as f:
                json.dump({"commit": "d" * 40, "version": "0.3.3", "build": "8",
                           "zipSha256": rc.sha256_file(zip_path)}, f)
            # 不带 --expect-commit 时只看 zip 与 appcast 自身是否自洽
            self.assertEqual(rc.check_release_dir(d, "0.3.3", "8", "mammut001/tidy-mac", PUB_B64), [])
            errs = rc.check_release_dir(d, "0.3.3", "8", "mammut001/tidy-mac", PUB_B64, expect_commit=head)
            self.assertTrue(any(head in e for e in errs))

    def test_release_dir_cli_passes_expect_commit(self):
        head = "e" * 40
        with tempfile.TemporaryDirectory() as d:
            zip_path = write_signed_release_dir(d)
            with open(os.path.join(d, "BUILD-SOURCE.json"), "w", encoding="utf-8") as f:
                json.dump({"commit": head, "version": "0.3.3", "build": "8",
                           "zipSha256": rc.sha256_file(zip_path)}, f)
            args = ["release-dir", "--dir", d, "--version", "0.3.3", "--build", "8",
                    "--repo-slug", "mammut001/tidy-mac", "--public-key", PUB_B64, "--expect-commit", head]
            self.assertEqual(rc.main(args), 0)
            args[-1] = "f" * 40
            self.assertEqual(rc.main(args), 1)

    def test_zip_match(self):
        with tempfile.TemporaryDirectory() as d:
            a = os.path.join(d, "a.zip")
            b = os.path.join(d, "b.zip")
            c = os.path.join(d, "c.zip")
            for p, data in ((a, b"hello"), (b, b"hello"), (c, b"hellO")):
                with open(p, "wb") as f:
                    f.write(data)
            self.assertEqual(rc.check_zip_match(a, b, 5), [])
            self.assertTrue(rc.check_zip_match(a, c, 5))
            self.assertTrue(rc.check_zip_match(a, b, 6))


class BuildTreeChecks(unittest.TestCase):
    """make-release.sh 在 xcodebuild 之后立刻核对源码树：构建期间改了源码就不能记成那个提交。"""

    def test_unchanged_tree_passes(self):
        head = "a" * 40
        self.assertEqual(rc.check_build_tree(head, "", expect_commit=head), [])

    def test_branch_switch_during_build_fails(self):
        errs = rc.check_build_tree("b" * 40, "", expect_commit="a" * 40)
        self.assertTrue(any("HEAD" in e and "a" * 40 in e for e in errs))

    def test_dirty_tree_after_build_fails(self):
        # 构建期间别的 session 改了源码、之后又改回去：HEAD 没变，但工作区不再是干净的
        head = "a" * 40
        errs = rc.check_build_tree(head, " M TidyMac/AppModel.swift\n", expect_commit=head)
        self.assertTrue(any("工作区" in e and "AppModel.swift" in e for e in errs))

    def test_cli_reads_real_git_tree(self):
        # 在一个临时仓库里真跑一次 CLI：HEAD 与自己相等且树干净时通过，换成别的提交就失败
        script = os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))),
                              "scripts", "release_checks.py")
        with tempfile.TemporaryDirectory() as d:
            subprocess.run(["git", "init", "-b", "main", d], check=True, capture_output=True)
            subprocess.run(["git", "-C", d, "config", "user.name", "Test"], check=True)
            subprocess.run(["git", "-C", d, "config", "user.email", "test@example.com"], check=True)
            subprocess.run(["git", "-C", d, "commit", "--allow-empty", "-m", "init"], check=True, capture_output=True)
            head = subprocess.check_output(["git", "-C", d, "rev-parse", "HEAD"], text=True).strip()
            ok = subprocess.run([sys.executable, script, "build-tree", "--expect-commit", head], cwd=d,
                                capture_output=True, text=True)
            self.assertEqual(ok.returncode, 0, ok.stderr)
            bad = subprocess.run([sys.executable, script, "build-tree", "--expect-commit", "0" * 40], cwd=d,
                                 capture_output=True, text=True)
            self.assertEqual(bad.returncode, 1)
            # 构建期间改了源码（哪怕之后又改回去）也不能通过
            (Path(d) / "AppModel.swift").write_text("// edit\n", encoding="utf-8")
            dirty = subprocess.run([sys.executable, script, "build-tree", "--expect-commit", head], cwd=d,
                                   capture_output=True, text=True)
            self.assertEqual(dirty.returncode, 1)
            self.assertIn("AppModel.swift", dirty.stderr)


class PublishedReleaseChecks(unittest.TestCase):
    """gh release view 的 JSON：只有非草稿且资产齐全的 release 才允许只重跑线上复核。"""

    def test_complete_release_passes(self):
        data = {"isDraft": False, "assets": [{"name": "TidyMac-0.3.3-macos.zip"}, {"name": "appcast.xml"}]}
        self.assertEqual(
            rc.check_published_release(json.dumps(data), ["TidyMac-0.3.3-macos.zip", "appcast.xml"]), []
        )

    def test_draft_release_fails(self):
        data = {"isDraft": True, "assets": [{"name": "TidyMac-0.3.3-macos.zip"}, {"name": "appcast.xml"}]}
        errs = rc.check_published_release(json.dumps(data), ["TidyMac-0.3.3-macos.zip", "appcast.xml"])
        self.assertTrue(any("草稿" in e for e in errs))

    def test_missing_asset_fails(self):
        data = {"isDraft": False, "assets": [{"name": "TidyMac-0.3.3-macos.zip"}]}
        errs = rc.check_published_release(json.dumps(data), ["TidyMac-0.3.3-macos.zip", "appcast.xml"])
        self.assertTrue(any("appcast.xml" in e for e in errs))

    def test_invalid_json_fails(self):
        self.assertTrue(rc.check_published_release("not json", []))

    def test_cli_reads_json_file(self):
        with tempfile.TemporaryDirectory() as d:
            path = os.path.join(d, "release.json")
            with open(path, "w", encoding="utf-8") as f:
                json.dump({"isDraft": False, "assets": [{"name": "appcast.xml"}]}, f)
            self.assertEqual(
                rc.main(["published-release", "--json-file", path, "--require-asset", "appcast.xml"]), 0
            )
            self.assertEqual(
                rc.main(["published-release", "--json-file", path,
                         "--require-asset", "TidyMac-0.3.3-macos.zip"]), 1
            )


class MakeReleaseScriptTests(unittest.TestCase):
    """make-release.sh 必须在 xcodebuild 成功之后、写 BUILD-SOURCE.json 之前核对源码树，
    并且只用构建开始时的发布说明拷贝生成 appcast。"""

    SCRIPT = os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))),
                          "scripts", "make-release.sh")

    def text(self) -> str:
        with open(self.SCRIPT, encoding="utf-8") as f:
            return f.read()

    def test_build_tree_checked_right_after_xcodebuild(self):
        text = self.text()
        build_at = text.index("xcodebuild -project")
        check_at = text.index("build-tree --expect-commit")
        source_at = text.index("BUILD-SOURCE.json.tmp")
        self.assertLess(build_at, check_at, "build-tree 必须在 xcodebuild 之后")
        self.assertLess(check_at, source_at, "build-tree 必须在写 BUILD-SOURCE.json 之前")
        # 只在构建后查一次：公证完再查会白扔产物，而且改源码已影响不到编好的 app
        self.assertEqual(text.count("build-tree --expect-commit"), 1)

    def test_build_tree_check_skipped_for_unpublishable_build(self):
        # TIDYMAC_ALLOW_DIRTY=1 的试验产物本来就不能发布，不该因为工作区脏而中断
        text = self.text()
        start = text.index('if [[ "$UNPUBLISHABLE" != 1 ]]; then')
        end = text.index("\nfi\n", start)
        self.assertIn("build-tree --expect-commit", text[start:end])

    def test_appcast_uses_notes_copy_taken_before_build(self):
        text = self.text()
        copy_at = text.index('cp "$NOTES_FILE" "$NOTES_COPY"')
        build_at = text.index("xcodebuild -project")
        self.assertLess(copy_at, build_at, "发布说明要在构建前拷到临时目录")
        self.assertIn('--notes "$NOTES_COPY"', text)
        self.assertNotIn('--notes "$NOTES_FILE"', text)


class VerifyWorkflow(unittest.TestCase):
    """verify.yml 的超时设置：job 级超时会被 GitHub 当成取消，failure() 为假，日志就不会上传。"""

    WORKFLOW = os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))),
                            ".github", "workflows", "verify.yml")

    def steps(self) -> list[tuple[int, str]]:
        """返回 [(行号, 步骤文本)]，步骤之间用 `- name:` 切分。"""
        with open(self.WORKFLOW, encoding="utf-8") as f:
            lines = f.read().splitlines()
        starts = [i for i, line in enumerate(lines) if line.lstrip().startswith("- name:")]
        chunks = []
        for idx, start in enumerate(starts):
            end = starts[idx + 1] if idx + 1 < len(starts) else len(lines)
            chunks.append((start + 1, "\n".join(lines[start:end])))
        return chunks

    def test_verify_step_has_its_own_timeout(self):
        # 跑测试的步骤必须有步骤级超时，而且要比 job 级超时短，给上传日志留时间。
        with open(self.WORKFLOW, encoding="utf-8") as f:
            text = f.read()
        job_timeout = [int(v) for v in re.findall(r"^    timeout-minutes:\s*(\d+)\s*$", text, re.M)]
        self.assertEqual(len(job_timeout), 1, "job 级 timeout-minutes 应该只有一个")
        verify_steps = [body for _, body in self.steps() if "bash scripts/verify.sh" in body]
        self.assertEqual(len(verify_steps), 1)
        step_timeout = re.search(r"^\s+timeout-minutes:\s*(\d+)\s*$", verify_steps[0], re.M)
        self.assertIsNotNone(step_timeout, "跑测试的步骤缺少步骤级 timeout-minutes")
        self.assertLess(int(step_timeout.group(1)), job_timeout[0])

    def test_failure_upload_still_guarded_by_failure(self):
        upload = [body for _, body in self.steps() if "upload-artifact" in body]
        self.assertEqual(len(upload), 1)
        self.assertIn("if: failure()", upload[0])


if __name__ == "__main__":
    unittest.main()
