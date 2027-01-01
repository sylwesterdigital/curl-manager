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
    @State private var collapsed: Set<String> = []
    @State private var confirmingClear = false

    private var visible: [Transfer] {
        store.jobs.filter {
            switch filter {
            case .all: return true
            case .active: return $0.status.active
            case .finished: return !$0.status.active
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

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 14) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Transfers").font(.title2.weight(.semibold))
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
                Button { adding = true } label: {
                    Label("New transfer", systemImage: "plus")
                }.buttonStyle(.borderedProminent).keyboardShortcut("n", modifiers: .command)
            }.padding(.horizontal, 20).padding(.vertical, 16)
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
                        Text("Paste a curl command to start a download.").foregroundStyle(.secondary)
                        Button("New transfer") { adding = true }
                    }
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 15) {
                        ForEach(groups) { group in
                            VStack(alignment: .leading, spacing: 7) {
                                Button {
                                    if collapsed.contains(group.id) { collapsed.remove(group.id) } else { collapsed.insert(group.id) }
                                } label: {
                                    HStack(spacing: 8) {
                                        Image(systemName: collapsed.contains(group.id) ? "chevron.right" : "chevron.down")
                                            .font(.caption.weight(.semibold)).foregroundStyle(.secondary).frame(width: 10)
                                        Text(group.id).font(.system(size: 13, weight: .semibold, design: .monospaced)).lineLimit(1).truncationMode(.middle)
                                        Text("\(group.transfers.count)").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                                        Spacer()
                                        let active = group.transfers.filter { $0.status.active }.count
                                        if active > 0 { Text("\(active) active").font(.caption).foregroundStyle(.green) }
                                    }.contentShape(Rectangle())
                                }.buttonStyle(.plain)
                                if !collapsed.contains(group.id) {
                                    ForEach(group.transfers) { job in
                                        TransferRow(job: job, store: store)
                                    }
                                }
                            }
                        }
                    }.padding(20)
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
                Button("Stop all") { store.stopAll() }.disabled(store.activeCount == 0)
                Button("Clear history") { confirmingClear = true }.disabled(!store.jobs.contains { !$0.status.active })
            }.font(.caption).padding(.horizontal, 20).padding(.vertical, 10)
        }.frame(minWidth: 880, minHeight: 480)
        .background(Color(nsColor: .windowBackgroundColor))
        .sheet(isPresented: $adding) { AddTransfer(store: store, presented: $adding) }
        .onReceive(NotificationCenter.default.publisher(for: .newTransfer)) { _ in adding = true }
        .alert("Clear finished transfer history?", isPresented: $confirmingClear) {
            Button("Clear history", role: .destructive) { store.clearFinished() }
            Button("Cancel", role: .cancel) {}
        } message: { Text("Downloaded files will not be deleted. Active transfers will remain.") }
    }
}

struct TransferRow: View {
    let job: Transfer
    @ObservedObject var store: TransferStore
    @State private var showLog = true
    @State private var confirmingRestart = false
    @State private var moveFolder: URL? = nil
    @State private var confirmingMove = false

    private var current: LiveTransfer? { store.live[job.id] }
    private var elapsed: String {
        if job.meter.spent != "—" && job.meter.spent != "--:--:--" { return job.meter.spent }
        guard let sample = current else { return job.meter.spent }
        let sec = Int(sample.elapsed)
        return String(format: "%d:%02d:%02d", sec / 3600, (sec / 60) % 60, sec % 60)
    }
    private var activity: String {
        guard let sample = current else { return job.status.label }
        let now = ProcessInfo.processInfo.systemUptime
        let output = sample.lastOutput.map { "output " + String(Int(max(0, now - $0))) + "s ago" } ?? "waiting for cURL output"
        return "PID \(sample.pid) · " + output
    }
    private var tint: Color {
        switch job.status {
        case .running, .starting: return .accentColor
        case .completed: return .green
        case .failed: return .red
        case .stopped, .interrupted, .stopping: return .orange
        }
    }
    private func stat(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(.system(size: 10)).foregroundStyle(.secondary).lineLimit(1)
            Text(value).font(.system(size: 12, weight: .medium, design: .monospaced)).lineLimit(1)
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 7) {
                Circle().fill(tint).frame(width: 7, height: 7)
                Text(job.name).font(.system(size: 13, weight: .semibold)).lineLimit(1).truncationMode(.middle)
                    .help(job.path)
                Text(store.moving[job.id] ?? job.status.label).font(.caption).foregroundStyle(tint)
                Spacer()
                Button { showLog.toggle() } label: {
                    Label(showLog ? "Hide output" : "Live output", systemImage: "terminal")
                }.buttonStyle(.borderless)
                if store.canMove(job.id) {
                    Button {
                        if let chosen = chooseFolder(URL(fileURLWithPath: job.path).deletingLastPathComponent()) {
                            moveFolder = chosen; confirmingMove = true
                        }
                    } label: { Label("Move & Resume", systemImage: "folder.badge.plus") }
                }
                if job.status.active {
                    Button { store.stop(job.id) } label: { Image(systemName: "stop.fill") }
                        .help("Stop and retain partial file").disabled(job.status == .stopping || store.moving[job.id] != nil)
                } else if job.status != .completed && store.canRetry(job.id) {
                    Button { store.retry(job.id, resume: true) } label: { Label("Resume", systemImage: "play.fill") }.help("Resume using curl -C -")
                }
                Menu {
                    Button(showLog ? "Hide terminal output" : "Show terminal output") { showLog.toggle() }
                    Button("Reveal in Finder") {
                        let file = URL(fileURLWithPath: job.path)
                        if FileManager.default.fileExists(atPath: file.path) { NSWorkspace.shared.activateFileViewerSelecting([file]) }
                        else { NSWorkspace.shared.open(file.deletingLastPathComponent()) }
                    }
                    Button("Open file") { NSWorkspace.shared.open(URL(fileURLWithPath: job.path)) }
                        .disabled(job.status != .completed || !FileManager.default.fileExists(atPath: job.path))
                    Button("Restart from zero…") { confirmingRestart = true }.disabled(job.status.active || !store.canRetry(job.id))
                    Divider()
                    Button("Remove from history", role: .destructive) { store.remove(job.id) }.disabled(job.status.active || store.moving[job.id] != nil)
                } label: { Image(systemName: "ellipsis.circle") }.menuStyle(.borderlessButton).fixedSize()
            }
            HStack(spacing: 8) {
                Image(systemName: "folder").foregroundStyle(.secondary)
                Text(URL(fileURLWithPath: job.path).deletingLastPathComponent().path)
                    .font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                    .textSelection(.enabled)
                Spacer()
                Text(activity).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
            HStack(spacing: 10) {
                if job.status == .completed {
                    ProgressView(value: 1.0).progressViewStyle(.linear).tint(tint)
                } else if let fraction = job.meter.fraction {
                    ProgressView(value: fraction).progressViewStyle(.linear).tint(tint)
                } else if job.status.active {
                    ProgressView().progressViewStyle(.linear).tint(tint)
                } else {
                    ProgressView(value: 0.0).progressViewStyle(.linear).tint(tint)
                }
                Text(job.status == .completed ? "100%" : job.meter.fraction != nil ? "\(job.meter.percent)%" : "—")
                    .font(.system(size: 12, weight: .medium, design: .monospaced)).frame(width: 45, alignment: .trailing)
            }
            HStack(spacing: 8) {
                stat("Total", job.meter.total)
                stat("Received", job.meter.received)
                stat("% Received", job.meter.percentReceived == "—" ? "—" : job.meter.percentReceived + "%")
                stat("Uploaded", job.meter.upload)
                stat("% Xferd", job.meter.percentXfer == "—" ? "—" : job.meter.percentXfer + "%")
                stat("Avg Dload", job.meter.averageDownload)
            }
            HStack(spacing: 8) {
                stat("Avg Upload", job.meter.averageUpload)
                stat("Time Total", job.meter.totalTime)
                stat("Time Spent", elapsed)
                stat("Time Left", job.meter.left)
                if current != nil && job.meter.currentSpeed == "—" {
                    stat("Disk rate", formattedSize(Int64(current?.diskRate ?? 0)) + "/s")
                } else {
                    stat("Current Speed", job.status.active ? job.meter.currentSpeed : "—")
                }
                stat("On Disk", formattedSize(job.diskBytes))
            }
            if job.resumed {
                Text("Resume: cURL reports the remaining transfer, not the original full file.").font(.caption2).foregroundStyle(.secondary)
            }
            if !job.message.isEmpty {
                Text(job.message).font(.caption).foregroundStyle(job.status == .failed ? Color.red : Color.secondary)
            }
            if showLog {
                Divider()
                LiveTerminal(lines: store.logs[job.id] ?? [], active: job.status.active)

            }
        }.padding(12)
        .background(Color(nsColor: .controlBackgroundColor))
        .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(Color(nsColor: .separatorColor).opacity(0.45)))
        .clipShape(RoundedRectangle(cornerRadius: 9))
        .confirmationDialog("Move and resume this transfer?", isPresented: $confirmingMove, titleVisibility: .visible) {
            Button("Move & Resume") { if let folder = moveFolder { store.move(job.id, to: folder) } }
            Button("Cancel", role: .cancel) {}
        } message: { Text("Pause, copy and verify the downloaded bytes, then free the original disk space and resume at the new destination.") }
        .alert("Restart from zero?", isPresented: $confirmingRestart) {
            Button("Restart and overwrite", role: .destructive) { store.retry(job.id, resume: false) }
            Button("Cancel", role: .cancel) {}
        } message: { Text("The existing file at \(job.path) will be overwritten by cURL.") }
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
    @State private var command = ""
    @State private var folder: URL = FileManager.default.homeDirectoryForCurrentUser
    @State private var destinationPath = ""
    @State private var verbose = true
    @State private var error: String? = nil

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
            .onAppear { folder = store.directory }
    }
}
