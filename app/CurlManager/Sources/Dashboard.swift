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
                    Text(store.directory.path).lineLimit(1).truncationMode(.middle)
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
    @State private var showLog = false
    @State private var confirmingRestart = false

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
                Text(job.status.label).font(.caption).foregroundStyle(tint)
                Spacer()
                if job.status.active {
                    Button { store.stop(job.id) } label: { Image(systemName: "stop.fill") }
                        .help("Stop and retain partial file").disabled(job.status == .stopping)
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
                    Button("Remove from history", role: .destructive) { store.remove(job.id) }.disabled(job.status.active)
                } label: { Image(systemName: "ellipsis.circle") }.menuStyle(.borderlessButton).fixedSize()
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
                stat("Time Spent", job.meter.spent)
                stat("Time Left", job.meter.left)
                stat("Current Speed", job.status.active ? job.meter.currentSpeed : "—")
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
                ScrollView {
                    Text((store.logs[job.id] ?? []).joined(separator: "\n").isEmpty ? "No output retained for this transfer." : (store.logs[job.id] ?? []).joined(separator: "\n"))
                        .font(.system(size: 10, design: .monospaced)).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }.frame(maxHeight: 120).padding(8).background(Color(nsColor: .textBackgroundColor)).clipShape(RoundedRectangle(cornerRadius: 4))
            }
        }.padding(12)
        .background(Color(nsColor: .controlBackgroundColor))
        .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(Color(nsColor: .separatorColor).opacity(0.45)))
        .clipShape(RoundedRectangle(cornerRadius: 9))
        .alert("Restart from zero?", isPresented: $confirmingRestart) {
            Button("Restart and overwrite", role: .destructive) { store.retry(job.id, resume: false) }
            Button("Cancel", role: .cancel) {}
        } message: { Text("The existing file at \(job.path) will be overwritten by cURL.") }
    }
}

struct AddTransfer: View {
    @ObservedObject var store: TransferStore
    @Binding var presented: Bool
    @State private var command = ""
    @State private var folder: URL = FileManager.default.homeDirectoryForCurrentUser
    @State private var error: String? = nil
    private var preview: DownloadSpec? { try? CurlCommand.parse(command, directory: folder) }
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("New transfer").font(.title2.weight(.semibold))
            TextEditor(text: $command).font(.system(size: 13, design: .monospaced))
                .scrollContentBackground(.hidden).padding(6)
                .frame(minHeight: 150).background(Color(nsColor: .textBackgroundColor))
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color(nsColor: .separatorColor)))
                .accessibilityLabel("Paste curl command")
            HStack {
                Button("Paste from clipboard") {
                    command = NSPasteboard.general.string(forType: .string) ?? command
                    error = nil
                }
                Spacer()
                Button("Choose folder…") { if let chosen = chooseFolder(folder) { folder = chosen } }
            }
            Text("Working folder: " + folder.path).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
            if let spec = preview {
                VStack(alignment: .leading, spacing: 5) {
                    Text(spec.group).font(.system(.caption, design: .monospaced)).foregroundStyle(.secondary)
                    Text(spec.destination.path).font(.system(.body, design: .monospaced)).textSelection(.enabled)
                    if spec.initialResume { Text("Resume existing file if present.").font(.caption).foregroundStyle(.orange) }
                }.padding(10).frame(maxWidth: .infinity, alignment: .leading).background(Color(nsColor: .controlBackgroundColor)).cornerRadius(6)
            } else {
                Text("One HTTP(S) download per command. For relative paths, use the selected folder.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let error = error { Text(error).font(.caption).foregroundStyle(.red).textSelection(.enabled) }
            HStack {
                Spacer()
                Button("Cancel") { presented = false }.keyboardShortcut(.cancelAction)
                Button("Start") {
                    do { try store.add(command, in: folder); presented = false }
                    catch { self.error = error.localizedDescription }
                }.buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                    .disabled(command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }.padding(22).frame(width: 610)
            .onAppear { folder = store.directory }
    }
}
