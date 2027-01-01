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
    let path: String
    let created: Date
    var status: TransferStatus
    var meter = CurlMeter()
    var exitCode: Int32? = nil
    var resumed = false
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
    @Published private(set) var live: [UUID: LiveTransfer] = [:]
    private var monitor: Timer?
    @Published var directory: URL {
        didSet { UserDefaults.standard.set(directory.path, forKey: "downloadDirectory") }
    }
    private var specs: [UUID: DownloadSpec] = [:]
    private var processes: [UUID: Process] = [:]
    private var lastSave = Date.distantPast
    private let history: URL
    private let fm = FileManager.default
    var activeCount: Int { jobs.filter { $0.status.active }.count }

    init(historyOverride: URL? = nil, directoryOverride: URL? = nil) {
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
                    jobs[i].message = "App closed unexpectedly. Re-paste command with -C - to resume."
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
        let dest = spec.destination
        let isActive = jobs.contains { $0.status.active && URL(fileURLWithPath: $0.path).resolvingSymlinksInPath() == dest.resolvingSymlinksInPath() }
        guard !isActive else { throw CommandError("Another transfer is already writing to this file.") }
        if let attributes = try? fm.attributesOfItem(atPath: dest.path) {
            guard attributes[.type] as? FileAttributeType == .typeRegular else { throw CommandError("The destination exists but is not a regular file.") }
            guard spec.initialResume else {
                throw CommandError("Destination already exists. Choose a different -o path, or use -C - if it is the matching partial file.")
            }
        }
        let transfer = Transfer(id: UUID(), group: spec.group, source: spec.sourceLabel,
                                path: dest.path, created: Date(), status: .starting)
        specs[transfer.id] = spec
        jobs.insert(transfer, at: 0)
        launch(transfer.id, resume: spec.initialResume)
    }

    func canRetry(_ id: UUID) -> Bool { specs[id] != nil }
    func retry(_ id: UUID, resume: Bool) {
        guard let job = jobs.first(where: { $0.id == id }), !job.status.active, specs[id] != nil else { return }
        if jobs.contains(where: { $0.id != id && $0.status.active && URL(fileURLWithPath: $0.path).resolvingSymlinksInPath() == URL(fileURLWithPath: job.path).resolvingSymlinksInPath() }) {
            update(id) { $0.message = "Another transfer is writing this file." }; return
        }
        if let type = (try? fm.attributesOfItem(atPath: job.path))?[.type] as? FileAttributeType, type != .typeRegular {
            update(id) { $0.message = "Destination is not a regular file." }; return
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
                    if $0.status == .stopping {
                        $0.status = .stopped; $0.message = "Partial file retained."
                    } else if code == 0 {
                        $0.status = .completed; $0.meter.percent = 100; $0.message = ""
                    } else {
                        $0.status = .failed; $0.message = "curl exited with code \(code). See terminal output."
                    }
                }
                self.persist()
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

    func remove(_ id: UUID) {
        guard let job = jobs.first(where: { $0.id == id }), !job.status.active else { return }
        jobs.removeAll { $0.id == id }; specs[id] = nil; logs[id] = nil; persist()
    }
    func clearFinished() {
        for job in jobs.filter({ !$0.status.active }) { specs[job.id] = nil; logs[job.id] = nil }
        jobs.removeAll { !$0.status.active }; persist()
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
