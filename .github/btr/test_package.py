import plistlib
import tempfile
import unittest
import zipfile
from pathlib import Path
from unittest.mock import patch

import package as p


class PackagingTest(unittest.TestCase):
    def setUp(self):
        self.cfg = dict(tag="2.2.1-btr.3", build=56553, commit="a" * 40, version="2.2.1")

    def test_metadata(self):
        for args in [dict(build=56552), dict(tag="2.2.2-btr.1"), dict(tag="2.2.1-btr.3-rc")]:
            with self.assertRaises(ValueError):
                p.validate({**self.cfg, **args}, "version: 2.2.1+1")
        self.assertEqual(p.validate(self.cfg, "version: 2.2.1+1"), "2.2.1")

    def test_tag_gate(self):
        with patch.dict(p.os.environ, GITHUB_EVENT_NAME="push", GITHUB_REF="refs/tags/2.2.1-btr.3",
                        GITHUB_REF_PROTECTED="false"), patch.object(p, "run") as command:
            with self.assertRaises(ValueError):
                p.check_tag(self.cfg)
            command.assert_not_called()
            p.os.environ["GITHUB_REF_PROTECTED"] = "true"
            command.return_value = "b" * 40
            with self.assertRaises(ValueError):
                p.check_tag(self.cfg)
            command.return_value = self.cfg["commit"]
            p.check_tag(self.cfg)

    def test_debug_key_never_released(self):
        meta = ("package: name='com.example.piliplus.btr' versionCode='56553' "
                "versionName='2.2.1-btr.3'\napplication-label:'PiliPlus BTR'")
        cert = "Signer #1 certificate SHA-256 digest: " + p.CERT
        debug = cert.replace(p.CERT, "1" * 64)
        p.check_android(self.cfg, meta, cert, True)
        p.check_android(self.cfg, meta, cert.replace('Signer #1', 'V2 Signer:'), True)
        p.check_android(self.cfg, meta, debug, False)
        for info, keys in [(meta, debug), (meta.replace(".btr'", "'"), cert),
                           (meta, cert + "\n" + debug), (meta.replace("56553", "56552"), cert)]:
            with self.assertRaises(ValueError):
                p.check_android(self.cfg, info, keys, True)

    def test_altstore_uses_real_plist(self):
        info = dict(CFBundleIdentifier=p.BUNDLE, CFBundleDisplayName="PiliPlus BTR",
                    CFBundleVersion="56553", CFBundleShortVersionString="2.2.1",
                    MinimumOSVersion="14.0", NSCameraUsageDescription="Camera")
        with tempfile.TemporaryDirectory() as d:
            ipa = Path(d) / "PiliPlus_ios_2.2.1-btr.3.ipa"
            with zipfile.ZipFile(ipa, "w") as z:
                z.writestr(p.PREFIX + "Info.plist", plistlib.dumps(info, fmt=plistlib.FMT_BINARY))
                for path in ("Runner", "Frameworks/App.framework/App", "Frameworks/Flutter.framework/Flutter"):
                    z.writestr(p.PREFIX + path, b"test")
            app = p.altstore(self.cfg, ipa, p.inspect_ipa(self.cfg, ipa), [])["apps"][0]
            self.assertEqual(app["appPermissions"]["privacy"], {"NSCameraUsageDescription": "Camera"})
            self.assertEqual(app["versions"][0]["buildVersion"], "56553")
            self.assertEqual(app["versions"][0]["marketingVersion"], "2.2.1-btr.3")
            self.assertTrue(app["versions"][0]["downloadURL"].endswith("/2.2.1-btr.3/" + ipa.name))
            with self.assertRaises(ValueError):
                p.altstore(self.cfg, ipa, info, ["unexpected"])
            with self.assertRaises(ValueError):
                p.inspect_ipa({**self.cfg, "build": 56554}, ipa)
            with zipfile.ZipFile(ipa, "a") as z:
                z.writestr(p.PREFIX + "PlugIns/Widget.appex/Info.plist", b"extra")
            with self.assertRaises(ValueError):
                p.inspect_ipa(self.cfg, ipa)
