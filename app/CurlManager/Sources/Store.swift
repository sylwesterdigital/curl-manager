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
    var volumeUUID: String? = nil
    var expectedBytes: Int64? = nil
    var needsSource: Bool? = nil
    var pendingMove: MoveIntent? = nil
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
    private let legacyResolver: (Transfer) throws -> RecoveredSource
    private let history: URL
    private let persistPreferences: Bool
    private let fm = FileManager.default
    var activeCount: Int { jobs.filter { $0.status.active || moving[$0.id] != nil }.count }

    init(historyOverride: URL? = nil, directoryOverride: URL? = nil, commandVault: CommandVault? = nil,
         legacyResolver: ((Transfer) throws -> RecoveredSource)? = nil) {
        self.legacyResolver = legacyResolver ?? LegacyRecovery.recover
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
        let isActive = jobs.contains { $0.id != id && $0.status.active && URL(fileURLWithPath: $0.path).resolvingSymlinksInPath() == dest.resolvingSymlinksInPath() }
        guard !isActive, !moveTargets.values.contains(where: { $0.resolvingSymlinksInPath() == dest.resolvingSymlinksInPath() }) else { throw CommandError("Another transfer is already using this file.") }
        if let attributes = try? fm.attributesOfItem(atPath: dest.path) {
            guard attributes[.type] as? FileAttributeType == .typeRegular else { throw CommandError("The destination exists but is not a regular file.") }
            guard spec.initialResume else {
                throw CommandError("Destination already exists. Choose a different -o path, or use -C - if it is the matching partial file.")
            }
        }
        var transfer = Transfer(id: id, group: spec.group, source: spec.sourceLabel,
                                path: dest.path, created: Date(), status: completed ? .completed : .starting)
        let folder = dest.deletingLastPathComponent()
        try checkVolume(folder, expected: nil)
        transfer.volumeUUID = volumeUUID(folder)
        transfer.diskBytes = diskSize(dest.path)
        try vault.save(spec, id: transfer.id)
        specs[transfer.id] = spec
        if completed { transfer.meter.percent = 100 }
        jobs.removeAll { $0.id == id }
        jobs.insert(transfer, at: 0)
        // Persist full command and job metadata before starting any writer.
        persist()
        guard storageError == nil else {
            update(id) { $0.status = .failed; $0.message = "Could not commit transfer metadata; no download started." }
            throw CommandError("Could not commit transfer metadata; no download started.")
        }
        if !completed { launch(transfer.id, resume: spec.initialResume) }
    }

    func restoreCommand(_ id: UUID) -> Bool {
        if specs[id] != nil { return true }
        guard let job = jobs.first(where: { $0.id == id }) else { return false }
        do {
            guard let spec = try vault.load(id) else { return false }
            guard spec.sourceLabel == job.source else {
                throw CommandError("Saved command does not match the recorded source.")
            }
            // History is the authority for the output path. A crash between
            // a verified path commit and caching the new command cannot strand it.
            specs[id] = spec.destination.path == job.path ? spec : spec.relocated(to: URL(fileURLWithPath: job.path))
            return true
        } catch {
            update(id) { $0.message = error.localizedDescription }
            return false
        }
    }
    func canRetry(_ id: UUID) -> Bool { moving[id] == nil && restoreCommand(id) }
    func canMove(_ id: UUID) -> Bool { moving[id] == nil && jobs.contains { $0.id == id } }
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
        update(id) { $0.message = ""; $0.needsSource = false; $0.expectedBytes = nil }
        persist()
    }
    // Resume is a user action. Recover old missing command metadata without
    // requiring terminal history or a pasted command, but never append blindly.
    func resume(_ id: UUID) {
        guard let job = jobs.first(where: { $0.id == id }),
              !job.status.active, job.status != .completed, moving[id] == nil else { return }
        if job.pendingMove != nil { retryPendingMove(id); return }
        if restoreCommand(id) { retry(id, resume: true); return }
        let target = URL(fileURLWithPath: job.path)
        do {
            try checkVolume(target.deletingLastPathComponent(), expected: job.volumeUUID)
            guard try VerifiedMove.size(target) >= job.diskBytes else {
                throw CommandError("Partial file is missing or shorter than recorded.")
            }
        } catch {
            update(id) { $0.message = error.localizedDescription }; persist(); return
        }
        moving[id] = "Verifying saved source…"
        let recover = legacyResolver
        DispatchQueue.global(qos: .utility).async { [weak self] in
            do {
                let recovered = try recover(job)
                DispatchQueue.main.async { [weak self] in
                    guard let self = self else { return }
                    defer { self.moving[id] = nil }
                    do {
                        try self.checkVolume(target.deletingLastPathComponent(), expected: job.volumeUUID)
                        let size = try VerifiedMove.size(target)
                        guard size == recovered.prefixSize, size >= job.diskBytes, recovered.total >= size else {
                            throw CommandError("Partial file size changed during recovery.")
                        }
                        var arguments = ["--header", "Accept-Encoding: identity"]
                        if let validator = recovered.validator {
                            arguments += ["--header", "If-Range: " + validator]
                        }
                        let spec = DownloadSpec(url: recovered.url, arguments: arguments, destination: target,
                                                directory: target.deletingLastPathComponent(), group: job.group, sourceLabel: job.source,
                                                explicitDestination: true, initialResume: true, verbose: false)
                        try self.vault.save(spec, id: id)
                        self.specs[id] = spec
                        self.update(id) { $0.expectedBytes = recovered.total; $0.needsSource = false; $0.message = "Source verified."; $0.diskBytes = size }
                        self.persist()
                        guard self.storageError == nil else { throw CommandError("Could not commit the recovered command.") }
                        self.moving[id] = nil
                        if size == recovered.total {
                            self.update(id) { $0.status = .completed; $0.meter.percent = 100; $0.message = "" }
                            self.persist()
                        } else { self.retry(id, resume: true) }
                    } catch {
                        self.update(id) { $0.message = error.localizedDescription; $0.needsSource = true }
                        self.persist()
                    }
                }
            } catch {
                DispatchQueue.main.async { [weak self] in
                    guard let self = self else { return }
                    self.moving[id] = nil
                    self.update(id) { $0.message = error.localizedDescription; $0.needsSource = true }
                    self.persist()
                }
            }
        }
    }

    func retry(_ id: UUID, resume: Bool) {
        guard let job = jobs.first(where: { $0.id == id }), !job.status.active, restoreCommand(id), moving[id] == nil else { return }
        if jobs.contains(where: { $0.id != id && $0.status.active && URL(fileURLWithPath: $0.path).resolvingSymlinksInPath() == URL(fileURLWithPath: job.path).resolvingSymlinksInPath() }) ||
            moveTargets.values.contains(where: { $0.resolvingSymlinksInPath().path == URL(fileURLWithPath: job.path).resolvingSymlinksInPath().path }) {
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
    private func volumeUUID(_ folder: URL) -> String? {
        (try? folder.resourceValues(forKeys: [.volumeUUIDStringKey]))?.volumeUUIDString
    }
    private func checkVolume(_ folder: URL, expected: String?) throws {
        var isDirectory: ObjCBool = false
        guard fm.fileExists(atPath: folder.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw CommandError("Destination folder is unavailable; reconnect the original volume.")
        }
        if let expected = expected, volumeUUID(folder) != expected {
            throw CommandError("Destination volume has changed; reconnect the original volume.")
        }
        if folder.path.hasPrefix("/Volumes/") {
            let parts = folder.path.split(separator: "/")
            let root = URL(fileURLWithPath: "/" + parts.prefix(2).joined(separator: "/"))
            let parentAttributes = try fm.attributesOfItem(atPath: "/Volumes")
            let rootAttributes = try fm.attributesOfItem(atPath: root.path)
            let folderAttributes = try fm.attributesOfItem(atPath: folder.path)
            // A stale /Volumes/name folder lives on the internal data volume.
            // Require a different filesystem at the mount point, with the
            // selected folder on that same filesystem.
            guard let parentDevice = parentAttributes[.systemNumber] as? NSNumber,
                  let rootDevice = rootAttributes[.systemNumber] as? NSNumber,
                  let folderDevice = folderAttributes[.systemNumber] as? NSNumber,
                  rootDevice != parentDevice, rootDevice == folderDevice else {
                throw CommandError("External volume is not mounted at its expected path.")
            }
        }
    }
    private func launch(_ id: UUID, resume: Bool) {
        guard let spec = specs[id], let job = jobs.first(where: { $0.id == id }), processes[id] == nil else { return }
        do {
            let folder = spec.destination.deletingLastPathComponent()
            try checkVolume(folder, expected: job.volumeUUID)
            if (try? fm.destinationOfSymbolicLink(atPath: spec.destination.path)) != nil {
                throw CommandError("Destination is a symbolic link; refusing to write.")
            }
            if job.pendingMove != nil { throw CommandError("Finish the pending relocation before downloading.") }
            update(id) {
                $0.volumeUUID = volumeUUID(folder)
                $0.status = .starting
                if !resume { $0.expectedBytes = nil }
            }
            persist()
            guard storageError == nil else { throw CommandError("Could not commit transfer metadata.") }
        } catch {
            update(id) { $0.status = .failed; $0.message = error.localizedDescription }; persist(); return
        }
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
                        if let expected = $0.expectedBytes, expected != size {
                            $0.status = .failed; $0.message = "Final size did not match the verified source."
                        } else {
                            $0.status = .completed; $0.meter.percent = 100; $0.message = ""
                        }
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

    // Relocation is independent of source credentials. Record the intent
    // first, copy/verify, commit the new path, and only then release old data.
    func move(_ id: UUID, to folder: URL, resume: Bool = true) {
        guard canMove(id), let job = jobs.first(where: { $0.id == id }) else { return }
        if job.pendingMove != nil { retryPendingMove(id); return }
        let original = URL(fileURLWithPath: job.path)
        let target = folder.appendingPathComponent(original.lastPathComponent).standardizedFileURL
        do {
            try checkVolume(folder, expected: nil)
            try checkVolume(original.deletingLastPathComponent(), expected: job.volumeUUID)
            guard target.resolvingSymlinksInPath() != original.resolvingSymlinksInPath(),
                  !fm.fileExists(atPath: target.path),
                  (try? fm.destinationOfSymbolicLink(atPath: target.path)) == nil,
                  !jobs.contains(where: { $0.id != id && URL(fileURLWithPath: $0.path).resolvingSymlinksInPath() == target.resolvingSymlinksInPath() }),
                  !moveTargets.values.contains(target) else {
                throw CommandError("Choose a different folder with no existing file of that name.")
            }
            if !VerifiedMove.sameVolume(original.deletingLastPathComponent(), folder),
               let available = try? folder.resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity,
               Int64(available) < diskSize(job.path) {
                throw CommandError("Not enough free space in the destination folder.")
            }
            let intent = MoveIntent(source: original.path, destination: target.path, volumeUUID: volumeUUID(folder), resume: resume,
                                    sourceVolumeUUID: job.volumeUUID ?? volumeUUID(original.deletingLastPathComponent()))
            update(id) { $0.pendingMove = intent }
            persist()
            guard storageError == nil else {
                update(id) { $0.pendingMove = nil }
                throw CommandError("Could not record the relocation; no files moved.")
            }
            moveTargets[id] = target; moving[id] = "Pausing for migration…"
            if job.status.active { stop(id) } else { beginMove(id) }
        } catch { update(id) { $0.message = error.localizedDescription }; persist() }
    }
    func retryPendingMove(_ id: UUID) {
        guard let job = jobs.first(where: { $0.id == id }), let intent = job.pendingMove,
              !job.status.active, moving[id] == nil else { return }
        guard !jobs.contains(where: { $0.id != id && $0.status.active && ($0.path == intent.source || $0.path == intent.destination) }),
              !moveTargets.values.contains(URL(fileURLWithPath: intent.destination)) else {
            update(id) { $0.message = "Another transfer is using the relocation path." }; return
        }
        moveTargets[id] = URL(fileURLWithPath: intent.destination); moving[id] = "Recovering relocation…"
        beginMove(id)
    }
    func recoverPendingMoves() {
        for id in jobs.filter({ $0.pendingMove != nil && !$0.status.active }).map(\.id) { retryPendingMove(id) }
    }
    func cancelPendingMove(_ id: UUID) {
        guard let job = jobs.first(where: { $0.id == id }), job.pendingMove != nil,
              !job.status.active, moving[id] == nil else { return }
        if let intent = job.pendingMove, job.path == intent.source,
           !fm.fileExists(atPath: intent.source), fm.fileExists(atPath: intent.destination) {
            update(id) { $0.message = "File may already have moved. Retry Move to commit its destination." }
            persist(); return
        }
        update(id) { $0.pendingMove = nil; $0.message = "Relocation cancelled; existing files retained." }
        persist()
    }
    private func moveFailed(_ id: UUID, _ message: String) {
        moveTargets[id] = nil; moving[id] = nil
        update(id) { $0.message = message }
        persist()
    }
    private func beginMove(_ id: UUID) {
        guard let target = moveTargets[id], let job = jobs.first(where: { $0.id == id }),
              var intent = job.pendingMove, processes[id] == nil else { return }
        let original = URL(fileURLWithPath: intent.source)
        let alreadyCommitted = job.path == target.path
        let wasComplete = job.status == .completed
        do {
            guard original.resolvingSymlinksInPath() != target.resolvingSymlinksInPath() else {
                throw CommandError("Relocation source and destination must be different.")
            }
            try checkVolume(target.deletingLastPathComponent(), expected: intent.volumeUUID)
            if !alreadyCommitted {
                try checkVolume(original.deletingLastPathComponent(), expected: intent.sourceVolumeUUID ?? job.volumeUUID)
                let renameAlreadyDone = intent.renameSnapshot != nil &&
                    !fm.fileExists(atPath: original.path) && fm.fileExists(atPath: target.path)
                guard renameAlreadyDone || diskSize(original.path) >= job.diskBytes else {
                    throw CommandError("Original partial file is missing or shorter than recorded.")
                }
                if !renameAlreadyDone, intent.renameSnapshot == nil,
                   fm.fileExists(atPath: original.path), !fm.fileExists(atPath: target.path),
                   VerifiedMove.sameVolume(original.deletingLastPathComponent(), target.deletingLastPathComponent()) {
                    intent.renameSnapshot = try VerifiedMove.snapshot(original)
                    let recorded = intent
                    update(id) { $0.pendingMove = recorded }
                    persist()
                    guard storageError == nil else {
                        throw CommandError("Could not journal the atomic rename; original file retained.")
                    }
                }
            }
        } catch { moveFailed(id, error.localizedDescription); return }
        let recordedIntent = intent
        moving[id] = recordedIntent.renameSnapshot == nil ? "Copying and verifying partial file…" : "Moving on the same volume…"
        DispatchQueue.global(qos: .utility).async { [weak self] in
            do {
                let fm = FileManager.default
                let initial = try? VerifiedMove.state(original)
                var size: Int64
                if fm.fileExists(atPath: target.path) {
                    // Replay after a crash between the copy and path commit.
                    // Never overwrite a conflicting destination.
                    size = try VerifiedMove.size(target)
                    if fm.fileExists(atPath: original.path) {
                        guard try VerifiedMove.size(original) == size,
                              try VerifiedMove.hash(original) == VerifiedMove.hash(target) else {
                            throw CommandError("Existing destination does not match original; both files retained.")
                        }
                    } else if let snapshot = recordedIntent.renameSnapshot {
                        guard try VerifiedMove.matches(target, snapshot: snapshot) else {
                            throw CommandError("Renamed destination does not match journaled file identity; data retained.")
                        }
                    } else if !alreadyCommitted || size != job.diskBytes {
                        throw CommandError("Cannot verify interrupted relocation; files retained.")
                    }
                } else if alreadyCommitted {
                    throw CommandError("Committed destination is unavailable.")
                } else if let snapshot = recordedIntent.renameSnapshot,
                          try VerifiedMove.renameExclusive(original, to: target, expected: snapshot) {
                    size = snapshot.state.size
                } else {
                    var last = Date.distantPast
                    size = try VerifiedMove.copy(original, to: target) { copied in
                        if Date().timeIntervalSince(last) > 0.5 {
                            last = Date()
                            DispatchQueue.main.async { [weak self] in
                                self?.moving[id] = "Copying " + ByteCountFormatter.string(fromByteCount: copied, countStyle: .file)
                            }
                        }
                    }
                }
                let verifiedSize = size
                DispatchQueue.main.async { [weak self] in
                    guard let self = self else { return }
                    do {
                        try self.checkVolume(target.deletingLastPathComponent(), expected: recordedIntent.volumeUUID)
                        if verifiedSize > 0 { guard try VerifiedMove.size(target) == verifiedSize else { throw CommandError("Verified destination changed.") } }
                    } catch { self.moveFailed(id, error.localizedDescription); return }
                    // Commit the authoritative path independently of Keychain.
                    self.update(id) { $0.path = target.path; $0.volumeUUID = recordedIntent.volumeUUID; $0.diskBytes = verifiedSize; $0.message = "Verified destination." }
                    self.persist()
                    guard self.storageError == nil else {
                        self.update(id) { $0.path = job.path; $0.volumeUUID = job.volumeUUID; $0.diskBytes = job.diskBytes }
                        self.moveFailed(id, "Could not commit new path; file retained at original or destination. Retry Move."); return
                    }
                    // If a command is available, update its cache; a stale
                    // cached path is okay because history is authoritative.
                    if self.restoreCommand(id), let spec = self.specs[id] {
                        let relocated = spec.relocated(to: target)
                        self.specs[id] = relocated
                        try? self.vault.save(relocated, id: id)
                    }
                    var retained = false
                    if self.fm.fileExists(atPath: original.path) {
                        let current = try? VerifiedMove.state(original)
                        // Require fresh size, inode, device and mtime before deletion.
                        let originalVolumeOK = (try? self.checkVolume(original.deletingLastPathComponent(), expected: recordedIntent.sourceVolumeUUID)) != nil
                        if originalVolumeOK, (try? VerifiedMove.size(target)) == verifiedSize,
                           let initial = initial, current == initial {
                            do { try self.fm.removeItem(at: original) } catch { retained = true }
                        } else { retained = true }
                    }
                    self.update(id) { $0.pendingMove = nil; $0.message = retained ? "Moved; original retained for safety." : "Moved to destination." }
                    self.persist()
                    self.moveTargets[id] = nil; self.moving[id] = nil
                    if recordedIntent.resume && !wasComplete { self.resume(id) }
                }
            } catch {
                DispatchQueue.main.async { [weak self] in
                    self?.moveFailed(id, "Relocation pending: " + error.localizedDescription)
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
                if let job = jobs.first(where: { $0.id == id }), !job.status.active, job.status != .completed, job.pendingMove == nil {
                    resume(id)
                }
            }
            try fm.removeItem(at: updateCheckpoint)
        } catch { storageError = "Update resume checkpoint could not be read." }
    }

    func remove(_ id: UUID) {
        guard let job = jobs.first(where: { $0.id == id }), !job.status.active, moving[id] == nil, job.pendingMove == nil else { return }
        jobs.removeAll { $0.id == id }; specs[id] = nil; vault.remove(id); logs[id] = nil; persist()
    }
    func clearFinished() {
        let removable = Set(jobs.filter { $0.status == .completed && moving[$0.id] == nil && $0.pendingMove == nil }.map(\.id))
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
