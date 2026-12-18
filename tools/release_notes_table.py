#!/usr/bin/env python3
"""Extract the vGPU release compatibility table from an NVIDIA release-notes HTML page.

Output: one line per release: branch|manager|windows|linux
Only tables that contain both the manager and Linux/Windows version headers are used.
"""
import sys
from html.parser import HTMLParser


class TableParser(HTMLParser):
    def __init__(self):
        super().__init__(convert_charrefs=True)
        self.tables = []
        self._table = None
        self._row = None
        self._cell = None

    def handle_starttag(self, tag, attrs):
        if tag == "table":
            self._table = []
        elif tag == "tr" and self._table is not None:
            self._row = []
        elif tag in ("td", "th") and self._row is not None:
            self._cell = []

    def handle_endtag(self, tag):
        if tag in ("td", "th") and self._cell is not None:
            self._row.append(" ".join("".join(self._cell).split()))
            self._cell = None
        elif tag == "tr" and self._row is not None:
            if self._row:
                self._table.append(self._row)
            self._row = None
        elif tag == "table" and self._table is not None:
            self.tables.append(self._table)
            self._table = None

    def handle_data(self, data):
        if self._cell is not None:
            self._cell.append(data)


def main():
    if len(sys.argv) != 2:
        print("usage: release_notes_table.py <release-notes.html>", file=sys.stderr)
        return 2
    with open(sys.argv[1], encoding="utf-8", errors="replace") as fh:
        parser = TableParser()
        parser.feed(fh.read())
    for table in parser.tables:
        header = table[0]
        if len(header) < 4:
            continue
        joined = " ".join(header).lower()
        if "virtual gpu manager version" not in joined:
            continue
        if "windows driver version" not in joined or "linux driver version" not in joined:
            continue
        for row in table[1:]:
            if len(row) < 4 or not row[0].replace(".", "", 1).isdigit():
                continue
            if row[0].count(".") != 1:
                continue
            print("|".join((row[0], row[1], row[2], row[3])))
    return 0


if __name__ == "__main__":
    sys.exit(main())
