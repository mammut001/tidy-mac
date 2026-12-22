#!/usr/bin/env python3
"""scripts/release_appcast.py 的单元测试：python3 scripts/test_release_appcast.py"""
import os
import plistlib
import sys
import tempfile
import unittest
import xml.etree.ElementTree as ET

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import release_appcast as ra  # noqa: E402

REPO = "mammut001/tidy-mac"
SIG = "A" * 86 + "=="


class ReleaseAppcastTests(unittest.TestCase):
    def _make_artifacts(self, d: str, *, min_os: str = "27.0", notes: str = "- 修复若干问题\n", payload: bytes = b"zipdata"):
        plist_path = os.path.join(d, "Info.plist")
        zip_path = os.path.join(d, "TidyMac-0.4.0-macos.zip")
        notes_path = os.path.join(d, "0.4.0.md")
        out_path = os.path.join(d, "appcast.xml")
        with open(plist_path, "wb") as f:
            plistlib.dump(
                {
                    "CFBundleShortVersionString": "0.4.0",
                    "CFBundleVersion": "9",
                    "LSMinimumSystemVersion": min_os,
                },
                f,
            )
        with open(zip_path, "wb") as f:
            f.write(payload)
        with open(notes_path, "w", encoding="utf-8") as f:
            f.write(notes)
        return plist_path, zip_path, notes_path, out_path

    def test_minimum_system_version_comes_from_plist(self):
        with tempfile.TemporaryDirectory() as d:
            plist_path, zip_path, notes_path, out_path = self._make_artifacts(d, min_os="27.0")
            xml_text = ra.generate_from_artifacts(
                plist_path=plist_path,
                zip_path=zip_path,
                signature=SIG,
                notes_path=notes_path,
                repo_slug=REPO,
                output_path=out_path,
                pub_date="Tue, 22 Dec 2026 12:00:00 +0000",
            )
            self.assertIn("<sparkle:minimumSystemVersion>27.0</sparkle:minimumSystemVersion>", xml_text)
            self.assertNotIn("<sparkle:minimumSystemVersion>26.0</sparkle:minimumSystemVersion>", xml_text)
            self.assertIn("<sparkle:fullReleaseNotesLink>https://github.com/mammut001/tidy-mac/releases/tag/v0.4.0</sparkle:fullReleaseNotesLink>", xml_text)
            self.assertNotIn("sparkle:releaseNotesLink", xml_text)
            self.assertIn("<description><![CDATA[", xml_text)

    def test_xml_special_chars_and_cdata_end_are_escaped(self):
        notes = "## 更新 & 改进\n- 修复 `<tag>` 与 \"引号\" 以及 ]]> 边界\n- 加速 **扫描**"
        with tempfile.TemporaryDirectory() as d:
            plist_path, zip_path, notes_path, out_path = self._make_artifacts(d, notes=notes)
            xml_text = ra.generate_from_artifacts(
                plist_path=plist_path,
                zip_path=zip_path,
                signature=SIG,
                notes_path=notes_path,
                repo_slug=REPO,
                output_path=out_path,
                pub_date="Tue, 22 Dec 2026 12:00:00 +0000",
            )
            root = ET.fromstring(xml_text)
            desc = root.find("./channel/item/description").text
            self.assertIn("<h3>更新 &amp; 改进</h3>", desc)
            self.assertIn("&lt;tag&gt;", desc)
            self.assertIn("&quot;引号&quot;", desc)
            self.assertIn("]]&gt;", desc)
            self.assertIn("<strong>扫描</strong>", desc)

    def test_cdata_splits_raw_terminator(self):
        wrapped = ra._cdata("before]]>after")
        self.assertIn("]]]]><![CDATA[>", wrapped)
        root = ET.fromstring(f"<item><description>{wrapped}</description></item>")
        self.assertEqual(root.findtext("description").strip(), "before]]>after")

    def test_empty_notes_rejected(self):
        with tempfile.TemporaryDirectory() as d:
            plist_path, zip_path, notes_path, out_path = self._make_artifacts(d, notes="   \n")
            with self.assertRaises(ValueError):
                ra.generate_from_artifacts(
                    plist_path=plist_path,
                    zip_path=zip_path,
                    signature=SIG,
                    notes_path=notes_path,
                    repo_slug=REPO,
                    output_path=out_path,
                )

    def test_missing_min_os_rejected(self):
        with tempfile.TemporaryDirectory() as d:
            plist_path, zip_path, notes_path, out_path = self._make_artifacts(d, min_os="")
            with self.assertRaises(ValueError):
                ra.generate_from_artifacts(
                    plist_path=plist_path,
                    zip_path=zip_path,
                    signature=SIG,
                    notes_path=notes_path,
                    repo_slug=REPO,
                    output_path=out_path,
                )

    def test_self_check_rejects_wrong_length(self):
        xml_text = ra.generate_appcast_xml(
            version="0.4.0",
            build="9",
            minimum_system_version="26.0",
            feed_url=f"https://github.com/{REPO}/releases/latest/download/appcast.xml",
            download_url=f"https://github.com/{REPO}/releases/download/v0.4.0/TidyMac-0.4.0-macos.zip",
            full_notes_url=f"https://github.com/{REPO}/releases/tag/v0.4.0",
            length=1234,
            signature=SIG,
            notes_markdown="- ok",
            pub_date="Tue, 22 Dec 2026 12:00:00 +0000",
        )
        with self.assertRaises(ValueError):
            ra.validate_appcast_xml(
                xml_text,
                expected_version="0.4.0",
                expected_build="9",
                expected_min_os="26.0",
                expected_url=f"https://github.com/{REPO}/releases/download/v0.4.0/TidyMac-0.4.0-macos.zip",
                expected_length=9999,
                expected_signature=SIG,
            )


if __name__ == "__main__":
    unittest.main()
