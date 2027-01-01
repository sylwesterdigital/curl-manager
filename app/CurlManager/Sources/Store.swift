import Foundation
import Combine
import Darwin

enum TransferStatus: String, Codable {
    case starting, running, stopping, completed, stopped, failed, interrupted
    var active: Bool { self == .starting || self == .running || self == .stopping }
    var label: String { rawValue.capitalized }
}

struct Transfer: Codable, Identifiable {
    let id: UUID
    let group: String
    let source: String
    var path: String
    let created: Date
    var status: TransferStatus
    var meter = CurlMeter()
    var exitCode: Int32? = nil
    var resumed = false
    var resumeOffset: Int64? = nil
    var diskBytes: Int64 = 0
    var message = ""
    var name: String { URL(fileURLWithPath: path).lastPathComponent }
}

struct LiveTransfer {
    let pid: Int32
    let started: TimeInterval
    var lastSample: TimeInterval
    var lastSize: Int64
    var lastOutput: TimeInterval? = nil
    var lastMeter: TimeInterval? = nil
    var elapsed: TimeInterval = 0
    var diskRate: Double = 0
}

final class TransferStore: ObservableObject {
    @Published private(set) var jobs: [Transfer] = []
    @Published private(set) var logs: [UUID: [String]] = [:]
    @Published private(set) var storageError: String? = nil
    @Published private(set) var migrationError: String? = nil
    @Published private(set) var live: [UUID: LiveTransfer] = [:]
    private var monitor: Timer?
    @Published private(set) var moving: [UUID: String] = [:]
    private var moveTargets: [UUID: URL] = [:]
    var isMigrating: Bool { !moving.isEmpty }
    @Published var directory: URL {
        didSet { if persistPreferences { UserDefaults.standard.set(directory.path, forKey: "downloadDirectory") } }
    }
    private var specs: [UUID: DownloadSpec] = [:]
    private var processes: [UUID: Process] = [:]
    private var lastSave = Date.distantPast
    private let vault: CommandVault
    private let history: URL
    private let persistPreferences: Bool
    private let fm = FileManager.default
    var activeCount: Int { jobs.filter { $0.status.active || moving[$0.id] != nil }.count }

    init(historyOverride: URL? = nil, directoryOverride: URL? = nil, commandVault: CommandVault? = nil) {
        vault = commandVault ?? (historyOverride == nil ? KeychainCommandVault() as CommandVault : MemoryCommandVault())
        persistPreferences = historyOverride == nil
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        history = historyOverride ?? base.appendingPathComponent("curl-manager", isDirectory: true).appendingPathComponent("history.json")
        let defaultFolder = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0]
        if let folderOverride = directoryOverride { directory = folderOverride }
        else if let saved = UserDefaults.standard.string(forKey: "downloadDirectory") {
            directory = URL(fileURLWithPath: saved, isDirectory: true)
        } else { directory = defaultFolder }
        do {
            if fm.fileExists(atPath: history.path) {
                jobs = try JSONDecoder().decode([Transfer].self, from: Data(contentsOf: history))
                for i in jobs.indices where jobs[i].status.active {
                    jobs[i].status = .interrupted
                    jobs[i].message = "App closed unexpectedly. Partial file retained."
                }
            }
        } catch { storageError = "History could not be read: \(error.localizedDescription)" }
    }

    func add(_ command: String, in folder: URL, destinationFolder: URL? = nil, verbose: Bool = true) throws {
        let spec = try CurlCommand.parse(command, directory: folder, destinationFolder: destinationFolder, verbose: verbose)
        var isDirectory: ObjCBool = false
        guard fm.fileExists(atPath: folder.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw CommandError("The working folder does not exist.")
        }
        if let overrideFolder = destinationFolder {
            guard fm.fileExists(atPath: overrideFolder.path, isDirectory: &isDirectory), isDirectory.boolValue else {
                throw CommandError("The selected destination folder does not exist.")
            }
        }
        try startSpec(spec, id: UUID())
    }

    private func startSpec(_ spec: DownloadSpec, id: UUID, completed: Bool = false) throws {
        let dest = spec.destination
        let isActive = jobs.contains { $0.status.active && URL(fileURLWithPath: $0.path).resolvingSymlinksInPath() == dest.resolvingSymlinksInPath() }
        guard !isActive, !moveTargets.values.contains(where: { $0.resolvingSymlinksInPath() == dest.resolvingSymlinksInPath() }) else { throw CommandError("Another transfer is already using this file.") }
        if let attributes = try? fm.attributesOfItem(atPath: dest.path) {
            guard attributes[.type] as? FileAttributeType == .typeRegular else { throw CommandError("The destination exists but is not a regular file.") }
            guard spec.initialResume else {
                throw CommandError("Destination already exists. Choose a different -o path, or use -C - if it is the matching partial file.")
            }
        }
        var transfer = Transfer(id: id, group: spec.group, source: spec.sourceLabel,
                                path: dest.path, created: Date(), status: completed ? .completed : .starting)
        try vault.save(spec, id: transfer.id)
        specs[transfer.id] = spec
        if completed {
            transfer.diskBytes = diskSize(dest.path); transfer.meter.percent = 100
        }
        jobs.removeAll { $0.id == id }
        jobs.insert(transfer, at: 0)
        if completed { persist() } else { launch(transfer.id, resume: spec.initialResume) }
    }

    func restoreCommand(_ id: UUID) -> Bool {
        if specs[id] != nil { return true }
        guard let job = jobs.first(where: { $0.id == id }) else { return false }
        do {
            guard let spec = try vault.load(id) else { return false }
            guard spec.sourceLabel == job.source, spec.destination.path == job.path else {
                throw CommandError("Saved command does not match the recorded file.")
            }
            specs[id] = spec
            return true
        } catch {
            update(id) { $0.message = error.localizedDescription }
            return false
        }
    }
    func canRetry(_ id: UUID) -> Bool { moving[id] == nil && restoreCommand(id) }
    func canMove(_ id: UUID) -> Bool { moving[id] == nil && restoreCommand(id) }
    func attach(_ id: UUID, command: String) throws {
        guard let job = jobs.first(where: { $0.id == id }), !job.status.active, moving[id] == nil else {
            throw CommandError("Transfer is not paused.")
        }
        let path = URL(fileURLWithPath: job.path)
        let parsed = try CurlCommand.parse(command, directory: path.deletingLastPathComponent(), verbose: false)
        guard parsed.sourceLabel == job.source else {
            throw CommandError("Command URL does not match this transfer's recorded source.")
        }
        let spec = parsed.relocated(to: path)
        try vault.save(spec, id: id)
        specs[id] = spec
        update(id) { $0.message = "" }
        persist()
    }
    func retry(_ id: UUID, resume: Bool) {
        guard let job = jobs.first(where: { $0.id == id }), !job.status.active, restoreCommand(id), moving[id] == nil else { return }
        if jobs.contains(where: { $0.id != id && $0.status.active && URL(fileURLWithPath: $0.path).resolvingSymlinksInPath() == URL(fileURLWithPath: job.path).resolvingSymlinksInPath() }) {
            update(id) { $0.message = "Another transfer is writing this file." }; return
        }
        if let type = (try? fm.attributesOfItem(atPath: job.path))?[.type] as? FileAttributeType, type != .typeRegular {
            update(id) { $0.message = "Destination is not a regular file." }; return
        }
        if resume && job.diskBytes > 0 && diskSize(job.path) < job.diskBytes {
            update(id) { $0.message = "Partial file is missing or shorter than recorded. Check the original volume." }; return
        }
        launch(id, resume: resume)
    }
    private func update(_ id: UUID, _ modify: (inout Transfer) -> Void) {
        guard let i = jobs.firstIndex(where: { $0.id == id }) else { return }
        modify(&jobs[i])
    }
    private func diskSize(_ path: String) -> Int64 {
        ((try? fm.attributesOfItem(atPath: path))?[.size] as? NSNumber)?.int64Value ?? 0
    }
    private func launch(_ id: UUID, resume: Bool) {
        guard let spec = specs[id], processes[id] == nil else { return }
        let process = Process()
        let pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
        process.arguments = spec.processArguments(resume: resume)
        process.currentDirectoryURL = spec.directory
        var env = ProcessInfo.processInfo.environment
        env["LC_ALL"] = "C"
        process.environment = env
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = pipe
        logs[id] = ["[curl-manager] Starting /usr/bin/curl…"]
        update(id) {
            $0.status = .starting; $0.meter = CurlMeter(); $0.exitCode = nil
            $0.resumed = resume; $0.message = ""; $0.diskBytes = diskSize($0.path)
            $0.resumeOffset = resume ? $0.diskBytes : 0
        }
        do {
            try process.run()
            processes[id] = process
            let now = ProcessInfo.processInfo.systemUptime
            live[id] = LiveTransfer(pid: process.processIdentifier, started: now, lastSample: now,
                                    lastSize: diskSize(spec.destination.path))
            logs[id, default: []].append("[curl-manager] PID \(process.processIdentifier) · waiting for output")
            startMonitor()
            update(id) { $0.status = .running }
            persist()
        } catch {
            update(id) { $0.status = .failed; $0.message = error.localizedDescription }
            persist(); return
        }
        try? pipe.fileHandleForWriting.close()
        // POSIX read returns as soon as pipe bytes are available. FileHandle's
        // read(upToCount:) may wait for a requested byte count on a slow pipe,
        // which can postpone all progress until completion.
        DispatchQueue.global(qos: .utility).async { [weak self] in
            var lines = MeterLines()
            var buffer = [UInt8](repeating: 0, count: 8192)
            let fd = pipe.fileHandleForReading.fileDescriptor
            while true {
                let count = buffer.withUnsafeMutableBytes { raw in
                    Darwin.read(fd, raw.baseAddress, raw.count)
                }
                if count == 0 { break }
                if count < 0 {
                    if errno == EINTR { continue }
                    DispatchQueue.main.async { [weak self] in
                        self?.consume(id, records: ["[curl-manager] Progress pipe read failed."])
                    }
                    break
                }
                let records = lines.feed(Data(buffer.prefix(count)))
                let preview = lines.pendingMeter
                DispatchQueue.main.async { [weak self] in
                    self?.consume(id, records: records, preview: preview, hadBytes: true)
                }
            }
            let end = lines.finish()
            process.waitUntilExit()
            let code = process.terminationStatus
            try? pipe.fileHandleForReading.close()
            DispatchQueue.main.async { [weak self] in
                guard let self = self else { return }
                self.consume(id, records: end)
                self.processes.removeValue(forKey: id)
                self.logs[id, default: []].append("[curl-manager] Process exited: \(code)")
                self.live[id] = nil
                if self.processes.isEmpty { self.monitor?.invalidate(); self.monitor = nil }
                let size = self.diskSize(spec.destination.path)
                self.update(id) {
                    $0.diskBytes = size
                    $0.exitCode = code
                    if code == 0 {
                        $0.status = .completed; $0.meter.percent = 100; $0.message = ""
                    } else if $0.status == .stopping {
                        $0.status = .stopped; $0.message = "Partial file retained."
                    } else {
                        $0.status = .failed; $0.message = "curl exited with code \(code). See terminal output."
                    }
                }
                self.persist()
                if self.moveTargets[id] != nil { self.beginMove(id) }
            }
        }
    }
    private func consume(_ id: UUID, records: [String], preview: CurlMeter? = nil, hadBytes: Bool = false) {
        guard let job = jobs.first(where: { $0.id == id }) else { return }
        var meter: CurlMeter? = nil
        var text = logs[id] ?? []
        for line in records {
            if let parsed = CurlMeter.parse(line) { meter = parsed }
            // Raw curl -v output can contain request details. In-memory only.
            text.append(String(line.prefix(4096)))
        }
        if !records.isEmpty { logs[id] = Array(text.suffix(160)) }
        if let preview = preview { meter = preview }
        let now = ProcessInfo.processInfo.systemUptime
        if var current = live[id] {
            if hadBytes || !records.isEmpty { current.lastOutput = now }
            if meter != nil { current.lastMeter = now }
            live[id] = current
        }
        if let meter = meter {
            let size = diskSize(job.path)
            update(id) { $0.meter = meter; $0.diskBytes = size }
        }
    }
    private func startMonitor() {
        guard monitor == nil else { return }
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in self?.pollLive() }
        monitor = timer
        RunLoop.main.add(timer, forMode: .common)
    }
    private func pollLive() {
        let now = ProcessInfo.processInfo.systemUptime
        // Sample the file independently of the pipe. This is filesystem
        // throughput, explicitly not a network measurement or a fabricated ETA.
        for (id, oldSample) in Array(live) {
            var sample = oldSample
            guard let job = jobs.first(where: { $0.id == id }) else { continue }
            let size = diskSize(job.path)
            let dt = max(now - sample.lastSample, 0.01)
            sample.diskRate = Double(max(0, size - sample.lastSize)) / dt
            sample.elapsed = max(0, now - sample.started)
            sample.lastSize = size; sample.lastSample = now
            live[id] = sample
            if size != job.diskBytes { update(id) { $0.diskBytes = size } }
        }
        if Date().timeIntervalSince(lastSave) >= 5 { persist() }
    }
    deinit { monitor?.invalidate() }
    func stop(_ id: UUID) {
        guard let p = processes[id], p.isRunning else { return }
        update(id) { $0.status = .stopping }
        p.terminate()
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
            if let current = self?.processes[id], current === p, p.isRunning {
                Darwin.kill(p.processIdentifier, SIGKILL)
            }
        }
    }
    func stopAll() { for id in Array(processes.keys) { stop(id) } }

    // An active writer must exit before copying. Keep the same row and
    // command; change only its destination and resume at the verified length.
    func move(_ id: UUID, to folder: URL) {
        guard canMove(id), let job = jobs.first(where: { $0.id == id }), let spec = specs[id] else { return }
        let target = folder.appendingPathComponent(spec.destination.lastPathComponent).standardizedFileURL
        var isDirectory: ObjCBool = false
        guard fm.fileExists(atPath: folder.path, isDirectory: &isDirectory), isDirectory.boolValue,
              target.resolvingSymlinksInPath() != spec.destination.resolvingSymlinksInPath(),
              !fm.fileExists(atPath: target.path),
              (try? fm.destinationOfSymbolicLink(atPath: target.path)) == nil,
              !jobs.contains(where: { $0.id != id && $0.status.active && URL(fileURLWithPath: $0.path).resolvingSymlinksInPath() == target.resolvingSymlinksInPath() }),
              !moveTargets.values.contains(target) else {
            update(id) { $0.message = "Choose a different folder with no existing file of that name." }; return
        }
        if let available = try? folder.resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity,
           Int64(available) < diskSize(job.path) {
            update(id) { $0.message = "Not enough space in the destination folder." }; return
        }
        moveTargets[id] = target; moving[id] = "Pausing for migration…"
        if job.status.active { stop(id) } else { beginMove(id) }
    }
    private func beginMove(_ id: UUID) {
        guard let target = moveTargets[id], let spec = specs[id], let job = jobs.first(where: { $0.id == id }),
              processes[id] == nil else { return }
        if job.diskBytes > 0 && diskSize(job.path) < job.diskBytes {
            moveTargets[id] = nil; moving[id] = nil
            update(id) { $0.message = "Original partial file is missing or shorter than recorded." }; return
        }
        let wasComplete = job.status == .completed
        let original = spec.destination
        moving[id] = "Copying and verifying partial file…"
        DispatchQueue.global(qos: .utility).async { [weak self] in
            do {
                let initial = try? original.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
                var last = Date.distantPast
                let size = try VerifiedMove.copy(original, to: target) { copied in
                    if Date().timeIntervalSince(last) > 0.5 {
                        last = Date()
                        DispatchQueue.main.async { [weak self] in
                            self?.moving[id] = "Copying " + ByteCountFormatter.string(fromByteCount: copied, countStyle: .file)
                        }
                    }
                }
                DispatchQueue.main.async { [weak self] in
                    guard let self = self else { return }
                    let relocated = spec.relocated(to: target)
                    do { try self.vault.save(relocated, id: id) }
                    catch {
                        self.moveTargets[id] = nil; self.moving[id] = nil
                        self.update(id) { $0.message = "Verified copy retained; original retained because Keychain save failed." }
                        self.persist(); return
                    }
                    self.specs[id] = relocated
                    self.update(id) { $0.path = target.path; $0.diskBytes = size; $0.message = "Verified destination." }
                    self.persist()
                    // Free SSD space only after the verified destination is
                    // published and the updated history is safely stored.
                    var retained = false
                    if self.fm.fileExists(atPath: original.path) {
                        let current = try? original.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
                        if self.storageError == nil, (try? VerifiedMove.size(target)) == size,
                           initial?.contentModificationDate == current?.contentModificationDate,
                           initial?.fileSize == current?.fileSize {
                            do { try self.fm.removeItem(at: original) } catch { retained = true }
                        } else { retained = true }
                    }
                    self.moveTargets[id] = nil; self.moving[id] = nil
                    if !wasComplete { self.launch(id, resume: true) }
                    if retained { self.update(id) { $0.message = "Moved; original retained because it could not be safely removed." } }
                    self.persist()
                }
            } catch {
                DispatchQueue.main.async { [weak self] in
                    guard let self = self else { return }
                    self.moveTargets[id] = nil; self.moving[id] = nil
                    self.update(id) { $0.message = "Migration failed; original retained. " + error.localizedDescription }
                    self.persist()
                }
            }
        }
    }

    // The one-time bridge keeps exact arguments in a mode-0600 handoff file.
    // Only consume fully verified entries, after the user's explicit consent.
    func importHandoff() {
        let file = history.deletingLastPathComponent().appendingPathComponent("migration-handoff.json")
        guard fm.fileExists(atPath: file.path) else { return }
        do {
            let attr = try fm.attributesOfItem(atPath: file.path)
            guard attr[.type] as? FileAttributeType == .typeRegular,
                  let mode = attr[.posixPermissions] as? NSNumber, mode.intValue & 0o077 == 0 else {
                throw CommandError("Migration handoff is not a private regular file.")
            }
            let handoff = try JSONDecoder().decode(MigrationHandoff.self, from: Data(contentsOf: file))
            guard handoff.format == 1, handoff.ready else { throw CommandError("Migration is not ready. Re-run the migration helper.") }
            var errors: [String] = []
            for entry in handoff.entries {
                do {
                    guard entry.stage == "ready", entry.size >= 0 else { throw CommandError("Partial migration is not verified.") }
                    let spec = try CurlCommand.fromMigration(args: entry.args, source: entry.source,
                                                             destination: entry.destination, directory: entry.directory)
                    if let existing = jobs.first(where: { $0.id == entry.id }),
                       existing.path == entry.destination, (existing.status.active || existing.status == .completed) { continue }
                    let folder = spec.destination.deletingLastPathComponent()
                    var isDir: ObjCBool = false
                    guard fm.fileExists(atPath: folder.path, isDirectory: &isDir), isDir.boolValue else {
                        throw CommandError("Portable destination is not mounted.")
                    }
                    let folderAttributes = try fm.attributesOfItem(atPath: folder.path)
                    guard let device = folderAttributes[.systemNumber] as? NSNumber,
                          device.int64Value == (entry.device ?? handoff.device) else { throw CommandError("The destination volume has changed or is not mounted.") }
                    if fm.fileExists(atPath: spec.destination.path) {
                        let size = try VerifiedMove.size(spec.destination)
                        if jobs.contains(where: { $0.id == entry.id && $0.path == entry.destination }) {
                            guard size >= entry.size else { throw CommandError("Migrated file became shorter.") }
                        } else { guard size == entry.size else { throw CommandError("Migrated file size changed.") } }
                    } else { guard entry.size == 0, !entry.completed else { throw CommandError("Verified migrated file is missing.") } }
                    try startSpec(spec, id: entry.id, completed: entry.completed)
                    if jobs.first(where: { $0.id == entry.id })?.status == .failed {
                        throw CommandError("Could not start migrated process; handoff retained.")
                    }
                    if entry.source != entry.destination { directory = folder }
                    for old in jobs where old.id != entry.id && old.path == entry.source && !old.status.active {
                        specs[old.id] = nil; vault.remove(old.id)
                    }
                    jobs.removeAll { $0.id != entry.id && $0.path == entry.source && !$0.status.active }
                    persist()
                } catch { errors.append(URL(fileURLWithPath: entry.destination).lastPathComponent + ": " + error.localizedDescription) }
            }
            if errors.isEmpty {
                try fm.removeItem(at: file)
                migrationError = nil
            } else { migrationError = "Migration pending: " + errors.joined(separator: "; ") }
        } catch { migrationError = "Migration pending: " + error.localizedDescription }
    }

    private var updateCheckpoint: URL { history.deletingLastPathComponent().appendingPathComponent("resume-after-update.json") }
    func pauseForUpdate() throws {
        guard !isMigrating else { throw CommandError("A transfer is being moved.") }
        let ids = jobs.filter { $0.status.active && $0.status != .stopping }.map(\.id)
        for id in ids {
            guard restoreCommand(id), let spec = specs[id] else {
                throw CommandError("An active command could not be saved.")
            }
            try vault.save(spec, id: id)
        }
        persist()
        guard storageError == nil else { throw CommandError("History could not be saved.") }
        try JSONEncoder().encode(ids).write(to: updateCheckpoint, options: .atomic)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: updateCheckpoint.path)
        stopAll()
    }
    func resumeAfterUpdate() {
        guard fm.fileExists(atPath: updateCheckpoint.path) else { return }
        do {
            let ids = try JSONDecoder().decode([UUID].self, from: Data(contentsOf: updateCheckpoint))
            for id in ids {
                if let job = jobs.first(where: { $0.id == id }), !job.status.active, job.status != .completed {
                    retry(id, resume: true)
                }
            }
            try fm.removeItem(at: updateCheckpoint)
        } catch { storageError = "Update resume checkpoint could not be read." }
    }

    func remove(_ id: UUID) {
        guard let job = jobs.first(where: { $0.id == id }), !job.status.active, moving[id] == nil else { return }
        jobs.removeAll { $0.id == id }; specs[id] = nil; vault.remove(id); logs[id] = nil; persist()
    }
    func clearFinished() {
        let removable = Set(jobs.filter { $0.status == .completed && moving[$0.id] == nil }.map(\.id))
        for id in removable { specs[id] = nil; vault.remove(id); logs[id] = nil }
        jobs.removeAll { removable.contains($0.id) }; persist()
    }
    func persist() {
        do {
            let parent = history.deletingLastPathComponent()
            try fm.createDirectory(at: parent, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: parent.path)
            // Keep malformed history rather than silently destroying it.
            if storageError?.hasPrefix("History could not be read") == true, fm.fileExists(atPath: history.path) {
                try fm.moveItem(at: history, to: parent.appendingPathComponent("history-invalid-\(UUID().uuidString).json"))
            }
            let data = try JSONEncoder().encode(jobs)
            try data.write(to: history, options: .atomic)
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: history.path)
            lastSave = Date(); storageError = nil
        } catch { storageError = "Could not save history: \(error.localizedDescription)" }
    }
}
