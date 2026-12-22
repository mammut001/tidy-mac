#!/usr/bin/env python3
"""scripts/release_checks.py 的单元测试：python3 scripts/test_release_checks.py"""
import json
import os
import plistlib
import sys
import tempfile
import unittest

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import release_checks as rc  # noqa: E402

FEED = "https://github.com/mammut001/tidy-mac/releases/latest/download/appcast.xml"
KEY = "gPw+qEU3HDbcrMWpBouiMW9Pkwcy4JSKDIsiOiduYrw="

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


if __name__ == "__main__":
    unittest.main()
