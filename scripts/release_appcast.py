#!/usr/bin/env python3
"""生成并自检 Sparkle appcast.xml（纯标准库）。

改进点：
  - sparkle:minimumSystemVersion 从构建产物 Info.plist 的 LSMinimumSystemVersion 读取，不再写死 26.0；
  - 发布说明直接嵌入 <description><![CDATA[...]]></description>，GitHub 页面只作 sparkle:fullReleaseNotesLink；
  - 所有 XML / HTML 文本正确转义，避免特殊字符损坏 feed；
  - 生成后回读解析，核对版本、build、最小系统版本、enclosure URL/length/签名与 description。
"""
from __future__ import annotations

import argparse
from datetime import datetime, timezone
from email.utils import format_datetime
import html
import os
import plistlib
import re
import sys
import xml.etree.ElementTree as ET

SPARKLE_NS = "http://www.andymatuschak.org/xml-namespaces/sparkle"


def _inline_markdown_to_html(text: str) -> str:
    """把行内代码与加粗转成简单 HTML，其余文本一律先转义。"""
    escaped = html.escape(text, quote=True)
    escaped = re.sub(r"`([^`]+)`", r"<code>\1</code>", escaped)
    escaped = re.sub(r"\*\*([^*]+)\*\*", r"<strong>\1</strong>", escaped)
    return escaped


def markdown_to_simple_html(markdown_text: str) -> str:
    """把发布说明 Markdown 转成 Sparkle 更新弹窗能离线渲染的简单 HTML。"""
    lines = markdown_text.strip().splitlines()
    if not lines:
        return ""
    blocks: list[str] = []
    in_list = False
    paragraph: list[str] = []

    def flush_paragraph() -> None:
        if paragraph:
            joined = "<br />".join(_inline_markdown_to_html(p) for p in paragraph)
            blocks.append(f"<p>{joined}</p>")
            paragraph.clear()

    def close_list() -> None:
        nonlocal in_list
        if in_list:
            blocks.append("</ul>")
            in_list = False

    for raw in lines:
        line = raw.strip()
        if not line:
            flush_paragraph()
            close_list()
            continue
        heading = re.match(r"^(#{1,4})\s+(.*)$", line)
        if heading:
            flush_paragraph()
            close_list()
            level = min(len(heading.group(1)) + 1, 4)
            blocks.append(f"<h{level}>{_inline_markdown_to_html(heading.group(2).strip())}</h{level}>")
            continue
        bullet = re.match(r"^[-*+]\s+(.*)$", line)
        if bullet:
            flush_paragraph()
            if not in_list:
                blocks.append("<ul>")
                in_list = True
            blocks.append(f"<li>{_inline_markdown_to_html(bullet.group(1).strip())}</li>")
            continue
        close_list()
        paragraph.append(line)

    flush_paragraph()
    close_list()
    return "\n".join(blocks)


def _xml_text(value: str) -> str:
    return html.escape(value, quote=False)


def _xml_attr(value: str) -> str:
    return html.escape(value, quote=True)


def _cdata(value: str) -> str:
    # CDATA 不能直接包含 "]]>"，拆分拼接是最标准的安全写法。
    safe = value.replace("]]>", "]]]]><![CDATA[>")
    return f"<![CDATA[\n{safe}\n]]>"


def generate_appcast_xml(
    *,
    version: str,
    build: str,
    minimum_system_version: str,
    feed_url: str,
    download_url: str,
    full_notes_url: str,
    length: int,
    signature: str,
    notes_markdown: str,
    pub_date: str | None = None,
) -> str:
    if not version.strip():
        raise ValueError("版本号不能为空")
    if not build.strip() or not build.strip().isdigit():
        raise ValueError(f"build 号必须是非负整数：{build!r}")
    if not minimum_system_version.strip():
        raise ValueError("Info.plist 缺少 LSMinimumSystemVersion")
    if length <= 0:
        raise ValueError(f"zip 长度必须大于 0：{length}")
    if not signature.strip():
        raise ValueError("Sparkle EdDSA 签名不能为空")
    notes_html = markdown_to_simple_html(notes_markdown)
    if not notes_html:
        raise ValueError("发布说明不能为空")
    if pub_date is None:
        pub_date = format_datetime(datetime.now(timezone.utc), usegmt=False)

    xml_text = (
        '<?xml version="1.0" encoding="utf-8"?>\n'
        '<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">\n'
        '  <channel>\n'
        '    <title>Tidy Mac</title>\n'
        f'    <link>{_xml_text(feed_url)}</link>\n'
        '    <description>Tidy Mac — in-app updates.</description>\n'
        '    <item>\n'
        f'      <title>Version {_xml_text(version)}</title>\n'
        f'      <pubDate>{_xml_text(pub_date)}</pubDate>\n'
        f'      <sparkle:version>{_xml_text(build)}</sparkle:version>\n'
        f'      <sparkle:shortVersionString>{_xml_text(version)}</sparkle:shortVersionString>\n'
        f'      <sparkle:minimumSystemVersion>{_xml_text(minimum_system_version)}</sparkle:minimumSystemVersion>\n'
        f'      <description>{_cdata(notes_html)}</description>\n'
        f'      <sparkle:fullReleaseNotesLink>{_xml_text(full_notes_url)}</sparkle:fullReleaseNotesLink>\n'
        f'      <enclosure url="{_xml_attr(download_url)}" length="{length}" '
        f'sparkle:edSignature="{_xml_attr(signature)}" type="application/octet-stream" />\n'
        '    </item>\n'
        '  </channel>\n'
        '</rss>\n'
    )
    validate_appcast_xml(
        xml_text,
        expected_version=version,
        expected_build=build,
        expected_min_os=minimum_system_version,
        expected_url=download_url,
        expected_length=length,
        expected_signature=signature,
        expected_full_notes_url=full_notes_url,
    )
    return xml_text


def validate_appcast_xml(
    xml_text: str,
    *,
    expected_version: str,
    expected_build: str,
    expected_min_os: str,
    expected_url: str,
    expected_length: int,
    expected_signature: str,
    expected_full_notes_url: str | None = None,
) -> None:
    """回读解析生成的 appcast.xml，确认所有字段与产物完全一致。"""
    root = ET.fromstring(xml_text)
    items = list(root.iter("item"))
    if len(items) != 1:
        raise ValueError(f"appcast 应恰好包含 1 个 item，实际 {len(items)} 个")
    item = items[0]

    def require_text(tag: str, expected: str, label: str) -> None:
        got = (item.findtext(tag) or "").strip()
        if got != expected:
            raise ValueError(f"appcast 的 {label} 是 {got!r}，应为 {expected!r}")

    require_text(f"{{{SPARKLE_NS}}}shortVersionString", expected_version, "shortVersionString")
    require_text(f"{{{SPARKLE_NS}}}version", expected_build, "sparkle:version")
    require_text(f"{{{SPARKLE_NS}}}minimumSystemVersion", expected_min_os, "sparkle:minimumSystemVersion")

    if expected_full_notes_url is not None:
        require_text(
            f"{{{SPARKLE_NS}}}fullReleaseNotesLink",
            expected_full_notes_url,
            "sparkle:fullReleaseNotesLink",
        )
    if item.find(f"{{{SPARKLE_NS}}}releaseNotesLink") is not None:
        raise ValueError("appcast 不应再使用 sparkle:releaseNotesLink 指向 GitHub 整页")

    description = (item.findtext("description") or "").strip()
    if not description:
        raise ValueError("appcast 的 description 不能为空")

    enclosure = item.find("enclosure")
    if enclosure is None:
        raise ValueError("appcast 缺少 enclosure")
    if enclosure.attrib.get("url") != expected_url:
        raise ValueError(
            f"appcast 的 enclosure url 是 {enclosure.attrib.get('url')!r}，应为 {expected_url!r}"
        )
    length_raw = enclosure.attrib.get("length", "")
    if length_raw != str(expected_length):
        raise ValueError(
            f"appcast 的 enclosure length 是 {length_raw!r}，应为 {str(expected_length)!r}"
        )
    sig_attr = f"{{{SPARKLE_NS}}}edSignature"
    if enclosure.attrib.get(sig_attr) != expected_signature:
        raise ValueError("appcast 的 enclosure sparkle:edSignature 与传入签名不一致")


def generate_from_artifacts(
    *,
    plist_path: str,
    zip_path: str,
    signature: str,
    notes_path: str,
    repo_slug: str,
    output_path: str,
    pub_date: str | None = None,
) -> str:
    with open(plist_path, "rb") as f:
        info = plistlib.load(f)
    version = str(info.get("CFBundleShortVersionString", "")).strip()
    build = str(info.get("CFBundleVersion", "")).strip()
    min_os = str(info.get("LSMinimumSystemVersion", "")).strip()
    if not version or not build or not min_os:
        raise ValueError("Info.plist 必须包含 CFBundleShortVersionString、CFBundleVersion 与 LSMinimumSystemVersion")

    with open(notes_path, encoding="utf-8") as f:
        notes_markdown = f.read()
    if not notes_markdown.strip():
        raise ValueError(f"发布说明文件为空：{notes_path}")

    length = os.path.getsize(zip_path)
    feed_url = f"https://github.com/{repo_slug}/releases/latest/download/appcast.xml"
    download_url = f"https://github.com/{repo_slug}/releases/download/v{version}/TidyMac-{version}-macos.zip"
    full_notes_url = f"https://github.com/{repo_slug}/releases/tag/v{version}"

    xml_text = generate_appcast_xml(
        version=version,
        build=build,
        minimum_system_version=min_os,
        feed_url=feed_url,
        download_url=download_url,
        full_notes_url=full_notes_url,
        length=length,
        signature=signature.strip(),
        notes_markdown=notes_markdown,
        pub_date=pub_date,
    )
    os.makedirs(os.path.dirname(os.path.abspath(output_path)), exist_ok=True)
    with open(output_path, "w", encoding="utf-8") as f:
        f.write(xml_text)
    return xml_text


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description="生成并自检 Sparkle appcast.xml")
    parser.add_argument("--plist", required=True, help="构建产物的 Info.plist")
    parser.add_argument("--zip", required=True, dest="zip_path", help="最终发布的 zip 文件")
    parser.add_argument("--signature", required=True, help="sign_update 输出的 EdDSA 签名")
    parser.add_argument("--notes", required=True, help="发布说明 Markdown 文件路径")
    parser.add_argument("--repo-slug", required=True, help="GitHub 仓库名，例如 mammut001/tidy-mac")
    parser.add_argument("--output", required=True, help="输出 appcast.xml 路径")
    parser.add_argument("--pub-date", help="可选 RFC 2822 发布时间（便于测试）")
    args = parser.parse_args(argv)
    try:
        generate_from_artifacts(
            plist_path=args.plist,
            zip_path=args.zip_path,
            signature=args.signature,
            notes_path=args.notes,
            repo_slug=args.repo_slug,
            output_path=args.output,
            pub_date=args.pub_date,
        )
    except (OSError, ValueError, ET.ParseError) as exc:
        print(f"appcast generation failed: {exc}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
