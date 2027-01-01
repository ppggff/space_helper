#!/usr/bin/env python3
"""Build immutable Space Helper release artifacts and resume their GitHub publication."""

import argparse
import fcntl
import hashlib
import json
import os
from pathlib import Path
import plistlib
import re
import subprocess
import sys
import tempfile
import time
import xml.etree.ElementTree as ET
import zipfile

import public_review

ROOT = Path(__file__).resolve().parents[1]
REPO = "ppggff/space_helper"
TAP = "ppggff/homebrew-tap"
FEED = "https://ppggff.github.io/space_helper/appcast.xml"
APP = "Space Helper.app"
BUNDLE_ID = "com.spacehelper.SpaceHelper"
CERTIFICATE = "fb8c891c649423c4ee5fbdb39ab118f0372a6c79"
KEY_ACCOUNT = "space-helper-release"
PUBLIC_KEY = "zBkG83FiwEhF740ilVnOU1jYVkc5OQtoFbrGY3sYO8c="
SPARKLE_URL = "https://github.com/sparkle-project/Sparkle/releases/download/2.10.1/Sparkle-2.10.1.tar.xz"
SPARKLE_HASH = "1a856d2a9edb8e628de88121d7be04cf0e2167f8641650b78fca00b14244cf27"
XML_NS = "http://www.andymatuschak.org/xml-namespaces/sparkle"
TAP_COMMAND = "brew install --cask ppggff/tap/space-helper"


def run(*args, cwd=ROOT, env=None, capture=False):
    return subprocess.run(args, cwd=cwd, env=env, check=True, text=True,
                          stdout=subprocess.PIPE if capture else None).stdout


def run_app_tests(source, env):
    """SwiftPM exits with 0 when a filter matches nothing or every test is skipped, so require one that ran."""
    result = subprocess.run(["swift", "test", "-c", "release", "--filter", "SpaceHelperAppTests"], cwd=source,
                            env=env, text=True, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    print(result.stdout, end="")
    result.check_returncode()
    summaries = re.findall(r"Executed (\d+) tests?, with (?:(\d+) tests? skipped)?", result.stdout)
    if not any(int(total) > int(skipped or 0) for total, skipped in summaries):
        raise ValueError("No application tests ran.")


def git(*args, cwd=ROOT):
    return run("git", *args, cwd=cwd, capture=True).strip()


def gh_json(endpoint, *args):
    return json.loads(run("gh", "api", endpoint, *args, capture=True))


def digest(path):
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def download(url, path):
    run("curl", "--fail", "--silent", "--show-error", "--location",
        "--retry", "2", "--max-time", "120", "--output", path, url)


def version_tuple(value):
    if not re.fullmatch(r"(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)", value):
        raise ValueError(f"Expected a stable numeric version: {value}")
    return tuple(map(int, value.split(".")))


def names(version):
    return (f"space-helper-{version}-darwin-arm64.zip", "appcast.xml", "SHA256SUMS.txt")


def release_url(version, name):
    return f"https://github.com/{REPO}/releases/download/v{version}/{name}"


def release_environment():
    env = {k: v for k, v in os.environ.items() if not k.startswith("SPACE_HELPER_")}
    env.update(SPACE_HELPER_DAILY_MONITOR="1", SPACE_HELPER_RESTRICTED_MONITOR="1")
    return env


def verify_components(app, values):
    contents = app / "Contents"
    library = contents / "Library"
    if (values.get("SpaceHelperDailyMonitor") is not True
            or values.get("SpaceHelperRestrictedMonitor") is not True
            or "SpaceHelperPreviewDataDirectory" in values or library.is_symlink()):
        raise ValueError("Expected both optional services and no preview data.")
    for role, folder, directory in (("indexer", "LaunchAgents", contents / "MacOS"),
                                    ("privileged", "LaunchDaemons", library / "Helpers")):
        identifier = BUNDLE_ID + "." + role
        jobs = library / folder
        plist = jobs / (identifier + ".plist")
        if (not jobs.is_dir() or jobs.is_symlink() or list(jobs.iterdir()) != [plist]
                or not plist.is_file() or plist.is_symlink()):
            raise ValueError(f"Unexpected {folder} configuration.")
        name = "space-helper-" + role
        programs = list(contents.rglob(name + "*"))
        if (len(programs) != 1 or programs[0].parent != directory or directory.is_symlink()
                or programs[0].is_symlink() or not programs[0].is_file() or not os.access(programs[0], os.X_OK)):
            raise ValueError(f"Expected one executable for {role}.")
        program = programs[0]
        revision = digest(program)[:16]
        expected = dict(Label=f"{identifier}.r{revision}", MachServices={identifier: True},
                        AssociatedBundleIdentifiers=[BUNDLE_ID], ExitTimeOut=60,
                        BundleProgram=str(program.relative_to(app)))
        if role == "indexer":
            name += "-" + revision
            expected.update(RunAtLoad=True, KeepAlive={"SuccessfulExit": False})
        elif list(directory.iterdir()) != [program]:
            raise ValueError("Unexpected helper in public build.")
        if program.name != name or plistlib.loads(plist.read_bytes()) != expected:
            raise ValueError(f"Unexpected launch configuration for {role}.")
        run("codesign", "--verify", "--strict",
            f'-R=identifier "{identifier}" and certificate leaf = H"{CERTIFICATE}"', program)


def verify_archive(archive, version, build):
    with tempfile.TemporaryDirectory(prefix="verify-") as temp:
        run("ditto", "-x", "-k", archive, temp)
        verify_bundle(Path(temp) / APP, version, build)


def verify_bundle(app, version, build):
    run("codesign", "--verify", "--deep", "--strict", app)
    requirement = subprocess.run(["codesign", "-d", "-r-", app], check=True, text=True,
                                 stdout=subprocess.PIPE, stderr=subprocess.STDOUT).stdout
    expected_requirement = f'designated => identifier "{BUNDLE_ID}" and certificate leaf = H"{CERTIFICATE}"'
    if expected_requirement not in requirement.splitlines():
        raise ValueError("The release must preserve the existing Space Helper signing identity.")
    run("lipo", "-verify_arch", "arm64", app / "Contents/MacOS/space-helper-app")
    with (app / "Contents/Info.plist").open("rb") as source:
        values = plistlib.load(source)
    verify_components(app, values)
    resources = app / "Contents/Resources/SpaceHelper_SpaceHelperApp.bundle/Contents/Resources"
    if not (resources / "en.lproj").is_dir():
        raise ValueError("The application is missing its localized resources.")
    expected = {"CFBundleIdentifier": BUNDLE_ID, "CFBundleVersion": str(build),
                "CFBundleShortVersionString": version, "SUFeedURL": FEED, "SUPublicEDKey": PUBLIC_KEY}
    if any(values.get(key) != value for key, value in expected.items()):
        raise ValueError("Application release metadata differs from the requested build.")


def sparkle_signer(work):
    archive = work / "sparkle.tar.xz"
    download(SPARKLE_URL, archive)
    if digest(archive) != SPARKLE_HASH:
        raise ValueError("Unexpected Sparkle release-tool checksum.")
    directory = work / "sparkle"
    directory.mkdir()
    run("tar", "-xf", archive, "-C", directory)
    if run(directory / "bin/generate_keys", "--account", KEY_ACCOUNT, "-p", capture=True).strip() != PUBLIC_KEY:
        raise ValueError("The login keychain must contain the Space Helper Sparkle release key.")
    return directory / "bin/sign_update"


def make_appcast(path, version, build, notes, archive, signature):
    ET.register_namespace("sparkle", XML_NS)
    root = ET.Element("rss", version="2.0")
    channel = ET.SubElement(root, "channel")
    ET.SubElement(channel, "title").text = "Space Helper Updates"
    item = ET.SubElement(channel, "item")
    ET.SubElement(item, "title").text = f"Space Helper {version}"
    ET.SubElement(item, "description", {f"{{{XML_NS}}}format": "markdown"}).text = notes
    ET.SubElement(item, f"{{{XML_NS}}}version").text = str(build)
    ET.SubElement(item, f"{{{XML_NS}}}shortVersionString").text = version
    ET.SubElement(item, f"{{{XML_NS}}}minimumSystemVersion").text = "14.0"
    ET.SubElement(item, "enclosure", {"url": release_url(version, archive.name),
                                      "length": str(archive.stat().st_size), "type": "application/octet-stream",
                                      f"{{{XML_NS}}}edSignature": signature})
    ET.indent(root)
    ET.ElementTree(root).write(path, encoding="UTF-8", xml_declaration=True)


def prepared_artifacts(args, commit, notes):
    destination = args.out / f"v{args.version}"
    artifacts = names(args.version)
    inputs = {"commit": commit, "version": args.version, "build": args.build,
              "notes_sha256": hashlib.sha256(notes.encode()).hexdigest()}
    if destination.exists():
        record = json.loads((destination / "prepared.json").read_text())
        if record != {"inputs": inputs, "sha256": {name: digest(destination / name) for name in artifacts}}:
            raise ValueError("This output directory belongs to different release inputs or changed artifacts.")
        verify_archive(destination / artifacts[0], args.version, args.build)
        return destination, record["sha256"]

    with tempfile.TemporaryDirectory(prefix="prepare-", dir=args.out) as parent:
        work = Path(parent)
        source = work / "source"
        source.mkdir()
        tree = work / "source.tar"
        run("git", "archive", "--format=tar", "--output", tree, commit)
        run("tar", "-xf", tree, "-C", source)
        product = work / "product"
        env = release_environment()
        env.update(SPACE_HELPER_BUILD_DIR=str(product), SPACE_HELPER_VERSION=args.version,
                   SPACE_HELPER_BUILD=str(args.build), SPACE_HELPER_UPDATE_FEED=FEED,
                   SPACE_HELPER_UPDATE_KEY=PUBLIC_KEY, SIGN_IDENTITY="SpaceHelper Local Signing",
                   SIGN_KEYCHAIN=str(Path.home() / "Library/Keychains/login.keychain-db"))
        run("bash", "Scripts/package_app.sh", cwd=source, env=env)
        verify_bundle(product / APP, args.version, args.build)
        # Runs after packaging so a testable rebuild cannot end up in the product.
        run_app_tests(source, env)
        run(sys.executable, "-B", "Scripts/test_api_smoke.py", product / APP / "Contents/MacOS/space-helper-app", cwd=source)
        ready = work / "ready"
        ready.mkdir()
        archive = ready / artifacts[0]
        run("ditto", "-c", "-k", "--sequesterRsrc", "--keepParent", product / APP, archive)
        verify_archive(archive, args.version, args.build)
        signer = sparkle_signer(work)
        signature = run(signer, "--account", KEY_ACCOUNT, "-p", archive, capture=True).strip()
        run(signer, "--account", KEY_ACCOUNT, "--verify", archive, signature)
        make_appcast(ready / artifacts[1], args.version, args.build, notes, archive, signature)
        (ready / artifacts[2]).write_text("".join(f"{digest(ready / name)}  {name}\n" for name in artifacts[:2]))
        sums = {name: digest(ready / name) for name in artifacts}
        (ready / "prepared.json").write_text(json.dumps({"inputs": inputs, "sha256": sums}, indent=2) + "\n")
        ready.rename(destination)
    return destination, sums


def check_origin():
    origin = public_review.push_url("origin")
    if origin not in (f"https://github.com/{REPO}.git", f"git@github.com:{REPO}.git"):
        raise ValueError("origin must point to the public Space Helper repository.")
    return origin


def publish_source(origin, commit, tag, base):
    ref = f"refs/tags/{tag}"
    def remote_refs():
        return {name: oid for oid, name in
                (line.split() for line in git("ls-remote", origin, public_review.MAIN, ref, ref + "^{}").splitlines())}

    remote = remote_refs()
    current = remote.get(public_review.MAIN)
    if current not in {base, commit}:
        raise ValueError("Public main moved after review. Inspect the new range before publishing.")
    published = remote.get(ref + "^{}")
    if ref in remote and published != commit:
        raise ValueError("The public tag already exists with different metadata or target.")
    updates = []
    if current != commit:
        run("git", "merge-base", "--is-ancestor", current, commit)
        updates.append(f"{commit}:{public_review.MAIN}")
    if published is None:
        if not git("tag", "--list", tag):
            run("git", "-c", "user.name=ppggff", "-c", f"user.email={public_review.PUBLIC_EMAIL}",
                "-c", "tag.gpgSign=false", "tag", "-a", tag, "-m", f"Space Helper {tag[1:]}", commit)
        public_review.validate_tag(git("rev-parse", ref), tag[1:], commit)
        updates.append(f"{ref}:{ref}")
    if updates:
        run("git", "-c", "push.followTags=false", "push", "--atomic",
            f"--force-with-lease={public_review.MAIN}:{current}", "origin", *updates)
    remote = remote_refs()
    if remote.get(public_review.MAIN) != commit or remote.get(ref + "^{}") != commit:
        raise ValueError("The public main and tag do not match the reviewed release.")


def releases():
    return [release for page in gh_json(f"repos/{REPO}/releases?per_page=50", "--paginate", "--slurp") for release in page]


def check_version_order(items, version, build, work):
    published = [item for item in items if not item["draft"] and not item["prerelease"]]
    if not published:
        return
    previous = max(published, key=lambda item: version_tuple(item["tag_name"][1:]))["tag_name"][1:]
    if version_tuple(version) < version_tuple(previous):
        raise ValueError("A newer version is already public.")
    if version == previous:
        return
    appcast = work / "previous.xml"
    download(release_url(previous, "appcast.xml"), appcast)
    previous_build = ET.parse(appcast).findtext(f"channel/item/{{{XML_NS}}}version")
    if previous_build is None or build <= int(previous_build):
        raise ValueError("The build number must increase from the last public release.")


def publish_release(args, origin, base, commit, notes, artifacts, sums, work):
    version = args.version
    tag = "v" + version
    check_version_order(releases(), version, args.build, work)
    publish_source(origin, commit, tag, base)
    release = next((value for value in releases() if value["tag_name"] == tag), None)
    if release is None:
        notes_file = work / "notes.md"
        notes_file.write_text(notes)
        run("gh", "release", "create", tag, "--repo", REPO, "--verify-tag", "--draft",
            "--title", f"Space Helper {version}", "--notes-file", notes_file)
        release = next(value for value in releases() if value["tag_name"] == tag)
    if release["prerelease"] or (release["body"] or "").rstrip() != notes.rstrip():
        raise ValueError("Existing GitHub release type or notes differ from the requested release.")
    assets = {asset["name"]: asset for asset in release["assets"]}
    if assets.keys() - sums.keys():
        raise ValueError("Unexpected existing asset in the release.")
    for name, checksum in sums.items():
        asset = assets.get(name)
        if asset and asset['state'] == 'uploaded' and asset.get('digest') == 'sha256:' + checksum:
            continue
        if not release["draft"] or (asset and asset["state"] != "starter"):
            raise ValueError(f"Cannot overwrite existing release asset {name}.")
        if asset:
            run("gh", "api", "--method", "DELETE", f"repos/{REPO}/releases/assets/{asset['id']}")
        run("gh", "release", "upload", tag, artifacts / name, "--repo", REPO)
    release = next(value for value in releases() if value["tag_name"] == tag)
    if {asset['name']: asset.get('digest') for asset in release['assets']} != {
            name: 'sha256:' + checksum for name, checksum in sums.items()}:
        raise ValueError("The GitHub release asset digests differ from the verified local artifacts.")
    if release["draft"]:
        check_version_order(releases(), version, args.build, work)
        run("gh", "release", "edit", tag, "--repo", REPO, "--draft=false", "--latest")
    for name, checksum in sums.items():
        remote = work / name
        download(release_url(version, name), remote)
        if digest(remote) != checksum:
            raise ValueError(f"Public download did not match the prepared asset: {name}")
    print(f"Public release verified: https://github.com/{REPO}/releases/tag/{tag}", flush=True)


def publish_feed(version, checksum, work):
    path = work / "pages-appcast.xml"

    def matches():
        response = subprocess.run(["curl", "-fsSL", "--max-time", "5", "-o", path,
                                   f"{FEED}?version={version}"], stderr=subprocess.DEVNULL)
        return response.returncode == 0 and digest(path) == checksum

    if not matches():
        run("gh", "workflow", "run", "publish-appcast.yml", "--repo", REPO, "--ref", "main", "-f", f"tag=v{version}")
        for _ in range(36):
            time.sleep(5)
            if matches():
                break
        else:
            raise ValueError("Pages does not serve this release yet. Check the workflow run and retry this publication.")
    print(f"Sparkle feed verified: {FEED}", flush=True)


def publish_cask(version, checksum, work):
    if gh_json(f"repos/{REPO}/releases/latest")["tag_name"] != "v" + version:
        raise ValueError("The cask must refer to the current public release.")
    tap = work / "tap"
    run("git", "clone", "--depth=1", f"https://github.com/{TAP}.git", tap)
    cask = tap / "Casks/space-helper.rb"
    if cask.exists():
        match = re.search(r'^  version "([^"]+)"$', cask.read_text(), re.MULTILINE)
        if not match or version_tuple(match[1]) > version_tuple(version):
            raise ValueError("The tap already contains an unexpected or newer Space Helper cask.")
    cask.write_text(f'''cask "space-helper" do
  version "{version}"
  sha256 "{checksum}"

  url "https://github.com/{REPO}/releases/download/v#{{version}}/space-helper-#{{version}}-darwin-arm64.zip"
  name "Space Helper"
  desc "Monitor disk space and file changes on macOS"
  homepage "https://github.com/{REPO}"

  auto_updates true
  depends_on arch: :arm64
  depends_on macos: :sonoma

  app "{APP}"
end
''')
    readme = tap / "README.md"
    text = readme.read_text()
    if TAP_COMMAND not in text:
        lines = text.splitlines()
        last_cask = max(index for index, line in enumerate(lines) if line.startswith("|") and "brew install --cask" in line)
        lines.insert(last_cask + 1, f"| [Space Helper](https://github.com/{REPO}) · Monitor disk space and file changes on macOS | `{TAP_COMMAND}` |")
        readme.write_text("\n".join(lines) + "\n")
    run("ruby", "-c", cask)
    run("git", "diff", "--check", cwd=tap)
    if git("status", "--porcelain", cwd=tap):
        branch = git("branch", "--show-current", cwd=tap)
        run("git", "add", "--", "Casks/space-helper.rb", "README.md", cwd=tap)
        run("git", "-c", "user.name=ppggff", "-c", f"user.email={public_review.PUBLIC_EMAIL}", "commit",
            "-m", f"Release Space Helper {version}", cwd=tap)
        run("git", "push", "origin", f"HEAD:refs/heads/{branch}", cwd=tap)
    print(f"Homebrew cask published: {TAP_COMMAND}", flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--version", required=True)
    parser.add_argument("--build", type=int, required=True)
    parser.add_argument("--notes", type=Path, required=True)
    parser.add_argument("--commit", default="HEAD")
    parser.add_argument("--out", type=Path, default=ROOT / "build/releases")
    action = parser.add_mutually_exclusive_group()
    action.add_argument("--record-reviewed", metavar="REVIEW_ID", help="Record a completed public content review")
    action.add_argument("--publish", action="store_true", help="Publish the reviewed source, artifacts, Pages feed and cask")
    args = parser.parse_args()
    version_tuple(args.version)
    if args.build < 1 or not re.fullmatch(r"[1-9][0-9]{0,3}", str(args.build)):
        raise ValueError("The build number must be a positive integer with at most four digits.")
    notes = args.notes.read_text(encoding="utf-8")
    if not notes.strip():
        raise ValueError("Release notes must be non-empty Markdown.")
    commit = git("rev-parse", "--verify", "--end-of-options", args.commit + "^{commit}")
    args.out = args.out.resolve()
    args.out.mkdir(parents=True, exist_ok=True)
    lock_root = ROOT / "build"
    lock_root.mkdir(exist_ok=True)
    with (lock_root / ".space-helper-release.lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        origin = check_origin()
        if (args.publish or args.record_reviewed) and not (args.out / f"v{args.version}" / "prepared.json").is_file():
            raise ValueError("Prepare the release and inspect the public review before recording or publishing.")
        artifacts, sums = prepared_artifacts(args, commit, notes)
        print(f"Verified release artifacts: {artifacts}", flush=True)
        release = {"version": args.version, "build": args.build, "notes_sha256": digest(args.notes), "sha256": sums}
        if args.publish:
            base = public_review.require_release(origin, commit, release)
            with tempfile.TemporaryDirectory(prefix="publish-", dir=args.out) as parent:
                work = Path(parent)
                publish_release(args, origin, base, commit, notes, artifacts, sums, work)
                publish_feed(args.version, sums["appcast.xml"], work)
                publish_cask(args.version, sums[names(args.version)[0]], work)
        else:
            details = public_review.inspect(origin, commit, release, artifacts)
            if args.record_reviewed:
                public_review.record(origin, details, args.record_reviewed)


if __name__ == "__main__":
    try:
        main()
    except (ValueError, KeyError, OSError, RuntimeError, zipfile.BadZipFile, subprocess.CalledProcessError, ET.ParseError) as error:
        print(f"release-macos: {error}", file=sys.stderr)
        sys.exit(1)
