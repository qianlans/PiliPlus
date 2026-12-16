"""Prepare and verify matching APK / AltStore Classic IPA for the BTR fork."""
import datetime
import hashlib
import json
import os
from pathlib import Path
import plistlib
import re
import subprocess
import sys
import zipfile
from xml.parsers.expat import ExpatError

REPO = "qianlans/PiliPlus"
BUNDLE = "com.example.piliplus.btr"
CERT = "d7f1dae3aa3e86de18de0a7ec55a82cb95ffacd403e78e2d34161cc033becb0d"
DIST = Path("dist")
CONFIG = Path(__file__).with_name("release.json")
PREFIX = "Payload/Runner.app/"


def require(ok, message):
    if not ok:
        raise ValueError(message)


def run(*cmd):
    return subprocess.check_output(cmd, text=True).strip()


def write(path, obj):
    path.write_text(json.dumps(obj, indent=2, ensure_ascii=False) + "\n", encoding="utf8")


def digest(path):
    with path.open("rb") as f:
        h = hashlib.sha256()
        for chunk in iter(lambda: f.read(1048576), b""):
            h.update(chunk)
        return h.hexdigest()


def validate(cfg, pubspec):
    tag, code = cfg["tag"], cfg["build"]
    match = re.fullmatch(r"(\d+\.\d+\.\d+)-btr\.([1-9]\d*)", tag)
    require(match and re.search(r"^version:\s*" + re.escape(match[1]) + r"\+\d+\s*$",
                                pubspec, re.M), "BTR tag differs from pubspec version")
    require(type(code) is int and 56552 < code <= 2100000000, "invalid build number")
    return match[1]


def metadata():
    cfg = json.loads(CONFIG.read_text())
    cfg["version"] = validate(cfg, Path("pubspec.yaml").read_text())
    cfg["commit"] = run("git", "rev-parse", "HEAD")
    require(cfg["commit"] == os.environ["GITHUB_SHA"], "checkout SHA mismatch")
    require(os.environ["GITHUB_REPOSITORY"] == REPO, "wrong repository")
    return cfg


def check_tag(cfg):
    require(os.environ["GITHUB_EVENT_NAME"] == "push" and
            os.environ["GITHUB_REF"] == "refs/tags/" + cfg["tag"] and
            os.environ.get("GITHUB_REF_PROTECTED") == "true", "not a protected release tag")
    branch = "refs/remotes/origin/btr/" + cfg["version"]
    require(run("git", "rev-parse", branch) == cfg["commit"], "tag must be at BTR branch tip")
    require(run("git", "rev-parse", "refs/tags/" + cfg["tag"] + "^{}") == cfg["commit"],
            "tag SHA mismatch")


def prepare(cfg):
    if os.environ["GITHUB_EVENT_NAME"] == "push" and os.environ["GITHUB_REF"].startswith("refs/tags/"):
        check_tag(cfg)
    # Use the identical fork tag for both Dart builds. iOS native version must stay numeric.
    write(Path("pili_release.json"), {
        "pili.name": cfg["tag"], "pili.code": cfg["build"], "pili.hash": cfg["commit"],
        "pili.time": int(run("git", "show", "-s", "--format=%ct", "HEAD")),
    })
    with open(os.environ["GITHUB_ENV"], "a", encoding="utf8") as f:
        for key, field in (("BTR_TAG", "tag"), ("BTR_CODE", "build"), ("BTR_VERSION", "version")):
            print(key + "=" + str(cfg[field]), file=f)


def check_android(cfg, badging, certs, release):
    attrs = dict(re.findall(r"(\w+)='([^']*)'", badging.splitlines()[0]))
    require(attrs.get("name") == BUNDLE and attrs.get("versionCode") == str(cfg["build"]) and
            attrs.get("versionName") == cfg["tag"], "APK identity/version mismatch")
    require("application-label:'PiliPlus BTR'" in badging, "wrong APK label")
    fingerprints = sorted(set(re.findall(
        r"^(?:Signer #\d+|V[\d.]+ Signer):? certificate SHA-256 digest: *([a-f0-9]{64})$",
        certs, re.M | re.I)))
    require(len(fingerprints) == 1 and (fingerprints[0].lower() == CERT) == release,
            "unexpected APK signing certificate")
    return fingerprints[0].lower()


def inspect_apk(cfg, apk, release):
    tools = Path(os.environ["ANDROID_HOME"]) / "build-tools"
    candidates = [p for p in tools.iterdir() if (p / "apksigner").is_file() and (p / "aapt").is_file()]
    sdk = max(candidates, key=lambda p: tuple(map(int, re.findall(r"\d+", p.name))))
    with zipfile.ZipFile(apk) as z:
        require("lib/arm64-v8a/libapp.so" in z.namelist() and z.testzip() is None, "bad arm64 APK")
    return check_android(cfg, run(sdk / "aapt", "dump", "badging", apk),
                         run(sdk / "apksigner", "verify", "--print-certs", apk), release)


def entitlements():
    # Apple's --xml output is a plist, unlike the raw entitlement blob.
    result = subprocess.run(
        ["codesign", "-d", "--entitlements", "-", "--xml", PREFIX.rstrip("/")],
        capture_output=True, env={**os.environ, "LC_ALL": "C"},
    )
    payload = result.stdout.strip()
    if result.returncode:
        unsigned = re.fullmatch(rb"[^\r\n]+: code object is not signed at all", result.stderr.strip())
        require(not payload and unsigned is not None, "cannot inspect Runner signature")
        return []
    if not payload:
        return []  # Signed but no entitlement data.
    try:
        rights = plistlib.loads(result.stdout, fmt=plistlib.FMT_XML)
    except (plistlib.InvalidFileException, ExpatError, ValueError) as exc:
        raise ValueError("invalid Runner entitlements plist") from exc
    require(isinstance(rights, dict), "Runner entitlements must be a plist dictionary")
    return sorted(rights)


def inspect_ipa(cfg, ipa):
    with zipfile.ZipFile(ipa) as z:
        names = z.namelist()
        require(z.testzip() is None and len(names) == len(set(names)), "corrupt IPA")
        require(all(n.startswith(PREFIX) and ".." not in n.split("/") and ".appex/" not in n
                    and not n.endswith(".mobileprovision") for n in names), "unexpected IPA contents")
        info = plistlib.loads(z.read(PREFIX + "Info.plist"))
        for path in ("Runner", "Frameworks/App.framework/App", "Frameworks/Flutter.framework/Flutter"):
            require(z.getinfo(PREFIX + path).file_size > 0, "missing iOS binary")
    require(info["CFBundleIdentifier"] == BUNDLE and info["CFBundleDisplayName"] == "PiliPlus BTR"
            and info["CFBundleVersion"] == str(cfg["build"])
            and info["CFBundleShortVersionString"] == cfg["version"], "IPA identity/version mismatch")
    return info


def altstore(cfg, ipa, info, rights):
    require(rights == [], "review new entitlements before distribution")
    permissions = {k: v for k, v in info.items() if "UsageDescription" in k}
    icon = "ios/Runner/Assets.xcassets/AppIcon.appiconset/Icon-App-1024x1024@1x.png"
    return {"name": "PiliPlus BTR", "identifier": BUNDLE + ".source", "apps": [{
        "name": info["CFBundleDisplayName"], "bundleIdentifier": info["CFBundleIdentifier"],
        "developerName": "qianlans", "localizedDescription": "Unofficial PiliPlus BTR fork (GPL-3.0).",
        "iconURL": f"https://raw.githubusercontent.com/{REPO}/{cfg['commit']}/{icon}",
        "appPermissions": {"entitlements": rights, "privacy": permissions},
        "versions": [{
            "version": info["CFBundleShortVersionString"], "buildVersion": info["CFBundleVersion"],
            "marketingVersion": cfg["tag"],
            "minOSVersion": info["MinimumOSVersion"], "size": ipa.stat().st_size,
            "date": datetime.datetime.now(datetime.timezone.utc).date().isoformat(),
            "downloadURL": f"https://github.com/{REPO}/releases/download/{cfg['tag']}/{ipa.name}",
        }],
    }]}


def main(mode):
    cfg = metadata()
    if mode == "prepare":
        return prepare(cfg)
    base = f"PiliPlus_android_{cfg['tag']}_arm64-v8a"
    test_apk = DIST / (base + "_DEBUG-SIGNED-NOT-UPGRADABLE.apk")
    ipa = DIST / f"PiliPlus_ios_{cfg['tag']}.ipa"
    if mode in ("android", "ios"):
        asset = test_apk if mode == "android" else ipa
        record = {**cfg, "asset": asset.name, "sha256": digest(asset)}
        if mode == "android":
            record["certificate"] = inspect_apk(cfg, asset, False)
        else:
            inspect_ipa(cfg, ipa)
            record["entitlements"] = entitlements()
        return write(DIST / (mode + ".json"), record)
    require(mode in ("collect", "release"), "unknown mode")
    for platform, asset in (("android", test_apk), ("ios", ipa)):
        record = json.loads((DIST / (platform + ".json")).read_text())
        require(all(record.get(k) == v for k, v in cfg.items()) and record["asset"] == asset.name
                and record["sha256"] == digest(asset), "mismatched build or altered asset")
    release = mode == "release"
    if release:
        check_tag(cfg)
    apk = DIST / (base + ".apk") if release else test_apk
    cert = inspect_apk(cfg, apk, release)
    rights = json.loads((DIST / "ios.json").read_text())["entitlements"]
    source = altstore(cfg, ipa, inspect_ipa(cfg, ipa), rights)
    artifacts = [apk, ipa, DIST / "provenance.json"]
    if release:
        test_apk.unlink()
        write(DIST / "altstore.json", source)
        artifacts.append(DIST / "altstore.json")
    write(DIST / "provenance.json", {**cfg, "repository": REPO, "run": os.environ["GITHUB_RUN_ID"],
                                   "androidSigner": cert, "candidate": not release, "bundle": BUNDLE})
    (DIST / "SHA256SUMS.txt").write_text("".join(f"{digest(p)}  {p.name}\n" for p in artifacts))


if __name__ == "__main__":
    main(sys.argv[1])
