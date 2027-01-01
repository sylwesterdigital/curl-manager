"""Offline UI wiring checks. Real native UI rendering requires macOS."""
from pathlib import Path
import unittest

ROOT = Path(__file__).resolve().parents[1] / "CurlManager/Sources"

class DashboardTests(unittest.TestCase):
    def test_clipboard_only_explicit_dashboard_paste(self):
        main = (ROOT / "main.swift").read_text()
        self.assertIn('action: #selector(pasteTransferOrText(_:)), keyEquivalent: "v"', main)
        paste = main.split("private func pasteTransferOrText", 1)[1].split("@objc private func showCompactWindow", 1)[0]
        self.assertIn("activeWindow === window || activeWindow === compactWindow", paste)
        self.assertIn("activeWindow.attachedSheet == nil", paste)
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

    def test_shared_live_search_sort_filter(self):
        dashboard = (ROOT / "Dashboard.swift").read_text()
        model = (ROOT / "TransferList.swift").read_text()
        self.assertEqual(dashboard.count("TransferList.visible(store, settings: settings)"), 2)
        self.assertEqual(dashboard.count("ForEach(rows)"), 2)
        self.assertNotIn("ForEach(groups)", dashboard)
        self.assertIn('TextField("Search transfers", text: $settings.query)', dashboard)
        self.assertIn("settings.reversed.toggle()", dashboard)
        self.assertIn("localizedStandardCompare", model)
        self.assertIn(".caseInsensitive, .diacriticInsensitive", model)
        self.assertIn("measurements[left.id]?.fraction", model)
        self.assertIn("measurements[left.id]?.speedBytes", model)
        self.assertIn("case (nil, _): return .orderedDescending", model)

    def test_separate_compact_window_and_theme(self):
        main = (ROOT / "main.swift").read_text()
        dashboard = (ROOT / "Dashboard.swift").read_text()
        self.assertIn("private var compactWindow: NSWindow?", main)
        self.assertIn("rootView: CompactDashboard(", main)
        self.assertIn('setFrameAutosaveName("curl-manager-mini-window")', main)
        compact = dashboard.split("struct CompactDashboard: View", 1)[1].split("struct TransferRow:", 1)[0]
        self.assertIn("TransferRow(job: job, store: store, compact: true)", compact)
        self.assertIn("LazyVStack(spacing: 2)", compact)
        self.assertIn(".frame(height: 25)", dashboard)
        self.assertIn("if compact { compactSummary } else { summary }", dashboard)
        self.assertIn("settings.$appearance.sink", main)
        self.assertIn("NSApp.appearance = nil", main)
        self.assertIn("NSAppearance(named: .aqua)", main)
        self.assertIn("NSAppearance(named: .darkAqua)", main)

if __name__ == "__main__":
    unittest.main()
