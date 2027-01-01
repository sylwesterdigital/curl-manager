"""Check source-level ordering of critical operations; macOS tests exercise behavior."""
from pathlib import Path
import unittest

ROOT = Path(__file__).resolve().parents[1] / "CurlManager/Sources"

class DurableStateTests(unittest.TestCase):
    def test_metadata_committed_before_launch(self):
        store = (ROOT / "Store.swift").read_text()
        start = store.split("private func startSpec", 1)[1].split("func restoreCommand", 1)[0]
        self.assertLess(start.index("try vault.save"), start.index("persist()"))
        self.assertLess(start.index("persist()"), start.index("launch(transfer.id"))
        launch = store.split("private func launch", 1)[1].split("private func consume", 1)[0]
        self.assertLess(launch.index("try checkVolume"), launch.index("try process.run()"))
        self.assertLess(launch.index("persist()"), launch.index("try process.run()"))

    def test_move_is_independent_of_command(self):
        store = (ROOT / "Store.swift").read_text()
        move = store.split("func move(_ id", 1)[1].split("func retryPendingMove", 1)[0]
        self.assertNotIn("restoreCommand", move)
        self.assertLess(move.index("$0.pendingMove = intent"), move.index("persist()"))
        self.assertLess(move.index("persist()"), move.index("stop(id)"))
        copy = store.split("private func beginMove", 1)[1].split("// The one-time bridge", 1)[0]
        self.assertLess(copy.index("$0.path = target.path"), copy.index("self.persist()"))
        self.assertLess(copy.index("self.persist()"), copy.index("self.fm.removeItem(at: original)"))
        self.assertLess(copy.index("self.fm.removeItem(at: original)"), copy.index("self.resume(id)"))

    def test_atomic_rename_is_journaled_and_exclusive(self):
        store = (ROOT / "Store.swift").read_text()
        move = store.split("private func beginMove", 1)[1].split("// The one-time bridge", 1)[0]
        self.assertLess(move.index("intent.renameSnapshot = try VerifiedMove.snapshot"), move.index("update(id) { $0.pendingMove = recorded }"))
        self.assertLess(move.index("update(id) { $0.pendingMove = recorded }"), move.index("persist()"))
        self.assertLess(move.index("persist()"), move.index("VerifiedMove.renameExclusive"))
        self.assertLess(move.index("VerifiedMove.renameExclusive"), move.index("VerifiedMove.copy"))
        migration = (ROOT / "Migration.swift").read_text()
        self.assertIn("Darwin.renamex_np(from, to, UInt32(4))", migration)
        self.assertIn("SHA-256 checksum mismatch", migration)
        self.assertIn("Source file identity, length or modification time changed", migration)
        self.assertIn("Destination copy contains", migration)

    def test_recovery_checks_range_and_bytes(self):
        source = (ROOT / "Migration.swift").read_text()
        self.assertIn("http.statusCode == 206", source)
        self.assertIn("Int64(interval[0]) == 0", source)
        self.assertIn("local == data", source)
        self.assertIn("received == requested", source)
        self.assertIn("dataTask.cancel()", source)

if __name__ == "__main__":
    unittest.main()
