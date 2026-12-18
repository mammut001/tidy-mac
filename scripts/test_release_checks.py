#!/usr/bin/env python3
"""scripts/release_checks.py 的单元测试：python3 scripts/test_release_checks.py"""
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


if __name__ == "__main__":
    unittest.main()
