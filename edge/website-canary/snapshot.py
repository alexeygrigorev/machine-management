#!/usr/bin/env python3
"""Build a small, read-only snapshot from anonymous public website GETs."""

from html import escape
from html.parser import HTMLParser
from pathlib import Path
from urllib.parse import urlsplit
from urllib.request import HTTPRedirectHandler, Request, build_opener

SITE = "https://datatalks.club"
DESTINATION = Path(__file__).parent / "snapshot"
MAX_BYTES = 2 * 1024 * 1024
SITEMAPS = ("/sitemap.xml", "/sitemaps/main.xml")
SOCIAL = "/podcast/s26e03-how-reliable-are-ai-agents-that-query-live-data/social/b388614601b27f59a7cc.png"
ASSETS = (
    "/favicon.ico",
    "/static/core/css/design-system.37c57cb2f8b8.css",
    "/static/core/illustrations/delivery/home-hero-768w.dd54987c6a02.webp",
    "/images/_w/96/203005800bca/authors/alexeygrigorev.jpg.webp",
    SOCIAL,
)
BLOCKED = {"script", "iframe", "form", "style", "object", "template", "textarea"}
VOID = {"area", "base", "br", "col", "embed", "hr", "img", "input", "link", "meta", "param", "source", "track", "wbr"}
ALLOWED = {
    "html", "head", "title", "body", "main", "header", "nav", "footer", "aside",
    "section", "article", "div", "span", "h1", "h2", "h3", "h4", "h5", "h6",
    "p", "a", "img", "picture", "ul", "ol", "li", "strong", "em", "small",
    "b", "i", "br", "hr", "figure", "figcaption", "details", "summary", "time",
    "dl", "dt", "dd", "blockquote", "pre", "code", "table", "thead", "tbody",
    "tr", "th", "td",
}
TEXT_ATTRIBUTES = {"class", "id", "lang", "alt", "title", "width", "height", "role"}


class NoRedirect(HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        return None


class SnapshotHTML(HTMLParser):
    def __init__(self):
        super().__init__()
        self.output = ["<!doctype html>"]
        self.blocked = []

    def handle_starttag(self, tag, attrs):
        if tag in BLOCKED:
            self.blocked.append(tag)
        if self.blocked or tag not in ALLOWED:
            return

        safe_attrs = []
        for name, value in attrs:
            if value is None:
                continue
            if name in TEXT_ATTRIBUTES:
                safe_attrs.append((name, value))
            if tag == "img" and name == "src" and value in ASSETS:
                safe_attrs.append((name, value))
            if tag == "a" and name == "href":
                link = urlsplit(value)
                if not link.netloc and not link.scheme and link.path in ("", "/", "/about", "/slack", "/sitemap.xml"):
                    safe_attrs.append((name, link.path or "#"))

        rendered = "".join(f' {name}="{escape(value, quote=True)}"' for name, value in safe_attrs)
        self.output.append(f"<{tag}{rendered}>")
        if tag == "head":
            self.output.extend([
                '<meta charset="utf-8">',
                '<meta name="viewport" content="width=device-width, initial-scale=1">',
                f'<link rel="stylesheet" href="{ASSETS[1]}">',
            ])
        if tag == "body":
            self.output.append('<p role="status">Read-only DataTalks.Club edge canary</p>')

    def handle_endtag(self, tag):
        if self.blocked:
            if tag == self.blocked[-1]:
                self.blocked.pop()
            return
        if tag in ALLOWED and tag not in VOID:
            self.output.append(f"</{tag}>")

    def handle_data(self, data):
        if not self.blocked:
            self.output.append(escape(data))


def download(opener, path, expected_types):
    with opener.open(Request(SITE + path, headers={"Accept-Encoding": "identity"}), timeout=12) as response:
        if response.status != 200 or response.headers.get_content_type() not in expected_types:
            raise ValueError(f"{path}: unexpected response status or media type")
        body = response.read(MAX_BYTES + 1)
        if len(body) > MAX_BYTES:
            raise ValueError(f"{path}: snapshot exceeds the size limit")
        return body


def main():
    opener = build_opener(NoRedirect())
    files = {}
    for route, filename in (("/", "index.html"), ("/about", "about.html"), ("/slack", "slack.html")):
        parser = SnapshotHTML()
        parser.feed(download(opener, route, {"text/html"}).decode("utf-8"))
        parser.close()
        files[filename] = "".join(parser.output).encode()

    for path in SITEMAPS:
        files[path.lstrip("/")] = download(opener, path, {"application/xml", "text/xml"})
    for path in ASSETS:
        files[path.lstrip("/")] = download(
            opener, path, {"image/x-icon", "image/vnd.microsoft.icon", "text/css", "image/webp", "image/png"}
        )

    for relative_path, body in files.items():
        target = DESTINATION / relative_path
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_bytes(body)
    print(f"Captured {len(files)} anonymous resources")


if __name__ == "__main__":
    main()
