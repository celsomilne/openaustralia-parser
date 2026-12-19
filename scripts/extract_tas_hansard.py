#!/usr/bin/env python3
"""Fetch Tasmania Hansard from Parliament's public index for selected sitting dates.

Run manually. Keep raw documents and text outside the repository. Results include
candidates for review because a debate can mention a different sitting day.
"""
import argparse
import csv
from datetime import date
from xml.etree import ElementTree
from zipfile import ZipFile, BadZipFile
from html.parser import HTMLParser
import re
import shutil
import sys
from hashlib import sha256
from urllib.error import URLError
from pathlib import Path
import subprocess
import tempfile
import time
from urllib.parse import quote, unquote, urljoin, urlsplit
from urllib.request import urlopen

HOST = "search.parliament.tas.gov.au"
BASE = "https://" + HOST


class Documents(HTMLParser):
    def __init__(self):
        super().__init__()
        self.links = []
        self.next_page = None

    def handle_starttag(self, tag, attrs):
        href = dict(attrs).get("href") or ""
        if tag == "a" and dict(attrs).get("id") == "isys_var_nextbatch":
            target = urljoin(BASE, href)
            if target.startswith(BASE + "/search/isysquery/") and target.endswith("/list/"):
                self.next_page = target
        if tag == "a" and "/doc/" in href and href.lower().endswith((".pdf", ".docx")):
            link = urljoin(BASE, href)
            if link.startswith(BASE + "/") and link not in self.links:
                self.links.append(link)


def query(day):
    year = day if isinstance(day, int) else day.year
    database = "HistoricalHansard" if year < 1992 else "Hansard"
    phrase = str(day) if isinstance(day, int) else f"{day:%A} {day.day} {day:%B %Y}"
    return (BASE + "/Search/search/search?IW_FIELD_ADVANCE_PHRASE=" + quote(phrase)
            + "&IW_DATABASE=" + database + "&IW_SORT=-9")


def fetch(url):
    time.sleep(1)
    with urlopen(url, timeout=90) as response:
        return response.read()


def extract(pdf, force_ocr):
    text = pdf.with_suffix(".txt")
    if not force_ocr:
        subprocess.run(["pdftotext", "-layout", str(pdf), str(text)], check=True)
        if len(text.read_text().strip()) > 120:
            return "text"
    with tempfile.TemporaryDirectory() as tmp:
        subprocess.run(["pdftoppm", "-gray", "-r", "300", str(pdf), tmp + "/page"], check=True)
        pages = []
        for page in sorted(Path(tmp).glob("page-*.pgm")):
            pages.append(subprocess.check_output(["tesseract", str(page), "stdout", "-l", "eng"]))
        if not pages:
            raise ValueError("no pages to OCR")
        text.write_bytes(b"\f".join(pages))
        return "ocr"


def candidates(day):
    year = day if isinstance(day, int) else day.year
    if year < 1979 or year > date.today().year:
        raise ValueError("use --pdf for material outside the Hansard index")
    search = page = query(day)
    filtered = False
    visited = set()
    seen = set()
    while page:
        if page in visited:
            raise ValueError("repeated results page")
        visited.add(page)
        result = Documents()
        result.feed(fetch(page).decode("utf-8", errors="replace"))
        if page == search and isinstance(day, int) and year >= 1992 and result.next_page:
            filtered = True
            # Apply Parliament's date-bar filter before fetching hundreds of
            # pages containing incidental references to the same year.
            root = result.next_page.rsplit("/", 3)[0]
            page = f"{root}/{year}%2001%2001-{year}%2012%2031/filter/date/"
            continue
        for link in result.links:
            name = unquote(urlsplit(link).path.split("/")[-1])
            if isinstance(day, int):
                if not filtered and str(year) not in name:
                    continue
            elif year < 1992 and day.strftime("%Y%m%d") not in name:
                continue
            # Two chambers can both have a SPEECH97.pdf in one search.
            key = link if filtered else name
            if key not in seen:
                seen.add(key)
                yield search, link
        page = result.next_page
        if page and isinstance(day, int):
            batch = re.search(r"/(\d+)-\d+/list/$", page)
            if batch:
                start = int(batch[1])
                page = page[:batch.start()] + f"/{start}-{start + 99}/list/"


def word_text(document):
    ns = "{http://schemas.openxmlformats.org/wordprocessingml/2006/main}"
    with ZipFile(document) as archive:
        member = archive.getinfo("word/document.xml")
        if member.file_size > 100_000_000:
            raise ValueError("oversized Word document")
        root = ElementTree.fromstring(archive.read(member))
    # Some parliamentary Word exports use Strict Open XML.
    strict = "{http://purl.oclc.org/ooxml/wordprocessingml/main}"
    if root.tag == strict + "document":
        ns = strict
    return "\n".join("".join(t.text or "" for t in paragraph.iter(ns + "t"))
                     for paragraph in root.iter(ns + "p"))


def collect(source, directory, force_ocr):
    parts = urlsplit(source)
    if parts.scheme:
        if parts.scheme != "https" or parts.netloc not in (HOST, "www.parliament.tas.gov.au"):
            raise ValueError("expected a local PDF or a Parliament HTTPS link")
    name = unquote(parts.path.split("/")[-1])
    is_word = name.lower().endswith(".docx")
    if not is_word and not name.lower().endswith(".pdf"):
        raise ValueError("expected a PDF or DOCX")
    filename = re.sub(r"[^a-zA-Z0-9_.-]", "_", name)
    if not parts.scheme:
        filename = sha256(str(Path(source).resolve()).encode()).hexdigest()[:12] + "_" + filename
    directory.mkdir(parents=True, exist_ok=True)
    pdf = directory / filename
    if not parts.scheme:
        shutil.copyfile(source, pdf)
    elif not pdf.exists():
        data = fetch(source)
        if not data.startswith(b"PK" if is_word else b"%PDF"):
            raise ValueError("wrong download format")
        temporary = pdf.with_suffix(".part")
        temporary.write_bytes(data)
        temporary.replace(pdf)
    if is_word:
        text = word_text(pdf)
        if not text.strip():
            raise ValueError("no text in Word document")
        pdf.with_suffix(".docx.txt").write_text(text, encoding="utf-8")
        return pdf, "docx"
    method = extract(pdf, force_ocr)
    if not pdf.with_suffix(".txt").read_text().strip():
        raise ValueError("no text extracted")
    return pdf, method


def destinations(urls, directory):
    """Separate identically named catalogue results, including on case-insensitive disks."""
    used = {}
    for search, link in urls:
        name = unquote(urlsplit(link).path.split("/")[-1])
        key = re.sub(r"[^a-zA-Z0-9_.-]", "_", name).casefold()
        number = used.get(key, 0) + 1
        used[key] = number
        target = directory if number == 1 else directory / f"duplicate-{number}"
        yield search, link, target


def run(args):
    args.destination.mkdir(parents=True, exist_ok=True)
    failures = 0
    with (args.destination / "sources.csv").open("a", newline="") as output:
        writer = csv.writer(output)
        if not output.tell():
            writer.writerow(["request", "document", "method", "search", "source", "error"])
        for item in args.days + args.year + args.pdf:
            try:
                urls = list(candidates(item)) if isinstance(item, (date, int)) else [("", item)]
                if not urls:
                    raise ValueError("no matching document links in the search results")
            except (ValueError, OSError, URLError) as error:
                print(item, error, file=sys.stderr)
                writer.writerow([item, "", "", query(item), "", str(error)])
                failures += 1
                continue
            folder = args.destination / (str(item) if isinstance(item, (date, int)) else "papers")
            for search, link, directory in destinations(urls, folder):
                try:
                    pdf, method = collect(link, directory, args.ocr)
                    writer.writerow([item, pdf, method, search, link, ""])
                    print(pdf, method)
                except (ValueError, OSError, URLError, subprocess.CalledProcessError, BadZipFile, KeyError, ElementTree.ParseError) as error:
                    writer.writerow([item, "", "", search, link, str(error)])
                    print(link, error, file=sys.stderr)
                    failures += 1
                output.flush()
    return int(failures > 0)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("destination", type=Path)
    parser.add_argument("days", nargs="*", type=date.fromisoformat)
    parser.add_argument("--year", action="append", type=int, default=[], help="search all result pages for a year")
    parser.add_argument("--pdf", action="append", default=[], help="local PDF or Parliament HTTPS PDF")
    parser.add_argument("--ocr", action="store_true", help="OCR even when a text layer exists")
    args = parser.parse_args()
    if not args.days and not args.pdf and not args.year:
        parser.error("supply a sitting date, --year or --pdf")
    sys.exit(run(args))
