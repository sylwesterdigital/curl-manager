"""Offline UI wiring checks. Real native UI rendering requires macOS."""
from pathlib import Path
import unittest

ROOT = Path(__file__).resolve().parents[1] / "CurlManager/Sources"

class DashboardTests(unittest.TestCase):
    def test_clipboard_only_explicit_dashboard_paste(self):
        main = (ROOT / "main.swift").read_text()
        self.assertIn('action: #selector(pasteTransferOrText(_:)), keyEquivalent: "v"', main)
        paste = main.split("private func pasteTransferOrText", 1)[1].split("@objc private func showWindow", 1)[0]
        self.assertIn("NSApp.keyWindow === window", paste)
        self.assertIn("window.attachedSheet == nil", paste)
        self.assertIn("NSApp.modalWindow == nil", paste)
        self.assertIn('NSApp.sendAction(NSSelectorFromString("paste:")', paste)
        self.assertIn("NSPasteboard.general.string", paste)
        self.assertIn("CurlCommand.clipboardCommand(text)", paste)
        self.assertIn("post(name: .newTransfer, object: command)", paste)
        self.assertNotIn("store.add", paste)

    def test_prefill_draft_and_keep_explicit_start(self):
        dashboard = (ROOT / "Dashboard.swift").read_text()
        self.assertIn("initialCommand: draftCommand", dashboard)
        self.assertIn("notification.object as? String", dashboard)
        self.assertIn("State(initialValue: initialCommand)", dashboard)
        self.assertIn("State(initialValue: store.directory)", dashboard)
        add = dashboard.split("struct AddTransfer: View", 1)[1]
        self.assertLess(add.index('Button("Start")'), add.index("try store.add(command"))

    def test_compact_row_actions_and_progress_background(self):
        dashboard = (ROOT / "Dashboard.swift").read_text()
        menu = dashboard.split("private var actionsMenu: some View", 1)[1].split("private var hasNotice", 1)[0]
        for label in ('Button("Pause")', 'Button("Resume")', 'Button("Move & Resume…")', 'Button("Retry Move")', 'Button("Reconnect source…")'):
            self.assertIn(label, menu)
        summary = dashboard.split("private var summary: some View", 1)[1].split("private var detailsPanel", 1)[0]
        self.assertIn(".background(TransferProgressSurface(fraction: fraction, tint: tint))", summary)
        self.assertIn("actionsMenu", summary)
        self.assertNotIn("store.stop(", summary)
        self.assertNotIn("pickMove(", summary)
        self.assertIn("fraction == nil && job.status.active", summary)
        surface = dashboard.split("private struct TransferProgressSurface", 1)[1].split("struct RecoverTransfer", 1)[0]
        self.assertIn("geometry.size.width * CGFloat", surface)
        self.assertIn("accessibilityReduceMotion", surface)

if __name__ == "__main__":
    unittest.main()
