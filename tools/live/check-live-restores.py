#!/usr/bin/env python3
"""Restores the repositories the live tests left on nanos3, with the scripts the
app exported, run exactly as a user would: a subprocess, over real HTTPS with
real listings, into fresh folders. Automates test-plan restore steps 4–9.

    tools/live/check-live-restores.py LIVE_DIR

Each LIVE_DIR/restores/<name>/ holds restore.py, manifest.json and the
originals. Hashes are computed here from the originals, never taken from the
script. The script trusts the throwaway CA through SSL_CERT_FILE, which
Python's default SSL context reads; the script itself is unchanged.

Decryption is tried both ways the script supports: the age CLI, and Python's
cryptography package with age off the PATH. A backend that isn't installed is
reported as not run.
"""
import collections
import hashlib
import json
import os
import pathlib
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import time

live = pathlib.Path(sys.argv[1])
ca = live / "tls" / "ca.pem"
results = []  # (fixture, backend, check, ok, detail)


def sha256(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def record(fixture, backend, check, ok, detail=""):
    results.append((fixture, backend, check, ok, detail))
    print(f"  {'PASS' if ok else 'FAIL'}  {fixture:<13} {backend:<13} {check}{'  — ' + detail if detail and not ok else ''}")


def python_with_cryptography():
    for candidate in [sys.executable, "/opt/homebrew/bin/python3", "/usr/local/bin/python3", "/usr/bin/python3"]:
        if candidate and os.path.exists(candidate) and subprocess.run(
                [candidate, "-c", "import cryptography"], capture_output=True).returncode == 0:
            return candidate
    return None


age = shutil.which("age")
age_keygen = shutil.which("age-keygen")
crypto_python = python_with_cryptography()
backends = {}
if age:
    # The script prefers the CLI whenever it's on the PATH.
    backends["age CLI"] = (sys.executable, os.environ["PATH"], "Decrypting with the age CLI")
if crypto_python:
    # Without age on the PATH, so the script must use cryptography.
    backends["cryptography"] = (crypto_python, "/usr/bin:/bin",
                                "age CLI not found — decrypting in Python via `cryptography`")
print(f"age CLI: {age or 'not installed (not run)'}")
print(f"Python with cryptography: {crypto_python or 'none found (not run)'}")
if not backends:
    sys.exit("Neither the age CLI nor Python's cryptography is installed: no restore can run")


def run(script, out, backend, flags=(), wait=True):
    python, path, _ = backends[backend]
    env = {"PATH": path, "HOME": os.environ.get("HOME", "/tmp"), "SSL_CERT_FILE": str(ca),
           "LANG": "en_US.UTF-8"}
    cmd = [python, str(script), str(out), *flags]
    if not wait:
        return subprocess.Popen(cmd, env=env, stdin=subprocess.DEVNULL,
                                stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    p = subprocess.run(cmd, env=env, stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=3600)
    return p.returncode, p.stdout, p.stderr


def done_counts(stdout):
    m = re.search(r"Done: (\d+) restored, (\d+) failed", stdout)
    return (int(m.group(1)), int(m.group(2))) if m else (None, None)


def restored_files(out):
    return {p.name: p for p in out.iterdir() if p.is_file() and not p.name.endswith(".part")}


def matches(out, items, fixture_dir):
    """Every expected item is there, under its name or the script's clash name,
    and the restored files' hashes are exactly the originals' hashes."""
    files = restored_files(out)
    want = collections.Counter(sha256(fixture_dir / it["original"]) for it in items)
    got = collections.Counter(sha256(p) for p in files.values())
    problems = []
    if got != want:
        problems.append(f"hashes differ: missing {list((want - got).elements())[:3]}, extra {list((got - want).elements())[:3]}")
    for it in items:
        original = sha256(fixture_dir / it["original"])
        candidates = [p for n, p in files.items() if n == it["name"] or n.endswith("-" + it["name"])]
        if not any(sha256(p) == original for p in candidates):
            problems.append(f"{it['name']} ({it['original']}) not restored under its name")
    if len(files) != len(items):
        problems.append(f"{len(files)} files restored, expected {len(items)}")
    return problems


def check_plain(name, fixture_dir, manifest, backend, workdir):
    """Steps 3–7 (what a script can check): exit 0, 0 failed, every file there and matching."""
    script = fixture_dir / "restore.py"
    out = workdir / f"{backend}-plain"
    code, stdout, stderr = run(script, out, backend)
    restored, failed = done_counts(stdout)
    expected = manifest["normal"]
    ok = code == 0 and failed == 0 and restored == len(expected)
    record(name, backend, "step 4: exit 0, '0 failed', file count", ok,
           f"exit {code}, {restored} restored, {failed} failed\n{stdout[-800:]}\n{stderr[-800:]}")
    backend_line = backends[backend][2]
    record(name, backend, "used the intended decryption backend", backend_line in stdout, stdout[:300])
    warnings = [l for l in stderr.splitlines() if l.strip()]
    record(name, backend, "no warnings", not warnings, "\n".join(warnings[:5]))
    problems = matches(out, expected, fixture_dir)
    record(name, backend, "steps 5–6: every file, SHA-256 matches its original", not problems, "; ".join(problems))
    return out


def check_full(name, fixture_dir, manifest, backend, workdir):
    out = check_plain(name, fixture_dir, manifest, backend, workdir)
    script = fixture_dir / "restore.py"
    expected = manifest["normal"]
    files = restored_files(out)

    # Duplicates and same-name files, named in the manifest by shared hash or name.
    by_hash = collections.Counter(sha256(fixture_dir / it["original"]) for it in expected)
    dup_hashes = [h for h, n in by_hash.items() if n > 1]
    restored_hashes = collections.Counter(sha256(p) for p in files.values())
    record(name, backend, "both duplicates restored as separate files",
           bool(dup_hashes) and all(restored_hashes[h] == by_hash[h] for h in dup_hashes))
    same = [n for n, c in collections.Counter(it["name"] for it in expected).items() if c > 1]
    same_ok = bool(same) and all(
        len([f for f in files if f == n or f.endswith("-" + n)]) == 2 for n in same)
    record(name, backend, "both same-name files restored", same_ok, f"{sorted(files)}")

    # Step 8: rerun skips everything.
    code, stdout, stderr = run(script, out, backend)
    record(name, backend, "step 8: rerun checks and skips finished files",
           code == 0 and done_counts(stdout) == (0, 0), stdout[-300:])

    # Step 8: damage one restored copy; only that file is restored again.
    victim = sorted(files)[0]
    mtimes = {n: p.stat().st_mtime_ns for n, p in restored_files(out).items()}
    with open(out / victim, "r+b") as f:
        f.seek(10)
        f.write(b"damaged")
    time.sleep(0.05)
    code, stdout, stderr = run(script, out, backend)
    changed = [n for n, p in restored_files(out).items() if p.stat().st_mtime_ns != mtimes.get(n)]
    record(name, backend, "step 8: a damaged copy is the only file restored again",
           code == 0 and done_counts(stdout) == (1, 0) and changed == [victim] and not matches(out, expected, fixture_dir),
           f"exit {code}, {done_counts(stdout)}, changed {changed}")

    # Step 8: interrupt a new restore, then run it again.
    out2 = workdir / f"{backend}-interrupted"
    proc = run(script, out2, backend, wait=False)
    deadline = time.time() + 300
    while time.time() < deadline and proc.poll() is None:
        if out2.exists() and restored_files(out2):
            break
        time.sleep(0.02)
    interrupted = proc.poll() is None
    if interrupted:
        proc.send_signal(signal.SIGKILL)
    proc.wait()
    partial = restored_files(out2) if out2.exists() else {}
    bad = [n for n, p in partial.items()
           if sha256(p) not in {sha256(fixture_dir / it["original"]) for it in expected}]
    code, stdout, stderr = run(script, out2, backend)
    restored, failed = done_counts(stdout)
    record(name, backend, "step 8: an interrupted restore leaves no bad file and resumes",
           interrupted and not bad and code == 0 and failed == 0 and restored is not None
           and restored < len(expected) and not matches(out2, expected, fixture_dir),
           f"interrupted={interrupted}, before {len(partial)} files, bad {bad}, then exit {code} {restored}/{failed}")

    # --all brings back deleted items.
    out3 = workdir / f"{backend}-all"
    code, stdout, stderr = run(script, out3, backend, ["--all"])
    everything = expected + manifest["deleted"]
    problems = matches(out3, everything, fixture_dir)
    record(name, backend, "--all also restores deleted items",
           code == 0 and done_counts(stdout) == (len(everything), 0) and not problems and manifest["deleted"],
           f"exit {code}, {done_counts(stdout)}; {'; '.join(problems)}")

    # Step 9: a wrong key fails safely: nothing restored, an error exit.
    if age_keygen:
        wrong = subprocess.run([age_keygen], capture_output=True, text=True).stdout
        secret = next(l for l in wrong.splitlines() if l.startswith("AGE-SECRET-KEY-"))
        copy = workdir / f"{backend}-wrong-key.py"
        text = script.read_text()
        replaced, n = re.subn(r'^AGE_SECRET = "[^"]*"', f'AGE_SECRET = "{secret}"', text, count=1, flags=re.M)
        copy.write_text(replaced)
        out4 = workdir / f"{backend}-wrong-key"
        code, stdout, stderr = run(copy, out4, backend)
        left = restored_files(out4) if out4.exists() else {}
        record(name, backend, "step 9: a wrong key fails safely",
               n == 1 and code != 0 and not left, f"exit {code}, files {sorted(left)}\n{stderr[-300:]}")
    else:
        record(name, backend, "step 9: a wrong key fails safely (age-keygen not installed: not run)", True)


def check_tamper(name, fixture_dir, manifest, backend, workdir):
    script = fixture_dir / "restore.py"
    out = workdir / f"{backend}-tamper"
    code, stdout, stderr = run(script, out, backend)
    files = restored_files(out)
    tampered_present = [n for n in manifest["tampered"] if n in files]
    problems = matches(out, manifest["normal"], fixture_dir)
    record(name, backend, "step 9: an altered encrypted file is rejected, the rest restore",
           code == 1 and done_counts(stdout) == (len(manifest["normal"]), len(manifest["tampered"]))
           and not tampered_present and not problems and "FAILED" in stderr,
           f"exit {code}, {done_counts(stdout)}, present {tampered_present}; {'; '.join(problems)}")


fixtures = sorted(p for p in (live / "restores").iterdir() if (p / "manifest.json").exists()) \
    if (live / "restores").exists() else []
if not fixtures:
    sys.exit("No repositories were left for restoring: did the live suite run?")
for fixture_dir in fixtures:
    manifest = json.loads((fixture_dir / "manifest.json").read_text())
    name = manifest["name"]
    for backend in backends:
        with tempfile.TemporaryDirectory(prefix=f"restore-{name}-") as tmp:
            workdir = pathlib.Path(tmp)
            if "full" in manifest["checks"]:
                check_full(name, fixture_dir, manifest, backend, workdir)
            elif "tamper" in manifest["checks"]:
                check_tamper(name, fixture_dir, manifest, backend, workdir)
            else:
                check_plain(name, fixture_dir, manifest, backend, workdir)

failed = [r for r in results if not r[3]]
print(f"\nRestore checks: {len(results) - len(failed)} passed, {len(failed)} failed "
      f"({len(fixtures)} repositories, backends: {', '.join(backends)})")
for fixture, backend, check, _, detail in failed:
    print(f"FAILED {fixture} / {backend}: {check}\n    {detail}")
with open(live / "restore-results.json", "w") as f:
    json.dump([dict(zip(["fixture", "backend", "check", "ok", "detail"], r)) for r in results], f, indent=1)
sys.exit(1 if failed else 0)
