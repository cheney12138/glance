#!/usr/bin/env python3
"""
Glance Sparkle 2 appcast.xml 生成器与 Markdown 更新日志渲染器（纯标准库，零外部依赖）。

特性：
1. 按优先级解析更新日志：--notes > --notes-file > CHANGELOG.md 对应版本节；
2. 将常用 Markdown（标题、段落、嵌套列表、粗体、斜体、行内代码、链接与裸 https 链接）
   渲染为适配 Sparkle 2 WKWebView 深浅色外观的语义 HTML；
3. 自动清洗本地 file:// 或相对开发路径，防止私有路径泄漏到公开 appcast.xml；
4. 支持 --patch-appcast 原位为既有 appcast.xml 补写 <description>（完整保留既有版本号、
   pubDate、DMG URL 与 EdDSA 签名）；
5. 写出前用 xml.etree.ElementTree 严格自检 RSS 2.0 XML 合法性。
"""

from __future__ import annotations

import argparse
import datetime
import html
import os
import re
import sys
import xml.etree.ElementTree as ET
from typing import List, Optional, Tuple


SPARKLE_NS = "http://www.andymatuschak.org/xml-namespaces/sparkle"

SPARKLE_CSS = """<style>
  :root { color-scheme: light dark; }
  body { font-family: -apple-system, BlinkMacSystemFont, "SF Pro Text", sans-serif; font-size: 13px; line-height: 1.58; margin: 12px 16px; }
  h2 { font-size: 15px; font-weight: 600; margin: 14px 0 6px; }
  h3 { font-size: 13.5px; font-weight: 600; margin: 12px 0 5px; }
  h4 { font-size: 13px; font-weight: 600; margin: 10px 0 4px; }
  h2:first-child, h3:first-child, h4:first-child, p:first-child, ul:first-child, ol:first-child { margin-top: 0; }
  p { margin: 0 0 8px; }
  ul, ol { margin: 4px 0 10px; padding-left: 18px; }
  ul ul, ol ul, ul ol, ol ol { margin: 3px 0 4px; }
  li { margin: 3px 0; }
  a { color: -apple-system-blue; text-decoration: none; }
  a:hover { text-decoration: underline; }
  code { font-family: ui-monospace, "SF Mono", Menlo, monospace; font-size: 12px; padding: 1px 4px; border-radius: 4px; background: rgba(128, 128, 128, 0.16); }
</style>"""


def extract_changelog_section(changelog_text: str, version: str) -> Tuple[Optional[str], Optional[str]]:
    """
    从 CHANGELOG.md 提取指定版本（如 1.3.1.3）的段落。
    返回 (subtitle, markdown_body)；未命中返回 (None, None)。
    """
    escaped = re.escape(version.lstrip("vV"))
    heading_re = re.compile(
        rf"^##\s+\[?v?{escaped}\]?(?:\s|$|—|–|-|:|（|\()",
        re.IGNORECASE,
    )
    next_version_re = re.compile(r"^##\s+")

    lines = changelog_text.splitlines()
    start_idx: Optional[int] = None
    heading_line = ""
    for i, line in enumerate(lines):
        if heading_re.match(line.strip()):
            start_idx = i
            heading_line = line.strip()
            break

    if start_idx is None:
        return None, None

    subtitle: Optional[str] = None
    sub_match = re.search(r"[（(]([^）)]+)[）)]\s*$", heading_line)
    if sub_match:
        candidate = sub_match.group(1).strip()
        if candidate:
            subtitle = candidate

    body_lines: List[str] = []
    for line in lines[start_idx + 1 :]:
        if next_version_re.match(line.strip()):
            break
        body_lines.append(line)

    while body_lines and (not body_lines[0].strip() or re.match(r"^-{3,}\s*$", body_lines[0].strip())):
        body_lines.pop(0)
    while body_lines and (not body_lines[-1].strip() or re.match(r"^-{3,}\s*$", body_lines[-1].strip())):
        body_lines.pop()

    body = "\n".join(body_lines).strip()
    if not body and not subtitle:
        return None, None
    return subtitle, body


def render_inline_markdown(text: str) -> str:
    """渲染行内 Markdown：code / 链接（清洗 file://） / 裸公网 URL / bold / italic。"""
    tokens: List[str] = []

    def stash(fragment: str) -> str:
        idx = len(tokens)
        tokens.append(fragment)
        return f"\x00TOK{idx}\x00"

    # 1. 反引号行内代码
    def repl_code(m: re.Match[str]) -> str:
        return stash(f"<code>{html.escape(m.group(1))}</code>")

    work = re.sub(r"`([^`]+)`", repl_code, text)

    # 2. Markdown 链接 [label](url)：仅保留公网 http(s)/mailto 链接，清洗本地 file:// 或开发相对路径
    def repl_link(m: re.Match[str]) -> str:
        label = m.group(1).strip()
        href = m.group(2).strip()
        escaped_label = html.escape(label)
        if href.startswith(("https://", "http://", "mailto:")):
            escaped_href = html.escape(href, quote=True)
            return stash(f'<a href="{escaped_href}">{escaped_label}</a>')
        return stash(f"<code>{escaped_label}</code>")

    work = re.sub(r"\[([^\]]+)\]\(([^)]+)\)", repl_link, work)

    # 3. 裸公网 URL（如 Full Changelog: https://github.com/.../compare/...）
    def repl_bare_url(m: re.Match[str]) -> str:
        raw_url = m.group(0)
        trimmed = raw_url.rstrip(".,;:!?）)")
        suffix = raw_url[len(trimmed) :]
        escaped_href = html.escape(trimmed, quote=True)
        escaped_text = html.escape(trimmed)
        return stash(f'<a href="{escaped_href}">{escaped_text}</a>') + suffix

    work = re.sub(r"https?://[^\s<>\"']+", repl_bare_url, work)

    # 4. 其余正文做 HTML 转义
    work = html.escape(work)

    # 5. 粗体与斜体
    work = re.sub(r"\*\*([^*]+)\*\*", r"<strong>\1</strong>", work)
    work = re.sub(r"(?<!\*)\*([^*]+)\*(?!\*)", r"<em>\1</em>", work)

    # 6. 还原占位符
    for idx, fragment in enumerate(tokens):
        work = work.replace(f"\x00TOK{idx}\x00", fragment)

    return work


def markdown_to_sparkle_html(markdown_body: str, subtitle: Optional[str] = None) -> str:
    """将 Markdown 更新日志转换为 Sparkle 2 原生深浅色自适应 HTML 片段。"""
    lines = markdown_body.splitlines()
    out: List[str] = [SPARKLE_CSS]

    first_non_empty = next((ln.strip() for ln in lines if ln.strip()), "")
    if subtitle and (not first_non_empty or first_non_empty.startswith("#")):
        out.append(f"<p>{render_inline_markdown(subtitle)}</p>")

    list_stack: List[Tuple[int, str]] = []  # (indent, "ul" | "ol")
    open_li_stack: List[bool] = []
    paragraph_buf: List[str] = []
    saw_blank_line = False

    def flush_paragraph() -> None:
        if paragraph_buf:
            joined = " ".join(s.strip() for s in paragraph_buf if s.strip())
            if joined:
                out.append(f"<p>{render_inline_markdown(joined)}</p>")
            paragraph_buf.clear()

    def close_top_list() -> None:
        if open_li_stack and open_li_stack[-1]:
            out.append("</li>")
            open_li_stack[-1] = False
        _, tag = list_stack.pop()
        open_li_stack.pop()
        out.append(f"</{tag}>")

    def close_all_lists() -> None:
        while list_stack:
            close_top_list()

    bullet_re = re.compile(r"^(\s*)[-*+]\s+(.+)$")
    ordered_re = re.compile(r"^(\s*)\d+\.\s+(.+)$")
    heading_re = re.compile(r"^(#{2,4})\s+(.+)$")

    for raw in lines:
        stripped = raw.strip()
        if not stripped:
            flush_paragraph()
            saw_blank_line = True
            continue

        if re.match(r"^-{3,}\s*$", stripped) or re.match(r"^\*{3,}\s*$", stripped):
            flush_paragraph()
            close_all_lists()
            saw_blank_line = False
            continue

        hm = heading_re.match(stripped)
        if hm:
            flush_paragraph()
            close_all_lists()
            saw_blank_line = False
            level = min(4, max(2, len(hm.group(1))))
            out.append(f"<h{level}>{render_inline_markdown(hm.group(2).strip())}</h{level}>")
            continue

        bm = bullet_re.match(raw)
        om = ordered_re.match(raw) if not bm else None
        if bm or om:
            flush_paragraph()
            saw_blank_line = False
            match = bm or om
            assert match is not None
            indent = len(match.group(1).expandtabs(2))
            content = match.group(2).strip()
            tag = "ul" if bm else "ol"

            if not list_stack:
                out.append(f"<{tag}>")
                list_stack.append((indent, tag))
                open_li_stack.append(False)
            elif indent > list_stack[-1][0]:
                out.append(f"<{tag}>")
                list_stack.append((indent, tag))
                open_li_stack.append(False)
            else:
                while len(list_stack) > 1 and indent < list_stack[-1][0]:
                    close_top_list()
                if list_stack[-1][1] != tag:
                    close_top_list()
                    out.append(f"<{tag}>")
                    list_stack.append((indent, tag))
                    open_li_stack.append(False)
                elif open_li_stack[-1]:
                    out.append("</li>")
                    open_li_stack[-1] = False

            out.append(f"<li>{render_inline_markdown(content)}")
            open_li_stack[-1] = True
            continue

        if list_stack and open_li_stack[-1] and not saw_blank_line:
            out[-1] = out[-1] + " " + render_inline_markdown(stripped)
        else:
            close_all_lists()
            paragraph_buf.append(stripped)
        saw_blank_line = False

    flush_paragraph()
    close_all_lists()
    return "\n".join(out)


def resolve_release_notes(
    version: str,
    notes_inline: Optional[str] = None,
    notes_file: Optional[str] = None,
    changelog_path: Optional[str] = None,
) -> Tuple[Optional[str], Optional[str]]:
    """
    解析更新日志，返回 (html_fragment, source_label)。
    优先级：--notes > --notes-file > CHANGELOG.md 对应版本节。
    """
    if notes_inline and notes_inline.strip():
        return markdown_to_sparkle_html(notes_inline.strip()), "inline"

    if notes_file:
        with open(notes_file, "r", encoding="utf-8") as fh:
            raw = fh.read().strip()
        if raw:
            return markdown_to_sparkle_html(raw), notes_file
        return None, None

    if changelog_path and os.path.isfile(changelog_path):
        with open(changelog_path, "r", encoding="utf-8") as fh:
            changelog_text = fh.read()
        subtitle, body = extract_changelog_section(changelog_text, version)
        if body or subtitle:
            return (
                markdown_to_sparkle_html(body or "", subtitle=subtitle),
                f"{os.path.basename(changelog_path)} ({version})",
            )

    return None, None


def safe_cdata(content: str) -> str:
    return content.replace("]]>", "]]]]><![CDATA[>")


def build_appcast_xml(
    version: str,
    build: str,
    min_sys: str,
    enclosure_url: str,
    sig_attrs: str,
    app_name: str,
    notes_html: Optional[str] = None,
    pub_date: Optional[str] = None,
    enclosure_type: str = "application/octet-stream",
) -> str:
    pub = pub_date or datetime.datetime.now(datetime.timezone.utc).strftime(
        "%a, %d %b %Y %H:%M:%S +0000"
    )

    desc_block = ""
    if notes_html and notes_html.strip():
        desc_block = f"\n      <description><![CDATA[\n{safe_cdata(notes_html.strip())}\n      ]]></description>"

    xml_text = f"""<?xml version="1.0" standalone="yes"?>
<rss xmlns:sparkle="{SPARKLE_NS}" version="2.0">
  <channel>
    <title>{html.escape(app_name)}</title>
    <item>
      <title>{html.escape(version)}</title>
      <pubDate>{html.escape(pub)}</pubDate>
      <sparkle:version>{html.escape(build)}</sparkle:version>
      <sparkle:shortVersionString>{html.escape(version)}</sparkle:shortVersionString>
      <sparkle:minimumSystemVersion>{html.escape(min_sys)}</sparkle:minimumSystemVersion>{desc_block}
      <enclosure url="{html.escape(enclosure_url, quote=True)}" {sig_attrs.strip()} type="{html.escape(enclosure_type, quote=True)}"/>
    </item>
  </channel>
</rss>
"""
    ET.fromstring(xml_text)
    return xml_text


def extract_existing_item_fields(appcast_xml_text: str) -> dict:
    """从既有 appcast.xml 提取首条 <item> 的全部关键字段，确保原位补 description 不改动任何签名或版本。"""
    root = ET.fromstring(appcast_xml_text)
    channel = root.find("channel")
    if channel is None:
        raise ValueError("appcast.xml 缺少 <channel>")
    item = channel.find("item")
    if item is None:
        raise ValueError("appcast.xml 缺少 <item>")
    enclosure = item.find("enclosure")
    if enclosure is None:
        raise ValueError("appcast.xml 缺少 <enclosure>")

    def text_of(tag: str) -> str:
        el = item.find(tag)
        return (el.text or "").strip() if el is not None else ""

    ns = f"{{{SPARKLE_NS}}}"
    ed_sig = enclosure.attrib.get(f"{ns}edSignature", "")
    length = enclosure.attrib.get("length", "")
    url = enclosure.attrib.get("url", "")
    enc_type = enclosure.attrib.get("type", "application/octet-stream")
    if not url or not ed_sig or not length:
        raise ValueError("既有 appcast.xml 的 <enclosure> 缺少 url / sparkle:edSignature / length")

    sig_attrs = f'sparkle:edSignature="{html.escape(ed_sig, quote=True)}" length="{html.escape(length, quote=True)}"'
    title_el = channel.find("title")
    app_name = (title_el.text or "Glance").strip() if title_el is not None else "Glance"
    short_ver = text_of(f"{ns}shortVersionString") or text_of("title")

    return {
        "app_name": app_name,
        "version": short_ver,
        "build": text_of(f"{ns}version"),
        "min_sys": text_of(f"{ns}minimumSystemVersion") or "14.0",
        "pub_date": text_of("pubDate") or None,
        "enclosure_url": url,
        "sig_attrs": sig_attrs,
        "enclosure_type": enc_type,
    }


def main(argv: Optional[List[str]] = None) -> int:
    parser = argparse.ArgumentParser(
        description="Generate or patch Sparkle appcast.xml with Markdown release notes."
    )
    parser.add_argument("--patch-appcast", default="", help="原位读取既有 appcast.xml 并补写 <description>")
    parser.add_argument("--version", default="")
    parser.add_argument("--build", default="")
    parser.add_argument("--min-sys", default="14.0")
    parser.add_argument("--tag", default="")
    parser.add_argument("--dmg", default="")
    parser.add_argument("--sig", default="")
    parser.add_argument("--repo", default="cheney12138/glance")
    parser.add_argument("--app", default="Glance")
    parser.add_argument("--pub-date", default="")
    parser.add_argument("--out", required=True, help="输出 appcast.xml 路径")
    parser.add_argument("--changelog", default="CHANGELOG.md")
    parser.add_argument("--notes-file", default="")
    parser.add_argument("--notes", default="")
    parser.add_argument("--require-notes", action="store_true", help="未找到更新日志时报错退出")
    args = parser.parse_args(argv)

    if args.patch_appcast:
        with open(args.patch_appcast, "r", encoding="utf-8") as fh:
            fields = extract_existing_item_fields(fh.read())
        version = args.version or fields["version"]
        build = args.build or fields["build"]
        min_sys = fields["min_sys"]
        enclosure_url = fields["enclosure_url"]
        sig_attrs = fields["sig_attrs"]
        app_name = fields["app_name"]
        pub_date = args.pub_date or fields["pub_date"]
        enclosure_type = fields["enclosure_type"]
    else:
        for req_name, req_val in [
            ("--version", args.version),
            ("--build", args.build),
            ("--tag", args.tag),
            ("--dmg", args.dmg),
            ("--sig", args.sig),
        ]:
            if not req_val:
                parser.error(f"非 --patch-appcast 模式必须传入 {req_name}")
        version = args.version
        build = args.build
        min_sys = args.min_sys
        enclosure_url = (
            f"https://github.com/{args.repo}/releases/download/{args.tag}/{os.path.basename(args.dmg)}"
        )
        sig_attrs = args.sig
        app_name = args.app
        pub_date = args.pub_date or None
        enclosure_type = "application/octet-stream"

    notes_html, source = resolve_release_notes(
        version=version,
        notes_inline=args.notes or None,
        notes_file=args.notes_file or None,
        changelog_path=args.changelog or None,
    )

    if args.require_notes and not notes_html:
        print(
            f"✗ 未找到 {version} 的更新日志（Sparkle 弹窗将缺少 <description>）。\n"
            f"  请在 CHANGELOG.md 补充 `## [v{version}]` 节，或传 `--notes` / `--notes-file`，"
            f"或显式加 `--allow-empty-notes` 放行。",
            file=sys.stderr,
        )
        return 1

    xml_text = build_appcast_xml(
        version=version,
        build=build,
        min_sys=min_sys,
        enclosure_url=enclosure_url,
        sig_attrs=sig_attrs,
        app_name=app_name,
        notes_html=notes_html,
        pub_date=pub_date,
        enclosure_type=enclosure_type,
    )

    out_path = os.path.expanduser(args.out)
    out_dir = os.path.dirname(out_path)
    if out_dir:
        os.makedirs(out_dir, exist_ok=True)
    with open(out_path, "w", encoding="utf-8") as fh:
        fh.write(xml_text)

    print(f"   appcast:{out_path}")
    print(f"   下载链接:{enclosure_url}")
    print(f"   签名长度 {len(sig_attrs.strip())} 字符(含 edSignature 与 length)")
    if source:
        print(f"   更新日志:已嵌入 <description>（来源：{source}）")
    else:
        print(f"   更新日志:未嵌入（已显式允许空日志）")
    return 0


if __name__ == "__main__":
    sys.exit(main())
