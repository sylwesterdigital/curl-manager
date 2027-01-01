"""Static project inventory and release gate checks (no Apple credentials)."""
import plistlib
import re
import unittest
from pathlib import Path
import xml.etree.ElementTree as ET

ROOT=Path(__file__).resolve().parents[1]
class ProjectTests(unittest.TestCase):
    def test_project_tracks_every_swift_source(self):
        project=(ROOT/"CurlManager.xcodeproj/project.pbxproj").read_text()
        refs=set(re.findall(r"lastKnownFileType = sourcecode.swift; path = ([A-Za-z]+\.swift);",project))
        self.assertEqual(refs,{p.name for p in (ROOT/"CurlManager/Sources").glob("*.swift")})
        ids=set(re.findall(r"(?m)^\s*([A-F0-9]{24})\b[^\n]* = \{",project))
        mentions=set(re.findall(r"\b[A-F0-9]{24}\b",project))
        self.assertEqual(ids,mentions)
        self.assertIn("Resources/CurlManager.icns", project)
        self.assertTrue((ROOT/"CurlManager/Resources/CurlManager.icns").is_file())
    def test_bundle_and_scheme(self):
        plist=plistlib.loads((ROOT/"CurlManager/Info.plist").read_bytes())
        self.assertEqual(plist["CFBundleIdentifier"],"$(PRODUCT_BUNDLE_IDENTIFIER)")
        self.assertEqual(plist["CFBundleDisplayName"],"curl-manager")
        self.assertIn("com.sylwesterdigital.curl-manager",(ROOT/"Version.xcconfig").read_text())
        scheme=ET.parse(ROOT/"CurlManager.xcodeproj/xcshareddata/xcschemes/CurlManager.xcscheme")
        self.assertTrue(all(x.get("BuildableName")=="CurlManager.app" for x in scheme.iter("BuildableReference")))
    def test_native_checks_before_publication(self):
        script=(ROOT/"scripts/build-release.sh").read_text()
        self.assertLess(script.index('"$exe" --self-test'),script.index('notarize()'))
        self.assertLess(script.index('native-integration.py" --executable "$exe"'),script.index('notarize()'))
        watcher=(ROOT.parent/"watch-updates.sh").read_text()
        self.assertLess(watcher.index('file_check(artifacts,ver,source,checked);phase("built")'),watcher.index('git("commit","-m"'))
if __name__=="__main__": unittest.main()
