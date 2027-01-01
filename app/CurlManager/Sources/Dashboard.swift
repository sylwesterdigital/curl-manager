import SwiftUI
import AppKit

extension Notification.Name {
    static let newTransfer = Notification.Name("curl-manager.new-transfer")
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

enum TransferFilter: String, CaseIterable, Hashable {
    case all = "All", active = "Active", finished = "Finished"
}

struct SessionGroup: Identifiable {
    let id: String
    let transfers: [Transfer]
}

struct Dashboard: View {
    @ObservedObject var store: TransferStore
    @State private var filter: TransferFilter = .all
    @State private var adding = false
    @State private var draftCommand = ""
    @State private var confirmingClear = false

    private var visible: [Transfer] {
        store.jobs.filter {
            switch filter {
            case .all: return true
            case .active: return $0.status.active
            case .finished: return $0.status == .completed
            }
        }
    }
    private var groups: [SessionGroup] {
        let grouped = Dictionary(grouping: visible, by: \.group)
        return grouped.keys.sorted {
            let left = grouped[$0]?.contains(where: { $0.status.active }) ?? false
            let right = grouped[$1]?.contains(where: { $0.status.active }) ?? false
            if left != right { return left }
            return $0.localizedStandardCompare($1) == .orderedAscending
        }.map { SessionGroup(id: $0, transfers: grouped[$0] ?? []) }
    }

    private func openNewTransfer(command: String = "") {
        guard !adding else { return }
        draftCommand = command
        adding = true
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 14) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Transfers").font(.headline)
                    HStack(spacing: 6) {
                        Circle().fill(store.activeCount > 0 ? Color.green : Color.secondary).frame(width: 6, height: 6)
                        Text("\(store.activeCount) active · \(store.jobs.filter { $0.status == .completed }.count) complete")
                            .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    }
                }
                Spacer()
                Picker("Filter", selection: $filter) {
                    ForEach(TransferFilter.allCases, id: \.self) { f in Text(f.rawValue).tag(f) }
                }.pickerStyle(.segmented).labelsHidden().frame(width: 218)
                Button { openNewTransfer() } label: {
                    Label("New transfer", systemImage: "plus")
                }.buttonStyle(.borderedProminent).keyboardShortcut("n", modifiers: .command)
                    .help("New transfer (⌘N) · Paste command into this window (⌘V)")
            }.padding(.horizontal, 12).padding(.vertical, 8)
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
            if visible.isEmpty {
                VStack(spacing: 12) {
                    Image(systemName: "arrow.down.circle").font(.system(size: 42, weight: .light)).foregroundStyle(.secondary)
                    Text(store.jobs.isEmpty ? "No transfers" : "No matching transfers").font(.title3.weight(.medium))
                    if store.jobs.isEmpty {
                        Text("Copy a curl command, then press ⌘V.").foregroundStyle(.secondary)
                        Button("New transfer") { openNewTransfer() }
                    }
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 5) {
                        ForEach(groups) { group in
                            if group.transfers.count > 1 {
                                Text(group.id).font(.caption).foregroundStyle(.secondary)
                                    .lineLimit(1).truncationMode(.middle).padding(.top, 4)
                            }
                            ForEach(group.transfers) { job in
                                TransferRow(job: job, store: store)
                            }
                        }
                    }.padding(10)
                }
            }
            Divider()
            HStack(spacing: 8) {
                Image(systemName: "folder").foregroundStyle(.secondary)
                Button {
                    if let chosen = chooseFolder(store.directory) { store.directory = chosen }
                } label: {
                    Text("Default folder: " + store.directory.path).lineLimit(1).truncationMode(.middle)
                }.buttonStyle(.plain).help("Change default download folder")
                Spacer()
                Button("Pause all") { store.stopAll() }.disabled(store.activeCount == 0)
                Button("Clear history") { confirmingClear = true }.disabled(!store.jobs.contains { $0.status == .completed })
            }.font(.caption).padding(.horizontal, 20).padding(.vertical, 10)
        }.frame(minWidth: 780, minHeight: 260)
        .background(Color(nsColor: .windowBackgroundColor))
        .sheet(isPresented: $adding, onDismiss: { draftCommand = "" }) {
            AddTransfer(store: store, presented: $adding, initialCommand: draftCommand)
        }
        .onReceive(NotificationCenter.default.publisher(for: .newTransfer)) { notification in
            openNewTransfer(command: notification.object as? String ?? "")
        }
        .alert("Clear finished transfer history?", isPresented: $confirmingClear) {
            Button("Clear history", role: .destructive) { store.clearFinished() }
            Button("Cancel", role: .cancel) {}
        } message: { Text("Downloaded files will not be deleted. Active transfers will remain.") }
    }
}

struct TransferRow: View {
    let job: Transfer
    @ObservedObject var store: TransferStore
    @State private var showDetails = false
    @State private var showLog = false
    @State private var confirmingRestart = false
    @State private var moveFolder: URL? = nil
    @State private var confirmingMove = false
    @State private var moveAndResume = true
    @State private var recovering = false
    @State private var recoveryMoves = false
    @State private var recoveryRestarts = false

    private var current: LiveTransfer? { store.live[job.id] }
    private var elapsed: String {
        if job.meter.spent != "—" && job.meter.spent != "--:--:--" { return job.meter.spent }
        guard let sample = current else { return job.meter.spent }
        let sec = Int(sample.elapsed)
        return String(format: "%d:%02d:%02d", sec / 3600, (sec / 60) % 60, sec % 60)
    }
    private var speed: String {
        guard job.status.active else { return "—" }
        if job.meter.currentSpeed != "—" { return job.meter.currentSpeed + "B/s" }
        if let sample = current { return formattedSize(Int64(sample.diskRate)) + "/s disk" }
        return "—"
    }
    private var tint: Color {
        switch job.status {
        case .running, .starting: return .accentColor
        case .completed: return .green
        case .failed: return .red
        case .stopped, .interrupted, .stopping: return .orange
        }
    }
    // Curl's meter is for the remaining request when resumed. Add the
    // original byte offset to estimate total-file progress from its rounded total.
    private var remainingTotal: Double? {
        let value = job.meter.total
        guard !value.isEmpty else { return nil }
        let suffixes = ["k": 1, "K": 1, "M": 2, "G": 3, "T": 4, "P": 5, "E": 6]
        if let last = value.last, let exponent = suffixes[String(last)],
           let count = Double(value.dropLast()), count > 0 {
            let size = count * pow(1024.0, Double(exponent))
            return size.isFinite && size < Double(Int64.max) ? size : nil
        }
        guard let size = Double(value), size > 0, size < Double(Int64.max) else { return nil }
        return size
    }
    private var fullTotal: Double? {
        if job.status == .completed { return Double(job.diskBytes) }
        if let exact = job.expectedBytes { return Double(exact) }
        guard let total = remainingTotal else { return nil }
        if job.resumed && job.resumeOffset == nil { return nil }
        let size = total + Double(job.resumeOffset ?? 0)
        return size < Double(Int64.max) ? size : nil
    }
    private var fraction: Double? {
        if job.status == .completed { return 1 }
        if let total = fullTotal, total > 0 {
            return min(0.999, max(0, Double(job.diskBytes) / total))
        }
        if !job.resumed { return job.meter.fraction }
        return nil
    }
    private var percentage: String {
        if job.status == .completed { return "100%" }
        guard let value = fraction else { return "—" }
        return (job.resumed && job.expectedBytes == nil ? "~" : "") + "\(Int(value * 100))%"
    }
    private var totalText: String {
        guard let total = fullTotal else { return "?" }
        return formattedSize(Int64(total))
    }
    private var status: String {
        if let moving = store.moving[job.id] { return moving }
        return job.status == .stopped || job.status == .interrupted ? "Paused" : job.status.label
    }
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
            Image(systemName: "ellipsis.circle").font(.system(size: 15, weight: .medium))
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
                Text(job.name.removingPercentEncoding ?? job.name)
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

    private var detailsPanel: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                stat("Request total", job.meter.total); stat("Received", job.meter.received)
                stat("% received", job.meter.percentReceived); stat("Uploaded", job.meter.upload)
                stat("% transferred", job.meter.percentXfer); stat("Avg download", job.meter.averageDownload)
            }
            HStack {
                stat("Avg upload", job.meter.averageUpload); stat("Time total", job.meter.totalTime)
                stat("Time spent", elapsed); stat("Time left", job.meter.left)
                stat("Current speed", speed); stat("On disk", formattedSize(job.diskBytes))
            }
            HStack {
                if let sample = current {
                    Text("PID \(sample.pid)").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }
                if job.resumed { Text("Request totals exclude bytes already downloaded.").font(.caption2).foregroundStyle(.secondary) }
                Spacer()
                Button(showLog ? "Hide output" : "Terminal output") { showLog.toggle() }.controlSize(.small)
            }
            if !job.message.isEmpty && !hasNotice {
                Text(job.message).font(.caption2).foregroundStyle(.secondary)
            }
            if showLog { LiveTerminal(lines: store.logs[job.id] ?? [], active: job.status.active) }
        }.padding(9)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            summary
            if showDetails {
                Divider()
                detailsPanel
            }
        }
        .background(Color(nsColor: .controlBackgroundColor))
        .clipShape(RoundedRectangle(cornerRadius: 7))
        .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(Color(nsColor: .separatorColor).opacity(0.45)).allowsHitTesting(false))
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
