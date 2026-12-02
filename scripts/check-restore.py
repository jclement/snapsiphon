#!/usr/bin/env python3
"""Runs real exported restore scripts against the buckets the tests saved.

    scripts/check-restore.py FIXTURES [--script FILE]

The scripts are used exactly as exported: their own choice of generation,
journal replay, decryption and hash checks. Each runs twice, with and without
--all. Only listing and downloading are replaced, to read local files, so
nothing touches the network. Needs `age`, or Python's cryptography package.

Those restores say nothing about how the script reads listings. So its own
list_keys is also run on the listings some tests saved. It must find every
metadata key in the ones the app accepted. It must miss some in the ones the
app refused, or refusing them wasn't needed.

--script runs another version's script instead (see check-old-restore.sh),
taking the folder and key from each saved one. A bucket that older scripts are
known to get wrong says why in its expected.json ("olderScriptsMiss"). Those
are reported as known gaps, not failures.
"""
import argparse
import contextlib
import io
import json
import pathlib
import shutil
import sys
import tempfile


SETTINGS = ["PREFIX", "AGE_SECRET"]


def load(path):
    script = {"__name__": "restore_script"}
    exec(compile(path.read_text(), str(path), "exec"), script)
    return script


def restore(fixture, out, flags, other_script):
    bucket = fixture / "bucket"
    script = load(fixture / "restore.py")
    if other_script:
        settings = {name: script[name] for name in SETTINGS}
        script = load(other_script)
        script.update(settings)
    script["configure"] = lambda: None  # every value is already filled in
    script["list_keys"] = lambda prefix: sorted(
        key for key in (str(p.relative_to(bucket)) for p in bucket.rglob("*") if p.is_file())
        if key.startswith(prefix))
    script["download"] = lambda key, dest: shutil.copyfile(bucket / key, dest)
    sys.argv = ["restore.py", str(out)] + flags
    script["main"]()


def check_listings(fixture, other_script):
    saved = fixture / "listings.json"
    if not saved.exists():
        return []
    prefix = load(fixture / "restore.py")["PREFIX"]
    metadata = (prefix + "/" if prefix else "") + "checkpoints/"
    bucket = fixture / "bucket"
    # From the bucket itself, not from what the app found.
    expected = sorted(key for key in (str(p.relative_to(bucket)) for p in bucket.rglob("*") if p.is_file())
                      if key.startswith(metadata))
    script = load(other_script or fixture / "restore.py")
    results = []
    for listing in json.loads(saved.read_text()):
        script["s3_open"] = lambda *_: io.BytesIO(listing["reply"].encode())
        found = sorted(script["list_keys"](metadata))
        results.append(bool(expected) and (found == expected) == listing["isAccepted"])
        if not results[-1]:
            print(f"FAILED {fixture.name}: the app {'accepted' if listing['isAccepted'] else 'refused'} a "
                  f"listing\n  in the bucket {expected}\n  found by the script {found}")
    return results


def check(fixture, flags, files, failures, other_script):
    log = io.StringIO()
    with tempfile.TemporaryDirectory() as out:
        with contextlib.redirect_stdout(log), contextlib.redirect_stderr(log):
            try:
                restore(fixture, pathlib.Path(out), flags, other_script)
            except SystemExit as stop:
                if stop.code not in (None, 0):
                    print(f"stopped: {stop.code}")
        restored = {p.name: p.read_text() for p in pathlib.Path(out).iterdir()}
    output = log.getvalue()
    # A warning means the script had to skip or work around something. Missing
    # files must be reported, and nothing else may fail.
    if (restored == files and "WARNING" not in output
            and f"Done: {len(files)} restored, {failures} failed" in output
            and ("stopped: 1" in output) == (failures > 0)):
        return True
    print(f"FAILED {fixture.name} {' '.join(flags)}\n  expected {sorted(files)}, {failures} failed"
          f"\n  restored {sorted(restored)}")
    print("  " + output.strip().replace("\n", "\n  "))
    return False


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("fixtures", type=pathlib.Path)
    parser.add_argument("--script", type=pathlib.Path)
    options = parser.parse_args()
    fixtures = sorted(p.parent for p in options.fixtures.glob("*/expected.json"))
    if not fixtures:
        sys.exit("No saved buckets found, so nothing was checked.")
    results, listings, gaps = [], [], []
    for fixture in fixtures:
        listings += check_listings(fixture, options.script)
        expected = json.loads((fixture / "expected.json").read_text())
        known_gap = options.script and expected.get("olderScriptsMiss")
        for flags, suffix in (([], ""), (["--all"], "WithAll")):
            correct = check(fixture, flags, expected["restored" + suffix],
                            expected["failed" + suffix], options.script)
            if not correct and known_gap:
                print(f"  known gap in this script: {known_gap}")
                gaps.append(f"{fixture.name} {' '.join(flags)}".strip())
                continue
            results.append(correct)
    print(f"Restore script: {sum(results)} of {len(results)} restores correct "
          f"({len(fixtures)} saved buckets, each with and without --all)")
    if gaps:
        print(f"Known gaps in this script: {len(gaps)} ({', '.join(gaps)})")
    print(f"Script's own listing code: {sum(listings)} of {len(listings)} saved listings correct")
    if not all(results + listings):
        sys.exit(1)


if __name__ == "__main__":
    main()
