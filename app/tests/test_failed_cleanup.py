"""Offline tests for quarantine, successor validation, and transaction safety."""
import json
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from test_watcher import load_watcher

PROJECT=Path(__file__).resolve().parents[2]

class FailedCleanupTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.fixtures=tempfile.TemporaryDirectory()
        folder=Path(cls.fixtures.name).resolve()
        subprocess.run([sys.executable,str(PROJECT/"app/scripts/package-update.py"),"--output",str(folder)],check=True,stdout=subprocess.DEVNULL)
        cls.package=next(folder.glob("*.zip"))
    @classmethod
    def tearDownClass(cls):
        cls.fixtures.cleanup()
    def setUp(self):
        self.tmp=tempfile.TemporaryDirectory()
        # macOS TMPDIR is commonly /var/folders (alias of /private/var).
        # Exercise the same alias explicitly on every platform. The watcher
        # intentionally resolves ROOT before checking queued-file ownership.
        work=Path(self.tmp.name).resolve()
        self.root=work/"repository"
        self.root.mkdir()
        alias=work/"repository-alias"
        alias.symlink_to(self.root,target_is_directory=True)
        self.w=load_watcher(alias)
        git=self.w["git"]
        git("init","-b","main");git("config","user.name","Cleanup test");git("config","user.email","test@example.invalid")
        git("remote","add","origin",self.w["REMOTE"])
        (self.root/"README.md").write_text("# curl-manager\n")
        git("add","README.md");git("commit","-m","initial")
        self.w["init_local"]()
        self.w["remote_tag_commit"]=lambda tag:None
        self.w["release_view"]=lambda tag:None
        self.w["stable"]=lambda path:True
        self.path=self.root/"updates"/self.package.name
        self.path.write_bytes(self.package.read_bytes())
        self.sha=self.w["digest"](self.path)
        self.version=self.w["NAMES"].fullmatch(self.path.name).group(1)
        self.job=self.root/".curl-manager-release/jobs"/("v"+self.version+"-"+self.sha[:16])
        self.job.mkdir()
        self.w["write_json"](self.job/"transaction.json",
            {"version":self.version,"zip_sha256":self.sha,"phase":"validated","base":self.w["head"]()})
        (self.job/"build.log").write_text("Swift build failed\n")
    def tearDown(self):self.tmp.cleanup()
    def test_clean_preserves_job_and_archive(self):
        failures={self.sha:"Swift compiler error"}
        self.w["write_json"](self.root/".curl-manager-release/failures.json",failures)
        self.assertEqual(self.w["clean_failed_queue"](failures),0)
        self.assertFalse(self.path.exists());self.assertEqual(failures,{})
        dest=self.root/"updates/failed"/self.job.name/self.path.name
        self.assertEqual(dest.read_bytes(),self.package.read_bytes())
        self.assertTrue((dest.parent/"failure.json").is_file())
        self.assertEqual((self.job/"build.log").read_text(),"Swift build failed\n")
        self.assertEqual(json.loads((self.job/"transaction.json").read_text())["phase"],"validated")
        self.assertFalse(self.w["candidates"]())
    def test_refuses_recovery_phases(self):
        for phase in ("built","applying","committed","pushed","published"):
            with self.subTest(phase=phase):
                transaction=json.loads((self.job/"transaction.json").read_text())
                transaction["phase"]=phase;self.w["write_json"](self.job/"transaction.json",transaction)
                with self.assertRaises(self.w["Failure"]):
                    self.w["quarantine_failed"](self.path,self.sha,"failure")
                self.assertTrue(self.path.exists())
    def test_refuses_local_tag(self):
        self.w["git"]("tag","v"+self.version)
        with self.assertRaises(self.w["Failure"]):self.w["quarantine_failed"](self.path,self.sha,"failure")
    def test_refuses_remote_tag(self):
        self.w["remote_tag_commit"]=lambda tag:"b"*40
        with self.assertRaises(self.w["Failure"]):self.w["quarantine_failed"](self.path,self.sha,"failure")
    def test_refuses_existing_release(self):
        self.w["release_view"]=lambda tag:{"isDraft":True}
        with self.assertRaises(self.w["Failure"]):self.w["quarantine_failed"](self.path,self.sha,"failure")
    def test_refuses_changed_head(self):
        self.w["git"]("commit","--allow-empty","-m","manual change")
        with self.assertRaises(self.w["Failure"]):self.w["quarantine_failed"](self.path,self.sha,"failure")
    def test_alias_root_is_canonical(self):
        self.assertEqual(self.w["ROOT"],self.root)
        self.assertEqual(self.w["UPDATES"],self.path.parent)
        self.assertEqual(self.w["candidates"](),[self.path])
    def test_refuses_symlink_zip(self):
        original=self.path.with_name("original.zip")
        self.path.rename(original)
        self.path.symlink_to(original)
        with self.assertRaisesRegex(self.w["Failure"],"ordinary queued release ZIPs"):
            self.w["quarantine_failed"](self.path,self.sha,"failure")
        self.assertTrue(self.path.is_symlink())
        self.assertTrue(original.is_file())
    def test_refuses_changed_zip(self):
        self.path.write_bytes(b"replacement")
        with self.assertRaises(self.w["Failure"]):self.w["quarantine_failed"](self.path,self.sha,"failure")
    def test_failed_before_staging(self):
        (self.job/"transaction.json").unlink()
        dest=self.w["quarantine_failed"](self.path,self.sha,"invalid manifest")
        self.assertTrue(dest.is_file())
    def test_newer_verified_required(self):
        major,minor,patch=map(int,self.version.split("."))
        successor=self.root/"updates"/f"CURL_MANAGER_RELEASE_v{major}.{minor}.{patch+1}.zip"
        successor.write_bytes(b"fixture")
        original=self.w["validate_zip"]
        try:
            def good(path):
                if path==successor:
                    return {"version":f"{major}.{minor}.{patch+1}","build":1000000}
                return original(path)
            self.w["validate_zip"]=good
            self.assertEqual(self.w["newer_verified"](self.path),successor.name)
            def invalid(path):
                if path==successor:raise self.w["Failure"]("invalid candidate")
                return original(path)
            self.w["validate_zip"]=invalid
            self.assertIsNone(self.w["newer_verified"](self.path))
            def low_build(path):
                if path==successor:return {"version":f"{major}.{minor}.{patch+1}","build":1}
                return original(path)
            self.w["validate_zip"]=low_build
            self.assertIsNone(self.w["newer_verified"](self.path))
        finally:self.w["validate_zip"]=original

if __name__=="__main__":unittest.main()
