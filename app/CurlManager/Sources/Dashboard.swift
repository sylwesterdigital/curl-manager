import SwiftUI
import AppKit

extension Notification.Name {
    static let newTransfer = Notification.Name("curl-manager.new-transfer")
    static let focusTransferSearch = Notification.Name("curl-manager.focus-search")
}

private func chooseFolder(_ current: URL) -> URL? {
    let panel = NSOpenPanel()
    panel.canChooseDirectories = true
    panel.canChooseFiles = false
    panel.allowsMultipleSelection = false
    panel.canCreateDirectories = true
    panel.directoryURL = current
    panel.prompt = "Choose"
    return panel.runModal() == .OK ? panel.url : nil
}
private func formattedSize(_ bytes: Int64) -> String {
    ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
}

struct Dashboard: View {
    @ObservedObject var store: TransferStore
    @ObservedObject var settings: TransferListSettings
    let toggleCompact: () -> Void
    @State private var adding = false
    @State private var draftCommand = ""
    @State private var confirmingClear = false
    @FocusState private var searchFocused: Bool

    private var visible: [Transfer] { TransferList.visible(store, settings: settings) }

    private func openNewTransfer(command: String = "") {
        guard !adding else { return }
        searchFocused = false
        draftCommand = command
        adding = true
    }

    private var toolbar: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text("Transfers").font(.headline)
                HStack(spacing: 6) {
                    Circle().fill(store.activeCount > 0 ? Color.green : Color.secondary).frame(width: 6, height: 6)
                    Text("\(store.activeCount) active · \(store.jobs.filter { $0.status == .completed }.count) complete")
                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }
            }
            Spacer()
            Menu {
                Picker("Appearance", selection: $settings.appearance) {
                    ForEach(TransferAppearance.allCases, id: \.self) { theme in
                        Label(theme.rawValue, systemImage: theme.icon).tag(theme)
                    }
                }
            } label: { Image(systemName: settings.appearance.icon) }
                .menuStyle(.borderlessButton).fixedSize()
                .help("Appearance").accessibilityLabel("Appearance")
            Button(action: toggleCompact) {
                Label("Compact", systemImage: "rectangle.stack")
            }.buttonStyle(.bordered).help("Switch to compact mode (⌘⇧M)")
                .accessibilityLabel("Switch to compact mode")
            Button { openNewTransfer() } label: {
                Label("New transfer", systemImage: "plus")
            }.buttonStyle(.borderedProminent).keyboardShortcut("n", modifiers: .command)
                .help("New transfer (⌘N) · Paste command into this window (⌘V)")
        }.padding(.horizontal, 12).padding(.vertical, 8)
    }

    private var searchAndSort: some View {
        HStack(spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Search transfers", text: $settings.query)
                    .textFieldStyle(.plain).focused($searchFocused)
                    .accessibilityLabel("Search transfers")
                    .onExitCommand { searchFocused = false }
                if !settings.query.isEmpty {
                    Button { settings.query = "" } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                    }.buttonStyle(.plain).help("Clear search").accessibilityLabel("Clear search")
                }
            }.padding(.horizontal, 8).padding(.vertical, 5)
                .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6)
                    .strokeBorder(searchFocused ? Color.accentColor : Color(nsColor: .separatorColor), lineWidth: searchFocused ? 1.5 : 0.75))
                .frame(minWidth: 145)
            Picker("Status", selection: $settings.filter) {
                ForEach(TransferFilter.allCases, id: \.self) { filter in Text(filter.rawValue).tag(filter) }
            }.pickerStyle(.menu).labelsHidden().frame(width: 115)
                .help("Filter by transfer status").accessibilityLabel("Filter by transfer status")
            Picker("Sort by", selection: $settings.sort) {
                ForEach(TransferSort.allCases, id: \.self) { sort in Text(sort.rawValue).tag(sort) }
            }.pickerStyle(.menu).labelsHidden().frame(width: 118)
                .help("Sort transfers").accessibilityLabel("Sort transfers")
            Button { settings.reversed.toggle() } label: {
                Label(settings.sort.directionLabel(reversed: settings.reversed),
                      systemImage: settings.sort.directionIcon(reversed: settings.reversed))
            }.buttonStyle(.bordered).fixedSize()
                .help("Reverse sort order").accessibilityLabel("Reverse sort order, \(settings.sort.directionLabel(reversed: settings.reversed))")
        }.controlSize(.small).padding(.horizontal, 12).padding(.bottom, 8)
    }

    private func footer(visibleCount: Int) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "folder").foregroundStyle(.secondary)
            Button {
                if let chosen = chooseFolder(store.directory) { store.directory = chosen }
            } label: {
                Text("Default folder: " + store.directory.path).lineLimit(1).truncationMode(.middle)
            }.buttonStyle(.plain).help("Change default download folder")
            Spacer()
            if settings.isFiltered {
                Text("\(visibleCount) of \(store.jobs.count)").monospacedDigit().foregroundStyle(.secondary)
                Button("Clear filters") { settings.resetFilters() }.buttonStyle(.link)
            }
            Button("Pause all") { store.stopAll() }.disabled(store.activeCount == 0)
            Button("Clear history") { confirmingClear = true }.disabled(!store.jobs.contains { $0.status == .completed })
        }.font(.caption).padding(.horizontal, 14).padding(.vertical, 8)
    }

    private func fullDashboard(rows: [Transfer]) -> some View {
        VStack(spacing: 0) {
            toolbar
            searchAndSort
            Divider()
            if let error = store.storageError {
                Text(error).font(.caption).foregroundStyle(.orange).padding(8)
            }
            if let error = store.migrationError {
                HStack {
                    Text(error).font(.caption).foregroundStyle(.orange)
                    Spacer()
                    Button("Retry migration") { store.importHandoff() }
                }.padding(8)
            }
            if rows.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: settings.isFiltered ? "magnifyingglass" : "arrow.down.circle")
                        .font(.system(size: 34, weight: .light)).foregroundStyle(.secondary)
                    Text(store.jobs.isEmpty ? "No transfers" : "No matching transfers").font(.headline)
                    if settings.isFiltered {
                        Button("Clear filters") { settings.resetFilters() }
                    } else if store.jobs.isEmpty {
                        Text("Copy a curl command, then press ⌘V.").foregroundStyle(.secondary)
                        Button("New transfer") { openNewTransfer() }
                    }
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    // A global flat order is essential for cross-host speed,
                    // progress, and alphabetic sorting.
                    LazyVStack(alignment: .leading, spacing: 5) {
                        ForEach(rows) { job in
                            TransferRow(job: job, store: store)
                        }
                    }.padding(10)
                }
            }
            Divider()
            footer(visibleCount: rows.count)
        }
    }

    var body: some View {
        Group {
            if settings.compactMode {
                CompactDashboard(store: store, settings: settings, openFull: toggleCompact)
            } else {
                fullDashboard(rows: visible)
            }
        }
        .frame(minWidth: settings.compactMode ? 330 : 700,
               minHeight: settings.compactMode ? 100 : 260)
        .background(Color(nsColor: .windowBackgroundColor))
        .sheet(isPresented: $adding, onDismiss: { draftCommand = "" }) {
            AddTransfer(store: store, presented: $adding, initialCommand: draftCommand)
        }
        .onChange(of: settings.compactMode) { _, compact in
            if compact { searchFocused = false }
        }
        .onReceive(NotificationCenter.default.publisher(for: .newTransfer)) { notification in
            openNewTransfer(command: notification.object as? String ?? "")
        }
        .onReceive(NotificationCenter.default.publisher(for: .focusTransferSearch)) { _ in
            if !adding { searchFocused = true }
        }
        .alert("Clear finished transfer history?", isPresented: $confirmingClear) {
            Button("Clear history", role: .destructive) { store.clearFinished() }
            Button("Cancel", role: .cancel) {}
        } message: { Text("Downloaded files will not be deleted. Active transfers will remain.") }
    }
}

// Alternate layout of the same window. It observes the same live store,
// search, filtering, and sorting as the full dashboard.
struct CompactDashboard: View {
    @ObservedObject var store: TransferStore
    @ObservedObject var settings: TransferListSettings
    let openFull: () -> Void
    private var visible: [Transfer] { TransferList.visible(store, settings: settings) }

    private var compactControls: some View {
        Menu {
            Picker("Status", selection: $settings.filter) {
                ForEach(TransferFilter.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            Picker("Sort by", selection: $settings.sort) {
                ForEach(TransferSort.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            Button("Reverse order (\(settings.sort.directionLabel(reversed: settings.reversed)))") {
                settings.reversed.toggle()
            }
            if settings.isFiltered { Button("Clear filters") { settings.resetFilters() } }
            Divider()
            Picker("Appearance", selection: $settings.appearance) {
                ForEach(TransferAppearance.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
        } label: { Image(systemName: "slider.horizontal.3") }
            .menuStyle(.borderlessButton).fixedSize()
            .help("Filters, sorting and appearance")
            .accessibilityLabel("Compact view settings")
    }

    var body: some View {
        let rows = visible
        return VStack(spacing: 0) {
            HStack(spacing: 7) {
                Circle().fill(store.activeCount > 0 ? Color.green : Color.secondary).frame(width: 6, height: 6)
                Text("\(store.activeCount) active").font(.caption.monospacedDigit())
                if settings.isFiltered {
                    Text("\(rows.count)/\(store.jobs.count)").font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary).help("Showing filtered transfers")
                }
                Spacer()
                compactControls
                Button(action: openFull) { Image(systemName: "arrow.up.left.and.arrow.down.right") }
                    .buttonStyle(.borderless).help("Restore full view (⌘⇧M)")
                    .accessibilityLabel("Restore full view (⌘⇧M)")
            }.padding(.horizontal, 9).padding(.vertical, 5).controlSize(.small)
            Divider()
            if let note = store.storageError ?? store.migrationError {
                Text(note).font(.caption2).foregroundStyle(.orange)
                    .lineLimit(2).help(note).padding(5)
            }
            if rows.isEmpty {
                VStack(spacing: 5) {
                    Text(store.jobs.isEmpty ? "No transfers" : "No matching transfers")
                        .font(.caption).foregroundStyle(.secondary)
                    if settings.isFiltered {
                        Button("Clear filters") { settings.resetFilters() }.controlSize(.small)
                    }
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 2) {
                        ForEach(rows) { job in
                            TransferRow(job: job, store: store, compact: true)
                        }
                    }.padding(5)
                }
            }
        }.frame(minWidth: 330, minHeight: 100)
            .background(Color(nsColor: .windowBackgroundColor))
    }
}

struct TransferRow: View {
    let job: Transfer
    @ObservedObject var store: TransferStore
    let compact: Bool
    @State private var showDetails = false
    @State private var showLog = false
    @State private var confirmingRestart = false
    @State private var moveFolder: URL? = nil
    @State private var confirmingMove = false
    @State private var moveAndResume = true
    @State private var recovering = false
    @State private var recoveryMoves = false
    @State private var recoveryRestarts = false

    init(job: Transfer, store: TransferStore, compact: Bool = false) {
        self.job = job
        self.store = store
        self.compact = compact
    }

    private var metrics: TransferMetrics { TransferMetrics(job: job, live: store.live[job.id]) }
    private var current: LiveTransfer? { store.live[job.id] }
    private var elapsed: String {
        if job.meter.spent != "—" && job.meter.spent != "--:--:--" { return job.meter.spent }
        guard let sample = current else { return job.meter.spent }
        let sec = Int(sample.elapsed)
        return String(format: "%d:%02d:%02d", sec / 3600, (sec / 60) % 60, sec % 60)
    }
    private var speed: String { metrics.speedText }
    private var tint: Color {
        switch job.status {
        case .running, .starting: return .accentColor
        case .completed: return .green
        case .failed: return .red
        case .stopped, .interrupted, .stopping: return .orange
        }
    }
    private var fraction: Double? { metrics.fraction }
    private var percentage: String { metrics.percentage }
    private var totalText: String { metrics.totalText }
    private var status: String { TransferList.statusLabel(job, moving: store.moving) }
    private func pickMove(resume: Bool = true) {
        if let chosen = chooseFolder(store.directory) {
            moveFolder = chosen; moveAndResume = resume; confirmingMove = true
        }
    }
    private func stat(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.system(size: 10)).foregroundStyle(.secondary)
            Text(value).font(.system(size: 11, design: .monospaced)).lineLimit(1)
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
    private var busy: Bool { store.moving[job.id] != nil }
    private var actionsMenu: some View {
        Menu {
            if job.pendingMove != nil {
                Button("Retry Move") { store.retryPendingMove(job.id) }
                    .disabled(busy || job.status.active)
                Button("Cancel pending move") { store.cancelPendingMove(job.id) }
                    .disabled(busy || job.status.active)
            } else if job.status.active {
                Button("Pause") { store.stop(job.id) }
                    .disabled(busy || job.status == .stopping)
            } else if job.status != .completed {
                Button("Resume") { store.resume(job.id) }.disabled(busy)
            }
            if job.pendingMove == nil && job.status != .completed {
                Button("Move & Resume…") { pickMove() }
                    .disabled(busy || job.status == .stopping)
            }
            Button("Move without resuming…") { pickMove(resume: false) }
                .disabled(busy || job.pendingMove != nil || job.status == .stopping)
            if !job.status.active && job.status != .completed {
                Button("Reconnect source…") {
                    recoveryMoves = false; recoveryRestarts = false; recovering = true
                }.disabled(busy || job.pendingMove != nil)
            }
            Divider()
            Button(showDetails ? "Hide details" : "Show details") {
                showDetails.toggle()
                if !showDetails { showLog = false }
            }
            Button(showLog ? "Hide terminal output" : "Show terminal output") {
                showLog.toggle()
                if showLog { showDetails = true }
            }
            Button("Reveal in Finder") {
                let file = URL(fileURLWithPath: job.path)
                if FileManager.default.fileExists(atPath: file.path) { NSWorkspace.shared.activateFileViewerSelecting([file]) }
                else { NSWorkspace.shared.open(file.deletingLastPathComponent()) }
            }
            Button("Open file") { NSWorkspace.shared.open(URL(fileURLWithPath: job.path)) }
                .disabled(job.status != .completed || !FileManager.default.fileExists(atPath: job.path))
            Button("Restart from zero…") {
                if store.restoreCommand(job.id) { confirmingRestart = true }
                else { recoveryMoves = false; recoveryRestarts = true; recovering = true }
            }.disabled(job.status.active || busy || job.pendingMove != nil)
            Divider()
            Button("Remove from history", role: .destructive) { store.remove(job.id) }
                .disabled(job.status.active || busy || job.pendingMove != nil)
        } label: {
            Image(systemName: "ellipsis.circle").font(.system(size: compact ? 12 : 15, weight: .medium))
        }.menuStyle(.borderlessButton).fixedSize()
            .accessibilityLabel("Actions for \(job.name)")
            .help("Transfer actions")
    }

    private var hasNotice: Bool {
        !job.message.isEmpty &&
        !["Partial file retained.", "Moved to destination.", "Verified destination.", "Source verified."].contains(job.message)
    }
    private var summary: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 7) {
                Circle().fill(tint).frame(width: 7, height: 7)
                Text(job.displayName)
                    .font(.system(size: 13, weight: .semibold))
                    .lineLimit(1).truncationMode(.middle).help(job.path)
                Text(status).font(.caption.weight(.medium))
                    .foregroundStyle(.secondary).lineLimit(1).truncationMode(.tail)
                    .frame(maxWidth: 165, alignment: .leading)
                    .fixedSize(horizontal: true, vertical: false)
                    .layoutPriority(1).help(status)
                Spacer(minLength: 3)
                if fraction == nil && job.status.active {
                    ProgressView().controlSize(.mini)
                }
                Text(percentage)
                    .font(.system(size: 16, weight: .semibold, design: .monospaced))
                    .monospacedDigit().fixedSize(horizontal: true, vertical: false)
                    .accessibilityLabel("Progress \(percentage)")
                Button {
                    showDetails.toggle()
                    if !showDetails { showLog = false }
                } label: {
                    Image(systemName: showDetails ? "chevron.up" : "chevron.down")
                }.buttonStyle(.borderless)
                    .accessibilityLabel(showDetails ? "Hide details" : "Show details")
                    .help(showDetails ? "Hide details" : "Show details")
                actionsMenu
            }.controlSize(.small)
            HStack(spacing: 10) {
                HStack(spacing: 4) {
                    Image(systemName: "folder").font(.caption2)
                    Text(URL(fileURLWithPath: job.path).deletingLastPathComponent().path)
                        .lineLimit(1).truncationMode(.middle).help(job.path)
                }.foregroundStyle(.secondary)
                Spacer(minLength: 5)
                Text(formattedSize(job.diskBytes) + " / " + totalText)
                    .fixedSize(horizontal: true, vertical: false)
                if job.status.active {
                    Text(speed).fixedSize(horizontal: true, vertical: false)
                    Text("ETA " + job.meter.left).fixedSize(horizontal: true, vertical: false)
                }
            }.font(.system(size: 11, design: .monospaced))
                .monospacedDigit()
            if hasNotice {
                Text(job.message).font(.caption2)
                    .foregroundStyle(.primary)
                    .lineLimit(2).help(job.message)
            }
        }.padding(.horizontal, 10).padding(.vertical, 8)
            .frame(minHeight: 50, alignment: .leading)
            .background(TransferProgressSurface(fraction: fraction, tint: tint))
    }

    private var compactSummary: some View {
        HStack(spacing: 6) {
            Circle().fill(tint).frame(width: 5, height: 5)
                .accessibilityLabel(status)
            Text(job.displayName)
                .font(.system(size: 11, weight: .medium))
                .lineLimit(1).truncationMode(.middle).help(job.path)
            Spacer(minLength: 2)
            if fraction == nil && job.status.active { ProgressView().controlSize(.mini) }
            if hasNotice {
                Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 10))
                    .foregroundStyle(.orange).help(job.message)
            }
            Text(percentage).font(.system(size: 11, weight: .semibold, design: .monospaced))
                .monospacedDigit().frame(width: 38, alignment: .trailing)
                .accessibilityLabel("Progress \(percentage)")
            actionsMenu
        }.controlSize(.mini).padding(.horizontal, 6).padding(.vertical, 3)
            .frame(height: 25)
            .background(TransferProgressSurface(fraction: fraction, tint: tint))
            .help(job.displayName + "\n" + status + " · " + formattedSize(job.diskBytes) + " / " + totalText + " · " + speed + "\n" + job.path + (job.message.isEmpty ? "" : "\n" + job.message))
    }

    private var detailsPanel: some View {
        VStack(alignment: .leading, spacing: 6) {
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(minimum: 34), spacing: 8), count: compact ? 3 : 6),
                      alignment: .leading, spacing: 5) {
                stat("Request total", job.meter.total); stat("Received", job.meter.received)
                stat("% received", job.meter.percentReceived); stat("Uploaded", job.meter.upload)
                stat("% transferred", job.meter.percentXfer); stat("Avg download", job.meter.averageDownload)
                stat("Avg upload", job.meter.averageUpload); stat("Time total", job.meter.totalTime)
                stat("Time spent", elapsed); stat("Time left", job.meter.left)
                stat("Current speed", speed); stat("On disk", formattedSize(job.diskBytes))
            }
            if compact {
                Text(job.path).font(.caption2).foregroundStyle(.secondary).lineLimit(2).help(job.path)
            }
            HStack {
                if let sample = current {
                    Text("PID \(sample.pid)").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }
                if job.resumed { Text("Request totals exclude bytes already downloaded.").font(.caption2).foregroundStyle(.secondary) }
                Spacer()
                Button(showLog ? "Hide output" : "Terminal output") { showLog.toggle() }.controlSize(.small)
            }
            if !job.message.isEmpty && (compact || !hasNotice) {
                Text(job.message).font(.caption2).foregroundStyle(.secondary)
            }
            if showLog { LiveTerminal(lines: store.logs[job.id] ?? [], active: job.status.active) }
        }.padding(9)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if compact { compactSummary } else { summary }
            if showDetails {
                Divider()
                detailsPanel
            }
        }
        .background(Color(nsColor: .controlBackgroundColor))
        .clipShape(RoundedRectangle(cornerRadius: compact ? 4 : 7))
        .overlay(RoundedRectangle(cornerRadius: compact ? 4 : 7).strokeBorder(Color(nsColor: .separatorColor).opacity(0.45)).allowsHitTesting(false))
        .sheet(isPresented: $recovering) {
            RecoverTransfer(job: job, store: store, moving: recoveryMoves, restarting: recoveryRestarts, presented: $recovering) {
                if recoveryMoves { DispatchQueue.main.async { pickMove() } }
                else if recoveryRestarts { DispatchQueue.main.async { confirmingRestart = true } }
                else { store.retry(job.id, resume: true) }
            }
        }
        .confirmationDialog(moveAndResume ? "Move and resume this transfer?" : "Move this file?", isPresented: $confirmingMove, titleVisibility: .visible) {
            Button(moveAndResume ? "Move & Resume" : "Move") { if let folder = moveFolder { store.move(job.id, to: folder, resume: moveAndResume) } }
            Button("Cancel", role: .cancel) {}
        } message: { Text(moveAndResume ? "Move and verify the partial file first, then resume or automatically recover its source. The file stays at the new destination even if recovery fails." : "Move and verify the file without starting a download.") }
        .alert("Restart from zero?", isPresented: $confirmingRestart) {
            Button("Restart and overwrite", role: .destructive) { store.retry(job.id, resume: false) }
            Button("Cancel", role: .cancel) {}
        } message: { Text("The existing file at \(job.path) will be overwritten by cURL.") }
    }
}

// The card itself is the meter. Its tinted fill is behind the two lines of
// text, with a stronger leading edge. Unknown lengths never pretend to
// have a measurable fraction.
private struct TransferProgressSurface: View {
    let fraction: Double?
    let tint: Color
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    var body: some View {
        GeometryReader { geometry in
            let width = geometry.size.width * CGFloat(min(1, max(0, fraction ?? 0)))
            ZStack(alignment: .leading) {
                Color(nsColor: .controlBackgroundColor)
                if width > 0 {
                    ZStack(alignment: .trailing) {
                        LinearGradient(colors: [tint.opacity(colorScheme == .dark ? 0.32 : 0.25),
                                                tint.opacity(colorScheme == .dark ? 0.23 : 0.17)],
                                       startPoint: .leading, endPoint: .trailing)
                        Rectangle().fill(tint.opacity(0.8)).frame(width: min(2, width))
                    }.frame(width: width)
                }
            }.animation(reduceMotion ? nil : .easeOut(duration: 0.25), value: width)
        }.accessibilityHidden(true).allowsHitTesting(false)
    }
}

struct RecoverTransfer: View {
    let job: Transfer
    @ObservedObject var store: TransferStore
    let moving: Bool
    let restarting: Bool
    @Binding var presented: Bool
    let onRecovered: () -> Void
    @State private var command = ""
    @State private var error: String? = nil
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Recover paused transfer").font(.headline)
            Text(job.name).font(.system(.body, design: .monospaced)).lineLimit(2)
            Text("Reconnect this file with the original or renewed curl command only if automatic recovery cannot verify its source. The destination and existing bytes are retained.")
                .font(.callout).foregroundStyle(.secondary)
            TextEditor(text: $command).font(.system(size: 12, design: .monospaced))
                .frame(height: 130).overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(Color.secondary.opacity(0.4)))
            Button("Paste command") { command = NSPasteboard.general.string(forType: .string) ?? command }
            if let error = error { Text(error).font(.caption).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button("Cancel") { presented = false }.keyboardShortcut(.cancelAction)
                Button(moving ? "Choose destination…" : restarting ? "Continue…" : "Resume") {
                    do {
                        try store.attach(job.id, command: command)
                        presented = false; onRecovered()
                    } catch { self.error = error.localizedDescription }
                }.buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                .disabled(command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }.padding(18).frame(width: 560)
    }
}

// The live log follows the last record rather than retaining a static scroll
// position. Keep it compact so several sessions fit in one window.
struct LiveTerminal: View {
    let lines: [String]
    let active: Bool
    var body: some View {
        ScrollViewReader { proxy in
            ScrollView([.vertical, .horizontal]) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(lines.isEmpty ? (active ? "Waiting for cURL output…" : "No output retained after reopening.") : lines.joined(separator: "\n"))
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(Color(nsColor: .labelColor))
                        .textSelection(.enabled)
                        .fixedSize(horizontal: true, vertical: false)
                    Color.clear.frame(height: 1).id("terminal-tail")
                }.padding(8).frame(maxWidth: .infinity, alignment: .leading)
            }
            .onAppear { proxy.scrollTo("terminal-tail", anchor: .bottomLeading) }
            .onChange(of: lines) { _, _ in proxy.scrollTo("terminal-tail", anchor: .bottomLeading) }
        }
        .frame(height: 106)
        .background(Color(nsColor: .textBackgroundColor))
        .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(Color(nsColor: .separatorColor).opacity(0.55)))
        .clipShape(RoundedRectangle(cornerRadius: 5))
        .accessibilityLabel("Live cURL terminal output")
    }
}

struct AddTransfer: View {
    @ObservedObject var store: TransferStore
    @Binding var presented: Bool
    @State private var command: String
    @State private var folder: URL
    @State private var destinationPath = ""
    @State private var verbose = false
    @State private var error: String? = nil

    init(store: TransferStore, presented: Binding<Bool>, initialCommand: String = "") {
        self.store = store
        self._presented = presented
        self._command = State(initialValue: initialCommand)
        self._folder = State(initialValue: store.directory)
    }

    private var original: DownloadSpec? { try? CurlCommand.parse(command, directory: folder, verbose: verbose) }
    private var suggestedFolder: URL { original?.destination.deletingLastPathComponent() ?? folder }
    private var overrideFolder: URL? {
        let trimmed = destinationPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let expanded = (trimmed as NSString).expandingTildeInPath
        guard expanded.hasPrefix("/") else { return nil }
        return URL(fileURLWithPath: expanded, isDirectory: true)
    }
    private var validDestination: Bool { destinationPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || overrideFolder != nil }
    private var preview: DownloadSpec? {
        guard validDestination else { return nil }
        return try? CurlCommand.parse(command, directory: folder, destinationFolder: overrideFolder, verbose: verbose)
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("New transfer").font(.title2.weight(.semibold))
            TextEditor(text: $command).font(.system(size: 13, design: .monospaced))
                .scrollContentBackground(.hidden).padding(6)
                .frame(height: 155).background(Color(nsColor: .textBackgroundColor))
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color(nsColor: .separatorColor)))
                .accessibilityLabel("Paste curl command")
                .onChange(of: command) { _, _ in error = nil }
            HStack {
                Button("Paste from clipboard") {
                    command = NSPasteboard.general.string(forType: .string) ?? command
                    error = nil
                }
                Spacer()
                Toggle("Verbose cURL (-v)", isOn: $verbose).toggleStyle(.checkbox)
            }
            VStack(alignment: .leading, spacing: 6) {
                Text("Destination folder").font(.headline)
                HStack {
                    TextField(suggestedFolder.path, text: $destinationPath)
                        .textFieldStyle(.roundedBorder).font(.system(size: 12, design: .monospaced))
                        .accessibilityLabel("Destination folder")
                        .onChange(of: destinationPath) { _, _ in error = nil }
                    Button("Browse…") {
                        if let chosen = chooseFolder(overrideFolder ?? suggestedFolder) { destinationPath = chosen.path }
                    }
                }
                HStack {
                    Text(destinationPath.isEmpty ? "Using the command's folder or default Downloads location." : "Overrides the command's output folder; keeps its filename.")
                        .font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    if !destinationPath.isEmpty { Button("Reset") { destinationPath = "" }.buttonStyle(.link) }
                }
                if !validDestination { Text("Enter an absolute folder path (or ~/...).").font(.caption).foregroundStyle(.red) }
            }
            if let spec = preview {
                VStack(alignment: .leading, spacing: 5) {
                    Text("Save as").font(.caption).foregroundStyle(.secondary)
                    Text(spec.destination.path).font(.system(.body, design: .monospaced)).textSelection(.enabled)
                    Text(spec.group).font(.caption).foregroundStyle(.secondary)
                    if spec.initialResume { Text("Resume existing file if present.").font(.caption).foregroundStyle(.orange) }
                }.padding(10).frame(maxWidth: .infinity, alignment: .leading).background(Color(nsColor: .controlBackgroundColor)).cornerRadius(6)
            }
            HStack {
                Text("Working directory: " + folder.path).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                Spacer()
                Button("Change…") { if let chosen = chooseFolder(folder) { folder = chosen } }.buttonStyle(.link)
            }
            if verbose {
                Text("Verbose output may contain request details. It is retained only in memory.").font(.caption).foregroundStyle(.secondary)
            }
            if let error = error { Text(error).font(.caption).foregroundStyle(.red).textSelection(.enabled) }
            HStack {
                Spacer()
                Button("Cancel") { presented = false }.keyboardShortcut(.cancelAction)
                Button("Start") {
                    do {
                        guard validDestination else { throw CommandError("Enter an absolute destination folder.") }
                        try store.add(command, in: folder, destinationFolder: overrideFolder, verbose: verbose)
                        presented = false
                    } catch { self.error = error.localizedDescription }
                }.buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                    .disabled(command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !validDestination)
            }
        }.padding(22).frame(width: 710)

    }
}
