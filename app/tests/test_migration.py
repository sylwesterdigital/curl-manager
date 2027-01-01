"""Offline one-time bridge tests. No real processes are signalled."""
import importlib.util
import json
import os
import struct
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

ROOT=Path(__file__).resolve().parents[1]
spec=importlib.util.spec_from_file_location("migration",ROOT/"scripts/migrate-active.py")
migration=importlib.util.module_from_spec(spec);spec.loader.exec_module(migration)

class MigrationTests(unittest.TestCase):
    def test_exact_mac_argument_record(self):
        args=["/usr/bin/curl",*migration.PREFIX,"--header","Authorization: Bearer abc a'b","--output","/tmp/file name.zip","--url","https://example.org/file?key=abc&foo=bar"]
        data=struct.pack("i",len(args))+b"/usr/bin/curl\0\0\0"+b"\0".join(x.encode() for x in args)+b"\0SOME_ENV=secret\0"
        self.assertEqual(migration.parse_procargs(data),args)
        self.assertEqual(migration.manager_args(args),args[1:])
    def test_reject_arbitrary_curl(self):
        with self.assertRaises(migration.Failure):migration.manager_args(["curl","https://example.org"])
    def test_copy_recovery_and_collision(self):
        with tempfile.TemporaryDirectory() as tmp:
            folder=Path(tmp);source=folder/"source";dest=folder/"dest"
            source.write_bytes(b"partial downloads"*1024)
            n,before=migration.copy_verified(source,dest)
            self.assertEqual(n,len(source.read_bytes()));self.assertEqual(source.read_bytes(),dest.read_bytes())
            self.assertEqual(migration.copy_verified(source,dest)[0],n)
            dest.write_bytes(b"other data")
            with self.assertRaises(migration.Failure):migration.copy_verified(source,dest)
            self.assertEqual(dest.read_bytes(),b"other data")
            self.assertTrue(source.exists())
    def test_private_atomic_state(self):
        with tempfile.TemporaryDirectory() as tmp:
            p=Path(tmp)/"handoff.json";migration.write_state(p,{"ready":False})
            self.assertEqual(p.stat().st_mode&0o777,0o600);self.assertEqual(json.loads(p.read_text()),{"ready":False})
    def test_bridge_moves_after_stop_and_journals(self):
        with tempfile.TemporaryDirectory() as tmp:
            root=Path(tmp);source=root/"original.bin";source.write_bytes(b"verified data")
            target=root/"portable";target.mkdir();dest=target/source.name
            handoff=root/"handoff.json";entry=dict(id="test",pid=10,source=str(source),destination=str(dest),stage="captured")
            state=dict(format=1,ready=False,folder=str(target),device=target.stat().st_dev,entries=[entry])
            checks=iter([True,False,False])
            with patch.object(migration,"HANDOFF",handoff),patch.object(migration,"same_process",side_effect=lambda _:next(checks,False)),patch.object(migration.os,"kill") as kill,patch.object(migration,"history_completed",return_value=False):
                migration.migrate([entry],state,target)
            kill.assert_called_once();self.assertFalse(source.exists());self.assertEqual(dest.read_bytes(),b"verified data")
            self.assertTrue(json.loads(handoff.read_text())["ready"])
    def test_checkpoint_keeps_existing_partial_at_same_path(self):
        with tempfile.TemporaryDirectory() as tmp:
            root=Path(tmp);source=root/"original.bin";source.write_bytes(b"partial data")
            handoff=root/"handoff.json"
            entry=dict(id="test",pid=10,source=str(source),destination=str(source),device=root.stat().st_dev,stage="stopped")
            state=dict(format=1,ready=False,folder=str(root),device=root.stat().st_dev,entries=[entry])
            with patch.object(migration,"HANDOFF",handoff),patch.object(migration,"copy_verified") as copy:
                migration.migrate([entry],state,root)
            copy.assert_not_called()
            self.assertEqual(source.read_bytes(),b"partial data")
            self.assertEqual(entry["size"],len(b"partial data"))
            self.assertTrue(json.loads(handoff.read_text())["ready"])
    def test_source_retained_if_copy_fails(self):
        with tempfile.TemporaryDirectory() as tmp:
            root=Path(tmp);source=root/"original.bin";source.write_bytes(b"partial data")
            target=root/"portable";target.mkdir();dest=target/source.name;dest.write_bytes(b"unrelated")
            handoff=root/"handoff.json"
            entry=dict(id="test",pid=10,source=str(source),destination=str(dest),stage="stopped")
            state=dict(format=1,ready=False,folder=str(target),device=target.stat().st_dev,entries=[entry])
            with patch.object(migration,"HANDOFF",handoff),self.assertRaises(migration.Failure):
                migration.migrate([entry],state,target)
            self.assertEqual(source.read_bytes(),b"partial data");self.assertEqual(dest.read_bytes(),b"unrelated")
if __name__=="__main__":unittest.main()
