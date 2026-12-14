#!/usr/bin/env python3
"""Review the exact source and artifacts that will be sent to a public remote."""

import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
from urllib.parse import urlsplit
import zipfile


ROOT = Path(__file__).resolve().parents[1]
MAIN = "refs/heads/main"
PUBLIC_EMAIL = "2892417+ppggff@users.noreply.github.com"
TAG = re.compile(r"refs/tags/v((?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*))")
OID = re.compile(r"[0-9a-f]{40}|[0-9a-f]{64}")
MAX_FILE = 32 * 1024 * 1024
MAX_ARCHIVE = 128 * 1024 * 1024
RULES = {
    "private key": rb"-----BEGIN (?:[A-Z0-9]+ )*PRIVATE KEY-----|AGE-SECRET-KEY-1[0-9A-Z]{20,}",
    "provider token": rb"gh[pousr]_[A-Za-z0-9]{25,}|github_pat_[A-Za-z0-9_]{30,}|"
                      rb"(?:AKIA|ASIA)[A-Z0-9]{16}|xox[baprs]-[A-Za-z0-9-]{12,}|"
                      rb"AIza[A-Za-z0-9_-]{35}|sk-(?:live|proj|ant)-[A-Za-z0-9_-]{20,}",
    "credentialed URL": rb"https?://[^\s/@:\"']+:[^\s/@\"']+@[^\s/@\"']+",
    "credential literal": rb"(?i)\b(?:password|passwd|client_secret|api[_-]?key|access[_-]?token|"
                          rb"private[_-]?key)\s*[:=]\s*[\"'][^\"'\s]{8,}[\"']",
    "personal home path": rb"/(?:Users|home)/(?!example(?:/|\b))[A-Za-z0-9_.-]+(?=/)",
}
RULES = {label: re.compile(pattern) for label, pattern in RULES.items()}
PRIVATE_NAMES = re.compile(
    r"(?:^|/)(?:\.git|\.ssh|\.aws|\.codex|rollbacks?|diagnostics|volumehistory|"
    r"benchmarks/(?:results|fixtures))(?:/|$)|"
    r"(?:^|/)(?:\.env(?:\.(?!(?:example|sample)$)[^/]*)?|settings\.json|"
    r"id_(?:rsa|ed25519|dsa|ecdsa)|credentials\.json)$|"
    r"\.(?:p12|pfx|key|sqlite(?:3)?|shidx|jsonl|log|activity\.json)$",
    re.I,
)


def git(*args):
    return subprocess.check_output(["git", *args], cwd=ROOT)


def push_url(remote):
    url = git("remote", "get-url", "--push", remote).decode().strip()
    parsed = urlsplit(url)
    if parsed.scheme in {"http", "https"} and parsed.username is not None:
        raise ValueError("Use a Git credential helper instead of credentials in the remote URL.")
    return url


def remote_main(url):
    output = git("ls-remote", "--exit-code", "--refs", url, MAIN)
    oid, ref = output.decode().split()
    if ref != MAIN or not OID.fullmatch(oid):
        raise ValueError("Could not identify the remote main commit.")
    return oid


def digest(data):
    return hashlib.sha256(data).hexdigest()


def policy():
    return digest(Path(__file__).read_bytes())


def review_id(details):
    return digest(json.dumps(details, sort_keys=True).encode())


def record_path(url, commit, version=None):
    name = f"release-{version}.json" if version is not None else "source.json"
    return ROOT / "build/public-review" / digest(url.encode()) / commit / name


def safe_label(label):
    value = label.encode(errors="replace")
    for pattern in RULES.values():
        value = pattern.sub(b"[redacted]", value)
    return ascii(value.decode(errors="replace"))


def findings(label, data, issues):
    for kind, pattern in RULES.items():
        for match in pattern.finditer(data):
            line = data.count(b"\n", 0, match.start()) + 1
            issues.append(f"{safe_label(label)}:{line}: {kind}")
            break


def check_name(path, label, issues):
    if PRIVATE_NAMES.search(path):
        issues.append(f"{safe_label(label)}: private data or credential filename")


# Exact pre-existing ValidationTests versions inspected for the two synthetic
# home names. Never exempt a new edit, another file or any other finding.
REVIEWED_FIXTURES = {
    "fb3426eb1e70b225009d57c69e7c65d14bc77e52",
    "d7e9161472cdd736dbe7b701b4a85fdfb3939e3c",
    "224a9baaf1496aa423b5f961c4c445ba2692179c",
    "e3f2d13fbd0a037ee63362476f47d6ccaee6ae89",
    "2a3095660d3da3ed5b78ab9f47ec39e896354eb6",
}


def source_findings(path, blob, label, data, issues):
    if path == "Tests/SpaceHelperCoreTests/ValidationTests.swift" and blob in REVIEWED_FIXTURES:
        data = re.sub(rb"/Users/(?:test|alice)(?=/)", b"/Users/example", data)
    findings(label, data, issues)


def check_source(base, commit, issues):
    try:
        git("merge-base", "--is-ancestor", base, commit)
    except subprocess.CalledProcessError as error:
        raise ValueError("The reviewed commit must extend public main. Fetch the current main first.") from error
    paths = set()
    seen = set()
    commits = git("rev-list", "--reverse", "--parents", f"{base}..{commit}").decode().splitlines()
    for entry in commits:
        oid, *parents = entry.split()
        if not parents:
            issues.append(f"{oid[:12]}: unrelated repository history")
            continue
        changes = git("diff", "--no-renames", "--name-only", "--diff-filter=AMT", "-z", parents[0], oid, "--")
        for raw in changes.split(b"\0"):
            if not raw:
                continue
            path = os.fsdecode(raw)
            paths.add(path)
            label = f"{oid[:12]}:{path}"
            check_name(path, label, issues)
            mode, kind, blob = git("ls-tree", "-z", oid, "--", f":(literal){path}").split(b"\t", 1)[0].split()
            if kind != b"blob" or mode == b"120000":
                issues.append(f"{safe_label(label)}: new or changed symlink or submodule")
                continue
            if (path, blob) in seen:
                continue
            seen.add((path, blob))
            if int(git("cat-file", "-s", blob)) > MAX_FILE:
                issues.append(f"{safe_label(label)}: file too large for the local scanner")
            else:
                source_findings(path, blob.decode(), label, git("cat-file", "blob", blob), issues)
        findings(f"{oid[:12]} commit metadata", git("cat-file", "commit", oid), issues)
    print(f"Source review: {base[:12]}..{commit[:12]} ({len(commits)} commits)", flush=True)
    for path in sorted(paths):
        print("  " + safe_label(path))


def check_artifacts(artifacts, sums, issues):
    for name in sorted(sums):
        path = artifacts / name
        if not zipfile.is_zipfile(path):
            findings(name, path.read_bytes(), issues)
            continue
        with zipfile.ZipFile(path) as archive:
            files = [item for item in archive.infolist() if not item.is_dir()]
            if sum(item.file_size for item in files) > MAX_ARCHIVE:
                issues.append(f"{name}: extracted archive too large for the local scanner")
                continue
            roots = set()
            for item in files:
                file = item.filename
                label = f"{name}:{file}"
                roots.add(file.split("/")[0])
                check_name(file, label, issues)
                if file.startswith("/") or ".." in file.split("/") or item.file_size > MAX_FILE:
                    issues.append(f"{safe_label(label)}: unsafe or oversized ZIP entry")
                else:
                    findings(label, archive.read(item), issues)
            if roots - {"Space Helper.app", "__MACOSX"}:
                issues.append(f"{name}: unexpected top-level ZIP contents")
            print(f"Artifact review: {name}, {len(files)} files, roots: {', '.join(map(safe_label, sorted(roots)))}")


def inspect(url, commit, release=None, artifacts=None):
    base = remote_main(url)
    issues = []
    check_source(base, commit, issues)
    details = {"remote": digest(url.encode()), "base": base, "commit": commit, "policy": policy()}
    if release is not None:
        check_artifacts(artifacts, release["sha256"], issues)
        details["release"] = release
    if issues:
        raise ValueError("Public review blocked:\n  " + "\n  ".join(issues))
    print(f"Review ID: {review_id(details)}", flush=True)
    return details


def save_record(path, details):
    path.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile(dir=path.parent, mode="w", delete=False) as pending:
        json.dump(details, pending, sort_keys=True)
    Path(pending.name).replace(path)


def record(url, details, reviewed):
    if reviewed != review_id(details):
        raise ValueError("Review ID changed. Inspect the current source and artifacts before recording approval.")
    source = {key: value for key, value in details.items() if key != "release"}
    save_record(record_path(url, details["commit"]), source)
    if "release" in details:
        version = details["release"]["version"]
        save_record(record_path(url, details["commit"], version), details)
    print("Recorded public content review for " + details["commit"][:12], flush=True)


def load_record(url, commit, version=None):
    path = record_path(url, commit, version)
    if not path.is_file():
        raise ValueError("Missing public review for this exact commit. Run and record the local review first.")
    details = json.loads(path.read_text())
    if (details["remote"] != digest(url.encode()) or details["commit"] != commit
            or details["policy"] != policy() or not OID.fullmatch(details["base"])):
        raise ValueError("The recorded public review no longer matches the repository, commit, or scanner.")
    return details


def require_release(url, commit, release):
    details = load_record(url, commit, release["version"])
    if details.get("release") != release:
        raise ValueError("Release notes, version, build, or artifacts differ from the public review.")
    if remote_main(url) not in {details["base"], commit}:
        raise ValueError("Public main moved after review. Inspect the new range before publishing.")
    return details["base"]


def validate_tag(tag_oid, version, commit):
    header, _, message = git("cat-file", "tag", tag_oid).partition(b"\n\n")
    target = f"object {commit}\ntype commit\ntag v{version}\n".encode()
    tagger = re.escape(f"tagger ppggff <{PUBLIC_EMAIL}>".encode())
    if (not re.fullmatch(tagger + rb" \d+ [+-]\d{4}", header.removeprefix(target))
            or message.rstrip(b"\n") != f"Space Helper {version}".encode()):
        raise ValueError("The annotated tag metadata does not match the reviewed release.")


def pre_push(remote, url, lines):
    updates = [line.split() for line in lines if line.strip()]
    main_targets = {oid for _, oid, ref, _ in updates if ref == MAIN}
    for _, local, ref, old in updates:
        if not OID.fullmatch(local) or not int(local, 16):
            raise ValueError("Only reviewed updates to main and new release tags can be pushed.")
        if ref == MAIN:
            if load_record(url, local)["base"] != old:
                raise ValueError("Remote main differs from the reviewed base. Review the new range.")
            git("merge-base", "--is-ancestor", old, local)
        elif (tag := TAG.fullmatch(ref)) and not int(old, 16):
            commit = git("rev-parse", f"{local}^{{commit}}").decode().strip()
            release = load_record(url, commit, tag[1]).get("release")
            if not release or release["version"] != tag[1] or (main_targets and main_targets != {commit}):
                raise ValueError("The new release tag does not match the reviewed release.")
            if not main_targets:
                tracked_main = git("for-each-ref", "--format=%(objectname)",
                                   f"refs/remotes/{remote}/main").decode().strip()
                if tracked_main != commit:
                    raise ValueError("Push the reviewed main and tag together, or fetch the published main first.")
            validate_tag(local, tag[1], commit)
        else:
            raise ValueError("Only reviewed updates to main and new release tags can be pushed.")


def main():
    if len(sys.argv) == 4 and sys.argv[1] == "pre-push":
        pre_push(sys.argv[2], sys.argv[3], sys.stdin)
        return
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--commit", default="HEAD")
    parser.add_argument("--record-reviewed", metavar="REVIEW_ID")
    args = parser.parse_args()
    commit = git("rev-parse", "--verify", "--end-of-options", args.commit + "^{commit}").decode().strip()
    url = push_url("origin")
    details = inspect(url, commit)
    if args.record_reviewed:
        record(url, details, args.record_reviewed)


if __name__ == "__main__":
    try:
        main()
    except (ValueError, KeyError, OSError, RuntimeError, subprocess.CalledProcessError) as error:
        print(f"public review: {error}", file=sys.stderr)
        sys.exit(1)
