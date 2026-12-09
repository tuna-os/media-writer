#!/usr/bin/env python3
"""Make rpmdb.sqlite and rpmdb.sqlite-wal for rpmdb_sqlite's tests.

The table has rpm's schema and rpm's header layout. Small pages give the
table interior pages and send the large headers into overflow pages. The
write-ahead log holds one committed package and frames of a transaction
that never committed. Run: python3 make-fixture.py <output directory>
"""
import os
import shutil
import sqlite3
import struct
import sys
import tempfile


def header(name, dirs, files):
    data = bytearray(16)  # rpm's region trailer sits first
    index = [(63, 7, 0, 16)]

    def strings(tag, kind, items):
        index.append((tag, kind, len(data), len(items)))
        for s in items:
            data.extend(s.encode() + b"\0")

    strings(1000, 6, [name])
    strings(1118, 8, dirs)
    strings(1117, 8, [base for _, base in files])
    while len(data) % 4:
        data.append(0)
    index.append((1116, 4, len(data), len(files)))
    for i, _ in files:
        data.extend(struct.pack(">I", i))
    blob = struct.pack(">II", len(index), len(data))
    for entry in index:
        blob += struct.pack(">IIII", *entry)
    return blob + bytes(data)


def package(i):
    count = 299 if i == 119 else i % 12
    return header(f"package-{i:04d}", [f"/usr/share/package-{i:04d}/"],
                  [(0, f"file-{j:04d}") for j in range(count)])


def main(out):
    work = tempfile.mkdtemp()
    db = os.path.join(work, "rpmdb.sqlite")
    conn = sqlite3.connect(db, isolation_level=None)
    conn.execute("PRAGMA page_size=1024")
    conn.execute("PRAGMA journal_mode=WAL")
    conn.execute("PRAGMA wal_autocheckpoint=0")
    conn.execute("CREATE TABLE 'Packages' (hnum INTEGER PRIMARY KEY AUTOINCREMENT,blob BLOB NOT NULL)")
    conn.execute("CREATE TABLE 'Name' (key 'TEXT' NOT NULL, hnum INTEGER NOT NULL, idx INTEGER NOT NULL)")
    conn.execute("BEGIN")
    for i in range(120):
        conn.execute("INSERT INTO Packages (blob) VALUES (?)", (package(i),))
    conn.execute("INSERT INTO Packages (blob) VALUES (?)", (header(
        "cowsay", ["/usr/bin/", "/usr/share/cowsay/cows/"], [(0, "cowsay"), (1, "default.cow")]),))
    conn.execute("COMMIT")
    conn.execute("PRAGMA wal_checkpoint(TRUNCATE)")
    conn.execute("INSERT INTO Packages (blob) VALUES (?)", (header("only-in-the-wal", ["/usr/bin/"], [(0, "wal")]),))
    conn.execute("PRAGMA cache_size=1")
    conn.execute("BEGIN")
    for i in range(40):
        conn.execute("INSERT INTO Packages (blob) VALUES (?)", (header(
            "uncommitted", ["/usr/share/uncommitted/"], [(0, f"f-{j:04d}") for j in range(60)]),))
    os.makedirs(out, exist_ok=True)
    for name in ("rpmdb.sqlite", "rpmdb.sqlite-wal"):
        shutil.copy(os.path.join(work, name), os.path.join(out, name))
    conn.execute("ROLLBACK")
    conn.close()
    shutil.rmtree(work)


if __name__ == "__main__":
    main(sys.argv[1])
