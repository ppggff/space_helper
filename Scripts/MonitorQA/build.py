"""Build a clean Git baseline and three isolated variants of the working-tree pilot."""
import hashlib
import os
from pathlib import Path
import plistlib
import shutil
import subprocess as sp
import uuid
import sys

PROJECT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(PROJECT / "Scripts"))
from monitor_service import write_job, read_agent  # noqa: E402

NAME = "Monitor QA.app"
EXE = Path("Contents/MacOS/space-helper-pilot")
AGENT = Path("Contents/Library/Helpers/space-helper-monitor")


def replace(path, before, after):
    text = path.read_text()
    if text.count(before) != 1:
        raise ValueError(f"Unexpected source in {path.name}: {before}")
    path.write_text(text.replace(before, after))


def git(*args):
    return sp.check_output(["git", *args], cwd=PROJECT, text=True).strip()


def dependencies(target):
    cache = PROJECT / ".build"
    scratch = target / ".build"
    scratch.mkdir()
    for name in ("checkouts", "artifacts", "repositories"):
        shutil.copytree(cache / name, scratch / name, symlinks=True)
    (scratch / "workspace-state.json").write_text(
        (cache / "workspace-state.json").read_text().replace(str(cache) + "/", str(scratch) + "/"))


def build(target, *option):
    sp.run(["swift", "build", "--disable-automatic-resolution", "-c", "release", *option], cwd=target, check=True)


def baseline(work, rev):
    base = work / "base"
    base.mkdir()
    with sp.Popen(["git", "archive", rev, "Package.swift", "Package.resolved", "Resources", "Scripts", "Sources",
                   "Tests"], cwd=PROJECT, stdout=sp.PIPE) as archive:
        sp.run(["tar", "-x", "-C", base], stdin=archive.stdout, check=True)
        if archive.wait():
            raise RuntimeError("git archive failed")
    dependencies(base)
    build(base)


def prepare_source(work):
    src = work / "pilot"
    src.mkdir()
    for item in ["Package.swift", "Package.resolved"]:
        shutil.copy(PROJECT / item, src / item)
    for directory in ["Sources", "Tests"]:
        shutil.copytree(PROJECT / directory, src / directory)
    dependencies(src)
    identifier = "com.spacehelper.MonitorQA." + uuid.uuid4().hex
    (work / "id").write_text(identifier)
    replace(src / "Sources/SpaceHelperProtocol/MonitorProtocol.swift", '"com.spacehelper.MonitorPilot"', f'"{identifier}"')
    ui = src / "Sources/SpaceHelperPilot"
    replace(ui / "Pilot.swift", "@main\nstruct Pilot", "struct Pilot")
    shutil.copy(Path(__file__).with_name("Driver.swift"), ui / "Driver.swift")
    return identifier


def sign(path, identifier):
    identity = os.environ.get("SIGN_IDENTITY", "SpaceHelper Local Signing")
    if identity == "-":
        raise ValueError("QA requires the project's stable certificate")
    sp.run(["codesign", "--force", "--options", "runtime", "--sign", identity, "--timestamp=none",
            "--identifier", identifier, path], check=True)


def variant(work, identifier, version):
    src = work / "pilot"
    products = src / ".build/release"
    driver = src / "Sources/SpaceHelperPilot/Driver.swift"
    label = identifier + ".monitor"
    if version > 1:
        replace(driver, f"static let build = {version - 1}", f"static let build = {version}")
    if version == 3:
        replace(src / "Sources/SpaceHelperProtocol/MonitorProtocol.swift", "static let engineBuild = 1",
                "static let engineBuild = 2")
    if version != 2:
        build(src, "--product", "space-helper-monitor")
    build(src, "--product", "space-helper-pilot")
    app = work / str(version) / NAME
    (app / EXE).parent.mkdir(parents=True)
    executable = AGENT
    (app / executable).parent.mkdir(parents=True)
    shutil.copy(products / EXE.name, app / EXE)
    if version == 2:
        original = work / "1" / NAME
        shutil.copy(original / read_agent(original, identifier)["BundleProgram"], app / executable)
    else:
        shutil.copy(products / AGENT.name, app / executable)
        sign(app / executable, label)
    info = dict(CFBundleDisplayName="Monitor QA", CFBundleExecutable=EXE.name, CFBundleIdentifier=identifier,
                CFBundleName="Monitor QA", CFBundlePackageType="APPL", CFBundleVersion=str(version),
                CFBundleShortVersionString=f"0.0.{version}", LSMinimumSystemVersion="14.0")
    (app / "Contents/Info.plist").write_bytes(plistlib.dumps(info))
    write_job(app, identifier, "monitor")
    sign(app, identifier)
    sp.run(["codesign", "--verify", "--deep", "--strict", app], check=True)


def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def variants(work):
    identifier = prepare_source(work)
    for version in range(1, 4):
        variant(work, identifier, version)
    apps = [work / str(v) / NAME for v in (1, 2, 3)]
    agents = [digest(app / read_agent(app, identifier)["BundleProgram"]) for app in apps]
    assert agents[0] == agents[1] != agents[2]
    assert digest(work / "1" / NAME / EXE) != digest(work / "2" / NAME / EXE)
    return identifier
