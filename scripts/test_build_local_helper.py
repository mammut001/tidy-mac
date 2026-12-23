#!/usr/bin/env python3
"""scripts/build_local_helper.py 的单元测试：python3 scripts/test_build_local_helper.py"""
import json
import os
from pathlib import Path
import plistlib
import sys
import tempfile
import unittest

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import build_local_helper as bh  # noqa: E402

KEY = "gPw+qEU3HDbcrMWpBouiMW9Pkwcy4JSKDIsiOiduYrw="


def make_fake_app(root: Path, name: str, *, version: str, build: str, public_key: str = bh.PLACEHOLDER_KEY) -> Path:
    app = root / name
    contents = app / "Contents"
    macos = contents / "MacOS"
    macos.mkdir(parents=True, exist_ok=True)
    exe = macos / "TidyMac"
    exe.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
    exe.chmod(0o755)
    info = {
        "CFBundleIdentifier": "com.example.TidyMac.dev",
        "CFBundleShortVersionString": version,
        "CFBundleVersion": build,
        "LSMinimumSystemVersion": "26.0",
        "SUPublicEDKey": public_key,
    }
    (contents / "Info.plist").write_bytes(plistlib.dumps(info))
    return app


class SparkleKeyDecisionTests(unittest.TestCase):
    def test_default_omits_key(self):
        with tempfile.TemporaryDirectory() as d:
            key_file = os.path.join(d, "key.txt")
            Path(key_file).write_text(KEY + "\n", encoding="utf-8")
            self.assertIsNone(
                bh.decide_sparkle_key(with_updates=False, dev=False, validation=False, preview=False, key_file=key_file)
            )

    def test_with_updates_returns_key(self):
        with tempfile.TemporaryDirectory() as d:
            key_file = os.path.join(d, "key.txt")
            Path(key_file).write_text(KEY + "\n", encoding="utf-8")
            self.assertEqual(
                bh.decide_sparkle_key(with_updates=True, dev=False, validation=False, preview=False, key_file=key_file),
                KEY,
            )

    def test_with_updates_forbidden_for_dev_validation_preview(self):
        with tempfile.TemporaryDirectory() as d:
            key_file = os.path.join(d, "key.txt")
            Path(key_file).write_text(KEY + "\n", encoding="utf-8")
            for kw in ({"dev": True}, {"validation": True}, {"preview": True}):
                args = dict(with_updates=True, dev=False, validation=False, preview=False, key_file=key_file)
                args.update(kw)
                with self.assertRaises(ValueError):
                    bh.decide_sparkle_key(**args)

    def test_placeholder_rejected_when_with_updates(self):
        with tempfile.TemporaryDirectory() as d:
            key_file = os.path.join(d, "key.txt")
            Path(key_file).write_text(bh.PLACEHOLDER_KEY + "\n", encoding="utf-8")
            with self.assertRaises(ValueError):
                bh.decide_sparkle_key(with_updates=True, dev=False, validation=False, preview=False, key_file=key_file)

    def test_built_plist_key_mismatch_fails(self):
        self.assertTrue(bh.check_built_update_key({"SUPublicEDKey": KEY}, expect_updates=False))
        self.assertTrue(bh.check_built_update_key({"SUPublicEDKey": bh.PLACEHOLDER_KEY}, expect_updates=True, expected_key=KEY))
        self.assertEqual(bh.check_built_update_key({"SUPublicEDKey": bh.PLACEHOLDER_KEY}, expect_updates=False), [])
        self.assertEqual(bh.check_built_update_key({"SUPublicEDKey": KEY}, expect_updates=True, expected_key=KEY), [])


class ReplaceGuardTests(unittest.TestCase):
    def test_refuses_when_running_and_allows_force(self):
        with tempfile.TemporaryDirectory() as d:
            root = Path(d)
            dest = make_fake_app(root, "Tidy Mac.app", version="0.3.0", build="5")
            ps = lambda: f"12345 {dest}/Contents/MacOS/TidyMac\n"
            cs = lambda _: "Signature=adhoc\nTeamIdentifier=not set\n"
            errs, replaced = bh.inspect_existing_destination(dest, "6", force=False, ps_runner=ps, codesign_runner=cs)
            self.assertTrue(any("正在运行" in e for e in errs))
            self.assertEqual(replaced["signature"], "ad-hoc")
            errs_force, _ = bh.inspect_existing_destination(dest, "6", force=True, ps_runner=ps, codesign_runner=cs)
            self.assertEqual(errs_force, [])

    def test_refuses_team_signed_and_allows_force(self):
        with tempfile.TemporaryDirectory() as d:
            root = Path(d)
            dest = make_fake_app(root, "Tidy Mac.app", version="0.3.0", build="5")
            ps = lambda: ""
            cs = lambda _: "Authority=Developer ID Application: Test\nTeamIdentifier=Z5D5N7CU6L\n"
            errs, replaced = bh.inspect_existing_destination(dest, "9", force=False, ps_runner=ps, codesign_runner=cs)
            self.assertTrue(any("Z5D5N7CU6L" in e for e in errs))
            self.assertEqual(replaced["signature"], "team-signed (TeamIdentifier=Z5D5N7CU6L)")
            errs_force, _ = bh.inspect_existing_destination(dest, "9", force=True, ps_runner=ps, codesign_runner=cs)
            self.assertEqual(errs_force, [])

    def test_allows_equal_build_but_refuses_downgrade(self):
        # project.yml 的 build 号在发布前不变，同一版本号重复构建（build 相等）必须放行；
        # 目标若是正式发布包，由团队签名检查拦住。
        with tempfile.TemporaryDirectory() as d:
            root = Path(d)
            dest = make_fake_app(root, "Tidy Mac.app", version="0.3.2", build="7")
            ps = lambda: ""
            cs = lambda _: "Signature=adhoc\nTeamIdentifier=not set\n"
            errs_eq, _ = bh.inspect_existing_destination(dest, "7", force=False, ps_runner=ps, codesign_runner=cs)
            self.assertEqual(errs_eq, [])
            errs_down, _ = bh.inspect_existing_destination(dest, "6", force=False, ps_runner=ps, codesign_runner=cs)
            self.assertTrue(any("高于" in e for e in errs_down))
            errs_up, _ = bh.inspect_existing_destination(dest, "8", force=False, ps_runner=ps, codesign_runner=cs)
            self.assertEqual(errs_up, [])

    def test_equal_build_still_refused_for_team_signed_destination(self):
        with tempfile.TemporaryDirectory() as d:
            root = Path(d)
            dest = make_fake_app(root, "Tidy Mac.app", version="0.3.2", build="7")
            ps = lambda: ""
            cs = lambda _: "Authority=Developer ID Application: Test\nTeamIdentifier=Z5D5N7CU6L\n"
            errs, _ = bh.inspect_existing_destination(dest, "7", force=False, ps_runner=ps, codesign_runner=cs)
            self.assertTrue(any("Z5D5N7CU6L" in e for e in errs))

    def test_preflight_destination_reports_before_build(self):
        with tempfile.TemporaryDirectory() as d:
            root = Path(d)
            dest = make_fake_app(root, "Tidy Mac.app", version="0.3.2", build="7")
            ps = lambda: f"12345 {dest}/Contents/MacOS/TidyMac\n"
            cs = lambda _: "Signature=adhoc\nTeamIdentifier=not set\n"
            errs = bh.preflight_destination(dest, "7", force=False, ps_runner=ps, codesign_runner=cs)
            self.assertTrue(any("正在运行" in e for e in errs))
            self.assertEqual(bh.preflight_destination(dest, "7", force=True, ps_runner=ps, codesign_runner=cs), [])
            self.assertEqual(bh.preflight_destination(root / "missing.app", "7", force=False, ps_runner=ps,
                                                      codesign_runner=cs), [])

    def test_project_build_number(self):
        self.assertEqual(bh.project_build_number('        CURRENT_PROJECT_VERSION: "7"\n'), "7")
        self.assertEqual(bh.project_build_number("  CURRENT_PROJECT_VERSION: 7  # 每次发布变大\n"), "7")
        self.assertIsNone(bh.project_build_number("name: X\n"))

    def test_install_rewrites_manifest_with_replaced_signature(self):
        with tempfile.TemporaryDirectory() as d:
            root = Path(d)
            src = make_fake_app(root / "src", "TidyMac.app", version="0.3.3", build="8")
            dest = make_fake_app(root / "out", "Tidy Mac.app", version="0.3.2", build="7")
            manifest = root / "out" / "LOCAL-BUILD.json"
            ps = lambda: ""
            cs = lambda _: "TeamIdentifier=Z5D5N7CU6L\n"
            with self.assertRaises(SystemExit):
                bh.install_bundle_safely(
                    src, dest, manifest,
                    expect_updates=False, expected_key=None, force=False,
                    skip_codesign_verify=True, ps_runner=ps, codesign_runner=cs,
                )
            self.assertFalse(manifest.exists())
            meta = bh.install_bundle_safely(
                src, dest, manifest,
                expect_updates=False, expected_key=None, force=True,
                skip_codesign_verify=True, ps_runner=ps, codesign_runner=cs,
            )
            disk_meta = json.loads(manifest.read_text(encoding="utf-8"))
            self.assertEqual(meta["replacedSignature"], "team-signed (TeamIdentifier=Z5D5N7CU6L)")
            self.assertEqual(disk_meta["version"], "0.3.3")
            self.assertEqual(disk_meta["build"], "8")
            self.assertFalse(disk_meta["inAppUpdates"])
            self.assertTrue(disk_meta["forced"])


if __name__ == "__main__":
    unittest.main()
