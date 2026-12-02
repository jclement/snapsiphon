#!/usr/bin/env python3
"""Checks the exported restore script's own handling of bad downloads,
unreadable history and clashing file names.

    scripts/check-restore-script.py FIXTURES      (uses a restore.py the tests saved)
    scripts/check-restore-script.py --script FILE

check-restore.py runs the script on buckets the app wrote, but replaces its
downloads, so it can't see what happens when a connection drops. This builds
small repositories of its own (with the `age` CLI) and serves files from a
local HTTP server on 127.0.0.1 where a test needs a real connection. Nothing
leaves this machine. Needs `age` and `age-keygen`.
"""
import argparse
import contextlib
import hashlib
import http.server
import io
import json
import pathlib
import shutil
import sqlite3
import subprocess
import sys
import tempfile
import threading
import types
import urllib.error
import urllib.request

SALTED = "sharded2"


def load(path):
    script = {"__name__": "restore_script"}
    exec(compile(path.read_text(), str(path), "exec"), script)
    script["configure"] = lambda: None
    script["time"] = types.SimpleNamespace(sleep=lambda _: None)   # no waiting between retries
    return script


class Keys:
    def __init__(self, work):
        out = subprocess.run(["age-keygen"], capture_output=True, text=True, check=True).stdout
        self.secret = next(line for line in out.splitlines() if line.startswith("AGE-SECRET-KEY-"))
        self.recipient = subprocess.run(["age-keygen", "-y"], input=self.secret + "\n",
                                        capture_output=True, text=True, check=True).stdout.strip()
        self.work = work

    def encrypt(self, data):
        return subprocess.run(["age", "-r", self.recipient], input=data,
                              capture_output=True, check=True).stdout


class Bucket:
    """A repository in a folder: checkpoints, journals and blobs, as the app
    writes them."""

    def __init__(self, root, keys, prefix="p"):
        self.root, self.keys, self.prefix = root, keys, prefix
        self.hashes = {}   # key -> sha256 of the stored file

    def put(self, key, data):
        path = self.root / self.prefix / key
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(data)
        self.hashes[key] = hashlib.sha256(data).hexdigest()

    def photo(self, name, content):
        """Store a blob. Returns its row for a checkpoint or journal."""
        plain = hashlib.sha256(content).hexdigest()
        uuid = hashlib.sha256(b"salt" + plain.encode()).hexdigest()
        self.put(f"objects/{uuid[:2]}/{uuid}", self.keys.encrypt(content))
        return {"uuid": uuid, "filename": name, "plaintextHash": plain}

    def checkpoint(self, gen, rows, broken=False):
        """rows: {localIdentifier: (row, state)}"""
        with tempfile.TemporaryDirectory() as t:
            db = pathlib.Path(t) / "c.sqlite"
            con = sqlite3.connect(db)
            con.execute("CREATE TABLE assets (localIdentifier TEXT PRIMARY KEY, uuid TEXT, state TEXT, "
                        "filename TEXT, plaintextHash TEXT)")
            con.execute("CREATE TABLE meta (key TEXT PRIMARY KEY, value TEXT)")
            con.execute("INSERT INTO meta VALUES ('repo.layout', ?)", (SALTED,))
            for lid, (row, state) in rows.items():
                con.execute("INSERT INTO assets VALUES (?,?,?,?,?)",
                            (lid, row["uuid"], state, row["filename"], row["plaintextHash"]))
            con.commit()
            con.close()
            data = b"not an age file" if broken else self.keys.encrypt(db.read_bytes())
        key = f"checkpoints/{gen:06d}/checkpoint.age"
        self.put(key, data)
        return self.hashes[key]

    def journal(self, gen, seq, prev_hash, entries, broken=False):
        body = json.dumps({"format": 1, "generation": gen, "seq": seq, "prevHash": prev_hash,
                           "device": "test", "instance": "test", "createdAt": "2026-01-01T00:00:00Z",
                           "entries": entries}).encode()
        key = f"checkpoints/{gen:06d}/journal{seq:06d}.age"
        self.put(key, b"not an age file" if broken else self.keys.encrypt(body))
        return self.hashes[key]

    def files(self):
        base = self.root / self.prefix
        return sorted(str(p.relative_to(base)) for p in base.rglob("*") if p.is_file())


def entry(op, lid, row):
    return {"op": op, "uuid": row["uuid"], "localIdentifier": lid, "filename": row["filename"],
            "plaintextHash": row["plaintextHash"], "at": "2026-01-01T00:00:00Z"}


def run(script_path, bucket, out, flags=(), fail_download=None):
    """Run the script's main() on a bucket. Returns (exit code, output)."""
    script = load(script_path)
    script["PREFIX"] = bucket.prefix
    script["AGE_SECRET"] = bucket.keys.secret
    base = bucket.root / bucket.prefix
    script["list_keys"] = lambda prefix: [bucket.prefix + "/" + k for k in bucket.files()
                                          if (bucket.prefix + "/" + k).startswith(prefix)]

    def download(key, dest):
        if fail_download and fail_download in key:
            raise urllib.error.URLError("connection reset")
        shutil.copyfile(base / key[len(bucket.prefix) + 1:], dest)
    script["download"] = download
    sys.argv = ["restore.py", str(out), *flags]
    log = io.StringIO()
    code = 0
    with contextlib.redirect_stdout(log), contextlib.redirect_stderr(log):
        try:
            script["main"]()
        except SystemExit as stop:
            code = stop.code if isinstance(stop.code, int) else (1 if stop.code else 0)
            if not isinstance(stop.code, int) and stop.code:
                print(stop.code)
    return code, log.getvalue()


def restored(out):
    return {p.name: p.read_bytes() for p in pathlib.Path(out).iterdir() if not p.name.endswith(".part")}


class Server:
    """Serves byte strings on 127.0.0.1. Each path has a list of replies;
    a reply (body, length) sends `body` but claims `length` bytes."""

    def __init__(self):
        self.replies, self.requests = {}, []
        outer = self

        class Handler(http.server.BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"

            def do_GET(self):
                outer.requests.append(self.path)
                queue = outer.replies[self.path]
                body, length = queue.pop(0) if len(queue) > 1 else queue[0]
                self.send_response(200)
                self.send_header("Content-Length", str(length))
                self.send_header("Connection", "close")
                self.end_headers()
                self.wfile.write(body)
                self.wfile.flush()
                self.close_connection = True

            def log_message(self, *_):
                pass

        self.httpd = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        threading.Thread(target=self.httpd.serve_forever, daemon=True).start()

    def opener(self):
        port = self.httpd.server_address[1]
        return lambda method, key="", query=None: urllib.request.urlopen(
            f"http://127.0.0.1:{port}/{key or 'list'}", timeout=10)

    def close(self):
        self.httpd.shutdown()


# ---------- the checks ----------

def check_short_download_is_retried(script_path, work):
    script = load(script_path)
    server = Server()
    try:
        script["s3_open"] = server.opener()
        full = bytes(range(256)) * 40
        server.replies["/blob"] = [(full[:5000], len(full)), (full[:9000], len(full)), (full, len(full))]
        dest = work / "blob"
        with contextlib.redirect_stderr(io.StringIO()):
            script["download"]("blob", dest)
        assert dest.read_bytes() == full, "a short download was kept"
        assert len(server.requests) == 3, f"expected 3 requests, got {len(server.requests)}"

        server.replies["/cut"] = [(full[:100], len(full))]
        try:
            with contextlib.redirect_stderr(io.StringIO()):
                script["download"]("cut", work / "cut")
        except Exception as e:
            assert "IncompleteRead" in type(e).__name__, f"wrong error: {e!r}"
        else:
            raise AssertionError("a download that is always cut short must fail")
    finally:
        server.close()


def check_short_listing_is_retried(script_path, work):
    script = load(script_path)
    server = Server()
    try:
        script["s3_open"] = server.opener()
        xml = (b'<?xml version="1.0"?><ListBucketResult><Contents><Key>p/checkpoints/000001/'
               b'checkpoint.age</Key></Contents></ListBucketResult>')
        server.replies["/list"] = [(xml[:40], len(xml)), (xml, len(xml))]
        with contextlib.redirect_stderr(io.StringIO()):
            keys = script["list_keys"]("p/checkpoints/")
        assert keys == ["p/checkpoints/000001/checkpoint.age"], keys
    finally:
        server.close()


def two_generations(work, keys, newest_broken):
    bucket = Bucket(work / "bucket", keys)
    a = bucket.photo("a.jpg", b"photo a")
    b = bucket.photo("b.jpg", b"photo b")
    bucket.checkpoint(1, {"a": (a, "uploaded")})
    bucket.checkpoint(2, {"a": (a, "uploaded"), "b": (b, "uploaded")}, broken=newest_broken)
    return bucket


def check_older_generation_is_reported(script_path, work, keys):
    bucket = two_generations(work, keys, newest_broken=True)
    code, log = run(script_path, bucket, work / "out")
    assert restored(work / "out") == {"a.jpg": b"photo a"}, "the older generation should still restore"
    assert code == 3, f"exit {code}, expected 3\n{log}"
    assert "incomplete" in log and "Generation 2" in log, log


def check_download_failure_does_not_fall_back(script_path, work, keys):
    bucket = two_generations(work, keys, newest_broken=False)
    code, log = run(script_path, bucket, work / "out", fail_download="000002/checkpoint")
    assert code not in (0, 3), f"exit {code}: a failed download must stop the restore\n{log}"
    assert "Couldn't download" in log, log
    assert restored(work / "out") == {}, "nothing may be restored from an older generation"


def check_unreadable_journal_is_reported(script_path, work, keys):
    bucket = Bucket(work / "bucket", keys)
    a, b, c = (bucket.photo(f"{n}.jpg", f"photo {n}".encode()) for n in "abc")
    h = bucket.checkpoint(1, {"a": (a, "uploaded")})
    h = bucket.journal(1, 1, h, [entry("add", "b", b)], broken=True)
    bucket.journal(1, 2, h, [entry("add", "c", c)])
    code, log = run(script_path, bucket, work / "out")
    assert restored(work / "out") == {"a.jpg": b"photo a", "c.jpg": b"photo c"}, log
    assert code == 3, f"exit {code}, expected 3\n{log}"
    assert "Journal 1 of generation 1" in log, log


def check_broken_chain_is_reported(script_path, work, keys):
    bucket = Bucket(work / "bucket", keys)
    a, b = (bucket.photo(f"{n}.jpg", f"photo {n}".encode()) for n in "ab")
    bucket.checkpoint(1, {"a": (a, "uploaded")})
    bucket.journal(1, 1, "0" * 64, [entry("add", "b", b)])
    code, log = run(script_path, bucket, work / "out")
    assert restored(work / "out") == {"a.jpg": b"photo a", "b.jpg": b"photo b"}, log
    assert code == 3, f"exit {code}, expected 3\n{log}"


def check_journal_download_failure_stops(script_path, work, keys):
    bucket = Bucket(work / "bucket", keys)
    a, b = (bucket.photo(f"{n}.jpg", f"photo {n}".encode()) for n in "ab")
    h = bucket.checkpoint(1, {"a": (a, "uploaded")})
    bucket.journal(1, 1, h, [entry("add", "b", b)])
    code, log = run(script_path, bucket, work / "out", fail_download="journal000001")
    assert code not in (0, 3), f"exit {code}: a failed download must stop the restore\n{log}"
    assert "Couldn't download" in log, log
    assert restored(work / "out") == {}, log


def check_healthy_backup_exits_zero(script_path, work, keys):
    bucket = Bucket(work / "bucket", keys)
    a, b = (bucket.photo(f"{n}.jpg", f"photo {n}".encode()) for n in "ab")
    h = bucket.checkpoint(1, {"a": (a, "uploaded")})
    bucket.journal(1, 1, h, [entry("add", "b", b)])
    code, log = run(script_path, bucket, work / "out")
    assert code == 0 and "WARNING" not in log, log
    assert restored(work / "out") == {"a.jpg": b"photo a", "b.jpg": b"photo b"}, log


def check_names_differing_only_in_case_stay_apart(script_path, work, keys):
    bucket = Bucket(work / "bucket", keys)
    upper = bucket.photo("IMG_0001.JPG", b"from the camera")
    lower = bucket.photo("img_0001.jpg", b"from a download")
    nfd = bucket.photo("Café.jpg", b"decomposed")
    nfc = bucket.photo("Café.jpg", b"composed")
    bucket.checkpoint(1, {"u": (upper, "uploaded"), "l": (lower, "uploaded"),
                          "d": (nfd, "uploaded"), "c": (nfc, "uploaded")})
    code, log = run(script_path, bucket, work / "out")
    files = restored(work / "out")
    assert code == 0, log
    assert sorted(files.values()) == sorted([b"from the camera", b"from a download",
                                             b"decomposed", b"composed"]), (sorted(files), log)


def check_name_plan(script_path):
    plan_names = load(script_path)["plan_names"]

    def names(items):
        todo = {lid: {"filename": f, "uuid": "u" + lid} for lid, f in items}
        return {lid: name for lid, _, name in plan_names(todo)}

    # Unchanged where nothing clashes, and an exact clash gets the same
    # prefix as before, so resumed restores keep their names.
    tag = hashlib.sha256(b"y").hexdigest()[:8]
    assert names([("x", "a.jpg"), ("y", "a.jpg"), ("z", "b.jpg")]) == \
        {"x": "a.jpg", "y": f"{tag}-a.jpg", "z": "b.jpg"}
    # A prefixed name that is taken too still ends up somewhere free.
    taken = names([("x", "a.jpg"), ("y", "a.jpg"), ("w", f"{tag}-A.JPG")])
    folded = [n.casefold() for n in taken.values()]
    assert len(set(folded)) == 3, taken


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("fixtures", type=pathlib.Path, nargs="?")
    parser.add_argument("--script", type=pathlib.Path)
    options = parser.parse_args()
    script = options.script
    if script is None:
        found = sorted(options.fixtures.glob("*/restore.py")) if options.fixtures else []
        if not found:
            sys.exit("No exported restore.py found, so nothing was checked.")
        script = found[0]
    if not (shutil.which("age") and shutil.which("age-keygen")):
        sys.exit("These checks need the age and age-keygen commands (brew install age).")

    checks = [
        ("a short download is retried, and fails if it stays short", check_short_download_is_retried, False),
        ("a short listing is retried", check_short_listing_is_retried, False),
        ("a healthy backup restores and exits 0", check_healthy_backup_exits_zero, True),
        ("falling back to an older generation is reported, exit 3", check_older_generation_is_reported, True),
        ("a failed checkpoint download stops, with no fallback", check_download_failure_does_not_fall_back, True),
        ("an unreadable journal is reported, exit 3", check_unreadable_journal_is_reported, True),
        ("a broken chain is reported, exit 3", check_broken_chain_is_reported, True),
        ("a failed journal download stops", check_journal_download_failure_stops, True),
        ("names differing only in case or Unicode form stay apart", check_names_differing_only_in_case_stay_apart, True),
    ]
    passed = 0
    with tempfile.TemporaryDirectory() as t:
        keys = Keys(pathlib.Path(t))
        for i, (name, check, needs_keys) in enumerate(checks):
            work = pathlib.Path(t) / str(i)
            work.mkdir()
            try:
                check(script, work, keys) if needs_keys else check(script, work)
                passed += 1
            except Exception as e:
                print(f"FAILED {name}: {type(e).__name__}: {e}")
    try:
        check_name_plan(script)
        passed += 1
    except Exception as e:
        print(f"FAILED name plan: {type(e).__name__}: {e}")
    total = len(checks) + 1
    print(f"Restore script's own checks: {passed} of {total} correct")
    if passed != total:
        sys.exit(1)


if __name__ == "__main__":
    main()
