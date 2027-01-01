"""Offline UI wiring checks. Real native UI rendering requires macOS."""
from pathlib import Path
import unittest

ROOT = Path(__file__).resolve().parents[1] / "CurlManager/Sources"

class DashboardTests(unittest.TestCase):
    def test_clipboard_only_explicit_dashboard_paste(self):
        main = (ROOT / "main.swift").read_text()
        self.assertIn('action: #selector(pasteTransferOrText(_:)), keyEquivalent: "v"', main)
        paste = main.split("private func pasteTransferOrText", 1)[1].split("@objc private func toggleCompactMode", 1)[0]
        self.assertIn("activeWindow === window", paste)
        self.assertNotIn("compactWindow", paste)
        self.assertLess(paste.index("CurlCommand.clipboardCommand(text)"), paste.index("showFullWindow()"))
        self.assertLess(paste.index("showFullWindow()"), paste.index("post(name: .newTransfer, object: command)"))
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

    def test_compact_toggles_the_same_window_and_restores_frame(self):
        main = (ROOT / "main.swift").read_text()
        dashboard = (ROOT / "Dashboard.swift").read_text()
        model = (ROOT / "TransferList.swift").read_text()
        self.assertEqual(main.count("NSWindow(contentRect:"), 1)
        self.assertEqual(main.count("NSHostingController(rootView:"), 1)
        self.assertNotIn("compactWindow", main)
        self.assertIn("@Published var compactMode = false", model)
        self.assertIn("if settings.compactMode {", dashboard)
        self.assertIn("CompactDashboard(store: store, settings: settings, openFull: toggleCompact)", dashboard)
        self.assertIn("fullDashboard(rows: visible)", dashboard)
        toggle = main.split("private func setCompactMode", 1)[1].split("private func showFullWindow", 1)[0]
        collapse, expand = toggle.split("if compact {", 1)[1].split("} else {", 1)
        self.assertLess(collapse.index("fullFrame = window.frame"), collapse.index("window.setFrame(target"))
        self.assertLess(collapse.index("window.saveFrame(usingName:"), collapse.index('window.setFrameAutosaveName("")'))
        self.assertLess(collapse.index('window.setFrameAutosaveName("")'), collapse.index("window.setFrame(target"))
        self.assertIn("NSSize(width: 330, height: 100)", collapse)
        self.assertIn("settings.compactMode = true", collapse)
        self.assertIn("settings.compactMode = false", expand)
        self.assertIn("NSSize(width: 700, height: 260)", expand)
        self.assertLess(expand.index("window.setFrame(previous"), expand.index("window.setFrameAutosaveName(fullFrameAutosaveName)"))
        self.assertIn("hosting.sizingOptions = []", main)
        self.assertIn("setCompactMode(!settings.compactMode)", main)
        self.assertNotIn("store.stop", toggle)
        self.assertNotIn("store.resume", toggle)
        self.assertIn("showFullWindow() else { return }", main.split("private func focusSearch()", 1)[1].split("private func showWindow()", 1)[0])
        self.assertIn("showFullWindow() else { return }", main.split("private func newTransfer()", 1)[1].split("#if", 1)[0])
        self.assertIn('title: "Compact Mode", action: #selector(toggleCompactMode)', main)
        self.assertIn("compactMenuItem?.state = compact ? .on : .off", main)

    def test_compact_strips_and_theme(self):
        main = (ROOT / "main.swift").read_text()
        dashboard = (ROOT / "Dashboard.swift").read_text()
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
