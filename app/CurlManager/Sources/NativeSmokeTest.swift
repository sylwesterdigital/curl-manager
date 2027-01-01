import Foundation

private func check(_ condition: @autoclosure () -> Bool, _ message: String) throws {
    if !condition() { throw CommandError(message) }
}
private func rejects(_ command: String, folder: URL) throws {
    do { _ = try CurlCommand.parse(command, directory: folder) }
    catch { return }
    throw CommandError("Unsafe or unsupported command accepted")
}
func runSelfTest() throws {
    try runTransferListTests()
    let folder = URL(fileURLWithPath: "/tmp/example folder", isDirectory: true)
    let s = try CurlCommand.parse("curl -fL -C- -o 'hello world.zip' -H 'Authorization: Bearer secret' 'https://example.org/archive/test.zip?token=foo&x=1'", directory: folder)
    try check(s.group == "example.org/archive", "Grouping")
    try check(s.destination.path == "/tmp/example folder/hello world.zip", "Destination")
    try check(s.initialResume && s.explicitDestination, "Resume")
    try check(s.arguments.contains("Authorization: Bearer secret"), "Literal header")
    try check(!s.sourceLabel.contains("token="), "Source label leaked query")
    try check(s.processArguments(resume: true).first == "--disable", "curlrc protection")
    try check(s.processArguments(resume: true).contains("--continue-at"), "Resume option")
    let remote = try CurlCommand.parse("curl -sSLO https://example.org/archive/file.tar.gz", directory: folder)
    try check(remote.destination.lastPathComponent == "file.tar.gz", "Remote filename")
    try check(!remote.arguments.contains("--silent"), "Progress suppression")
    let alternate = URL(fileURLWithPath: "/tmp/alternate folder", isDirectory: true)
    let overridden = try CurlCommand.parse("curl -vL -o '/tmp/elsewhere/my file.zip' https://example.org/a.zip",
                                           directory: folder, destinationFolder: alternate, verbose: true)
    try check(overridden.destination.path == "/tmp/alternate folder/my file.zip", "Destination override")
    try check(overridden.directory == folder, "Working directory preserved")
    try check(overridden.processArguments(resume: false).contains("--verbose"), "Verbose switch")
    let quiet = try CurlCommand.parse("curl -vO https://example.org/a.zip", directory: folder, verbose: false)
    try check(!quiet.processArguments(resume: false).contains("--verbose"), "Verbose switch disabled")
    let multiline = "curl -L " + "\\" + "\n" + " --url=https://example.org/a.zip"
    let joined = try CurlCommand.parse(multiline, directory: folder)
    try check(joined.destination.lastPathComponent == "a.zip", "Line continuation")
    for bad in ["curl https://example.org/x; rm -rf /", "curl --config hidden https://example.org/x",
                "curl https://example.org/a https://example.org/b", "curl -o - https://example.org/x",
                "curl --next https://example.org/x", "curl file:///etc/passwd", "curl -X POST https://example.org/x",
                "curl -C 100 https://example.org/x", "curl 'https://example.org/x"] {
        try rejects(bad, folder: folder)
    }
    let pasted = "  curl -L " + "\\" + "\n" + " -o 'archive with spaces.zip' 'https://example.org/a.zip?key=x&y=z'\n"
    try check(CurlCommand.clipboardCommand(pasted) == pasted, "Clipboard command was modified")
    let quotedExecutable = "'/usr/bin/curl' -O https://example.org/file.zip"
    try check(CurlCommand.clipboardCommand(quotedExecutable) == quotedExecutable, "Quoted curl executable not recognized")
    let incomplete = "curl -H 'Authorization: Bearer"
    try check(CurlCommand.clipboardCommand(incomplete) == incomplete, "Incomplete curl command should open editable draft")
    try check(CurlCommand.clipboardCommand("curl --unsupported https://example.org/file.zip") != nil, "Unsupported options should open editable draft")
    try check(CurlCommand.clipboardCommand("https://example.org/a.zip") == nil, "Bare URL should not be treated as a curl command")
    try check(CurlCommand.clipboardCommand("echo curl -O https://example.org/file.zip") == nil, "Unrelated clipboard text accepted")
    try check(CurlCommand.clipboardCommand("curling") == nil, "Executable prefix mistaken for curl")
    try check(CurlCommand.clipboardCommand("  \n") == nil, "Empty clipboard accepted")
    try rejects("curl --unsupported https://example.org/file.zip", folder: folder)
    try check(LegacyRecovery.candidate("example.org/a file.zip")?.absoluteString == "https://example.org/a%20file.zip", "Legacy URL reconstruction")
    try check(LegacyRecovery.candidate("user@example.org/a") == nil, "Unsafe legacy host accepted")
    let progress = " 41 100M 41 41.0M 0 0 12.3M 0 0:00:08 0:00:03 0:00:05 12.3M"
    let m = CurlMeter.parse(progress)
    try check(m?.percent == 41 && m?.received == "41.0M" && m?.left == "0:00:05" && m?.averageDownload == "12.3M", "Progress parsing")
    let unknown = CurlMeter.parse(" 0 0 0 10k 0 0 100 0 --:--:-- 0:00:01 --:--:-- 100")
    try check(unknown != nil && unknown?.fraction == nil, "Unknown size")
    try check(CurlMeter.parse("curl: (22) HTTP error") == nil, "Error mistaken for meter")
    var parser = MeterLines()
    let first = parser.feed(Data("head\r 41 100".utf8))
    let second = parser.feed(Data("M\rfinal\n".utf8))
    try check(first == ["head"] && second == [" 41 100M", "final"], "Fragmented pipe parsing")
    try check(parser.finish().isEmpty, "Unexpected pending data")
    let merged = CurlMeter.parse(progress + "* Connected to localhost")
    try check(merged?.currentSpeed == "12.3M", "Meter mixed with verbose output")
    var pending = MeterLines()
    _ = pending.feed(Data(("\r" + progress).utf8))
    try check(pending.pendingMeter?.percent == 41, "Complete meter without trailing newline")
}

private func runTransferListTests() throws {
    try check(TransferMetrics.quantity("1.2M")! > TransferMetrics.quantity("950k")!, "Numeric speed units")
    try check(TransferMetrics.quantity("0") == 0 && TransferMetrics.quantity("—") == nil, "Unknown speed")
    try check(TransferMetrics.quantity("-1") == nil && TransferMetrics.quantity("NaN") == nil, "Invalid quantities")
    func make(_ name: String, date: TimeInterval, status: TransferStatus, bytes: Int64,
              total: String, speed: String) -> Transfer {
        var job = Transfer(id: UUID(), group: "example.org", source: "example.org/" + name,
                           path: "/tmp/list-tests/" + name, created: Date(timeIntervalSince1970: date), status: status)
        job.diskBytes = bytes
        job.meter.total = total
        job.meter.currentSpeed = speed
        return job
    }
    let first = make("Archive 10.zip", date: 20, status: .running, bytes: 800, total: "1000", speed: "950k")
    let second = make("Archive 2.zip", date: 10, status: .running, bytes: 300, total: "1000", speed: "1.2M")
    let paused = make("caf%C3%A9%20archive.zip", date: 30, status: .stopped, bytes: 400, total: "—", speed: "5M")
    let complete = make("finished.zip", date: 5, status: .completed, bytes: 1000, total: "1000", speed: "3M")
    let failed = make("error.zip", date: 40, status: .failed, bytes: 5, total: "—", speed: "—")
    let jobs = [first, second, paused, complete, failed]
    func list(_ sort: TransferSort, _ reversed: Bool = false, query: String = "", filter: TransferFilter = .all,
              moving: [UUID: String] = [:], live: [UUID: LiveTransfer] = [:]) -> [UUID] {
        TransferList.visible(jobs, live: live, moving: moving, query: query, filter: filter,
                             sort: sort, reversed: reversed).map(\.id)
    }
    try check(list(.progress) == [complete.id, first.id, second.id, failed.id, paused.id], "Highest progress ordering")
    try check(list(.progress, true) == [second.id, first.id, complete.id, failed.id, paused.id], "Lowest progress with unknown last")
    try check(list(.speed) == [second.id, first.id, failed.id, paused.id, complete.id], "Fastest transfer numeric ordering")
    try check(list(.speed, true) == [first.id, second.id, failed.id, paused.id, complete.id], "Slowest measurable transfer ordering")
    try check(Array(list(.name, false, query: "ARCHIVE ").prefix(2)) == [second.id, first.id], "Natural filename order")
    try check(Array(list(.name, true, query: "ARCHIVE ").suffix(2)) == [first.id, second.id], "Reverse filename order")
    try check(list(.name, false, query: "CAFE ARCHIVE") == [paused.id], "Case and diacritic insensitive decoded filename search")
    try check(list(.newest, false, query: "/TMP/LIST-TESTS", filter: .finished) == [complete.id], "Search combined with status")
    try check(list(.newest, false, filter: .paused) == [paused.id], "Paused filter")
    try check(list(.newest, false, filter: .failed) == [failed.id], "Failed filter")
    try check(list(.newest, false, filter: .active, moving: [paused.id:"Moving"]) == [paused.id, first.id, second.id], "Active includes relocation")
    try check(list(.newest, true).first == complete.id, "Oldest first")
    var resumed = first
    resumed.resumed = true; resumed.resumeOffset = 400; resumed.diskBytes = 700; resumed.meter.total = "600"
    let metrics = TransferMetrics(job: resumed, live: nil)
    try check(metrics.fullTotal == 1000 && abs((metrics.fraction ?? -1) - 0.7) < 0.00001, "Resumed transfer progress uses original offset")
    let settings = TransferListSettings(defaults: nil)
    settings.query = "archive"; settings.filter = .active
    try check(settings.isFiltered, "Filter state")
    settings.resetFilters()
    try check(!settings.isFiltered && settings.query.isEmpty && settings.filter == .all, "Reset filters")
}

func runIntegrationTest(base: String) throws {
    let fm = FileManager.default
    let folder = fm.temporaryDirectory.appendingPathComponent("curl-manager-test-\(UUID())", isDirectory: true)
    try fm.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    defer { try? fm.removeItem(at: folder) }
    let history = folder.appendingPathComponent("state/history.json")
    let vault = MemoryCommandVault()
    let store = TransferStore(historyOverride: history, directoryOverride: folder, commandVault: vault)
    defer { store.stopAll() }
    func wait(_ description: String, timeout: TimeInterval = 20, until predicate: () -> Bool) throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !predicate() && Date() < deadline {
            _ = RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.03))
        }
        try check(predicate(), "Timed out: " + description)
    }
    let destination = folder.appendingPathComponent("selected-folder", isDirectory: true)
    try fm.createDirectory(at: destination, withIntermediateDirectories: false)
    try store.add("curl --noproxy '*' --limit-rate 32k -o '/tmp/ignored-folder/one.bin' '\(base)/fixture.bin'",
                  in: folder, destinationFolder: destination, verbose: true)
    try store.add("curl --noproxy '*' --limit-rate 32k -o two.bin '\(base)/fixture.bin'", in: folder, verbose: false)
    try check(store.activeCount == 2, "Transfers are not concurrent")
    guard let one = store.jobs.first(where: { $0.name == "one.bin" })?.id else { throw CommandError("Missing transfer") }
    // Regression: live meter, diagnostics and elapsed time must arrive well
    // before curl exits, not merely after EOF of a buffered stderr pipe.
    try wait("live progress and verbose output before completion", timeout: 5) {
        guard let first = store.jobs.first(where: { $0.id == one }),
              let second = store.jobs.first(where: { $0.name == "two.bin" }) else { return false }
        return first.status == .running && second.status == .running
            && first.meter.percent > 0 && first.meter.percent < 100
            && second.meter.percent > 0 && second.meter.percent < 100
            && first.diskBytes > 0 && (store.live[one]?.elapsed ?? 0) > 0
            && (store.logs[one] ?? []).contains(where: { $0.contains("HTTP/") })
    }
    try wait("first partial") {
        let file = destination.appendingPathComponent("one.bin")
        let attr = try? fm.attributesOfItem(atPath: file.path)
        let bytes = (attr?[.size] as? NSNumber)?.intValue ?? 0
        return bytes > 0 && bytes < 262144
    }
    let movedFolder = folder.appendingPathComponent("moved-folder", isDirectory: true)
    try fm.createDirectory(at: movedFolder, withIntermediateDirectories: false)
    store.move(one, to: movedFolder)
    try wait("move and resume") {
        store.jobs.first(where: { $0.id == one })?.path == movedFolder.appendingPathComponent("one.bin").path && !store.isMigrating
    }
    try check(!fm.fileExists(atPath: destination.appendingPathComponent("one.bin").path), "Original partial file was not released")
    try wait("complete transfers") { store.activeCount == 0 }
    try check(store.jobs.count == 2 && store.jobs.allSatisfy { $0.status == .completed }, "Unexpected transfer state: \(store.jobs.map { $0.status.rawValue })")
    let expected = Data((0..<262144).map { UInt8($0 % 251) })
    let oneData = try Data(contentsOf: movedFolder.appendingPathComponent("one.bin"))
    let twoData = try Data(contentsOf: folder.appendingPathComponent("two.bin"))
    try check(oneData == expected && twoData == expected, "Downloaded bytes mismatch")
    let saved = TransferStore(historyOverride: history, directoryOverride: folder, commandVault: vault)
    try check(saved.jobs.count == 2 && saved.jobs.allSatisfy { $0.status == .completed }, "History did not survive reopening")
    try check(saved.canRetry(one), "Vault did not retain the moved command")
    let savedCommand = try vault.load(one)
    try check(savedCommand?.destination.path == movedFolder.appendingPathComponent("one.bin").path, "Vault did not retain the moved path")
    let rawHistory = try String(contentsOf: history, encoding: .utf8)
    try check(!rawHistory.contains("--noproxy"), "Command leaked into history")
    let importedFolder = folder.appendingPathComponent("bridge", isDirectory: true)
    try fm.createDirectory(at: importedFolder, withIntermediateDirectories: false)
    let importedFile = importedFolder.appendingPathComponent("bridge.bin")
    try Data(expected.prefix(65536)).write(to: importedFile)
    let originalPath = folder.appendingPathComponent("bridge.bin").path
    let oldSpec = try CurlCommand.parse("curl --noproxy '*' -o '\(originalPath)' '\(base)/fixture.bin'", directory: folder)
    let entry = MigrationEntry(id: UUID(), args: oldSpec.processArguments(resume: false), source: originalPath,
                               destination: importedFile.path, directory: folder.path, stage: "ready", size: 65536, completed: false)
    let device = (try fm.attributesOfItem(atPath: importedFolder.path))[.systemNumber] as? NSNumber
    guard let number = device else { throw CommandError("Missing filesystem device") }
    let handoff = MigrationHandoff(format: 1, ready: true, device: number.int64Value, entries: [entry])
    let handoffPath = history.deletingLastPathComponent().appendingPathComponent("migration-handoff.json")
    try JSONEncoder().encode(handoff).write(to: handoffPath)
    try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: handoffPath.path)
    saved.importHandoff()
    try wait("bridge resume") { saved.jobs.first(where: { $0.id == entry.id })?.status == .completed }
    try check(!fm.fileExists(atPath: handoffPath.path), "Consumed migration did not clear temporary arguments")
    let migrated = try Data(contentsOf: importedFile)
    try check(migrated == expected, "Migrated file does not match original fixture")
    // A previously stopped transfer may have only a safe history record.
    let legacyFile = folder.appendingPathComponent("legacy.bin")
    try Data(expected.prefix(32768)).write(to: legacyFile)
    let legacySpec = try CurlCommand.parse("curl --noproxy '*' -o legacy.bin '\(base)/fixture.bin'", directory: folder)
    var legacy = Transfer(id: UUID(), group: legacySpec.group, source: legacySpec.sourceLabel,
                          path: legacyFile.path, created: Date(), status: .stopped)
    legacy.diskBytes = 32768
    let legacyHistory = history.deletingLastPathComponent().appendingPathComponent("legacy.json")
    try JSONEncoder().encode([legacy]).write(to: legacyHistory)
    let recovered = TransferStore(historyOverride: legacyHistory, directoryOverride: folder, commandVault: vault)
    try check(!recovered.canRetry(legacy.id), "Legacy transfer unexpectedly has a command")
    do {
        try recovered.attach(legacy.id, command: "curl '\(base)/wrong.bin'")
        throw CommandError("Wrong recovery URL was accepted")
    } catch let error as CommandError {
        try check(error.message != "Wrong recovery URL was accepted", error.message)
    }
    try recovered.attach(legacy.id, command: "curl --noproxy '*' -o ignored.bin '\(base)/fixture.bin'")
    recovered.move(legacy.id, to: movedFolder)
    try wait("legacy move and resume") { recovered.jobs.first?.status == .completed }
    let recoveredBytes = try Data(contentsOf: movedFolder.appendingPathComponent("legacy.bin"))
    try check(recoveredBytes == expected && !fm.fileExists(atPath: legacyFile.path), "Legacy migration lost bytes")
    // Simulate an older record without any Keychain entry. Relocate first,
    // then verify the exact prefix with an HTTP Range request on loopback.
    let autoFile = folder.appendingPathComponent("auto-legacy.bin")
    try Data(expected.prefix(32768)).write(to: autoFile)
    var auto = Transfer(id: UUID(), group: legacySpec.group, source: legacySpec.sourceLabel,
                        path: autoFile.path, created: Date(), status: .stopped)
    auto.diskBytes = 32768
    let wrongFile = folder.appendingPathComponent("mismatch.bin")
    let wrongBytes = Data(repeating: 255, count: 32768)
    try wrongBytes.write(to: wrongFile)
    var wrong = Transfer(id: UUID(), group: legacySpec.group, source: legacySpec.sourceLabel,
                         path: wrongFile.path, created: Date(), status: .stopped)
    wrong.diskBytes = 32768
    let automaticHistory = history.deletingLastPathComponent().appendingPathComponent("automatic.json")
    try JSONEncoder().encode([auto, wrong]).write(to: automaticHistory)
    let automatic = TransferStore(historyOverride: automaticHistory, directoryOverride: folder, commandVault: vault,
                                  legacyResolver: { transfer in
        try LegacyRecovery.verify(url: URL(string: base + "/fixture.bin")!,
                                  partial: URL(fileURLWithPath: transfer.path), allowHTTP: true)
    })
    automatic.move(auto.id, to: movedFolder)
    try wait("automatic verified move and resume") { automatic.jobs.first(where: { $0.id == auto.id })?.status == .completed }
    let autoBytes = try Data(contentsOf: movedFolder.appendingPathComponent("auto-legacy.bin"))
    try check(autoBytes == expected && !fm.fileExists(atPath: autoFile.path), "Automatic recovery did not preserve bytes")
    let autoCommand = try vault.load(auto.id)
    try check(autoCommand?.arguments.contains("If-Range: \"curl-manager-fixture-v1\"") == true, "Recovered validator was not retained")
    automatic.move(wrong.id, to: movedFolder)
    try wait("mismatched source rejected after relocation") { automatic.jobs.first(where: { $0.id == wrong.id })?.needsSource == true && automatic.activeCount == 0 }
    let mismatchAfterMove = try Data(contentsOf: movedFolder.appendingPathComponent("mismatch.bin"))
    try check(mismatchAfterMove == wrongBytes && !fm.fileExists(atPath: wrongFile.path), "Failed recovery did not preserve moved bytes")
    try check(!automatic.canRetry(wrong.id), "Mismatched source was attached")
    // Replay a journal after a verified copy was published but before history
    // committed. The original is deleted only after both copies compare equal.
    let replayOriginal = folder.appendingPathComponent("replay.bin")
    let replayTarget = movedFolder.appendingPathComponent("replay.bin")
    let replayData = Data(expected.prefix(16384))
    try replayData.write(to: replayOriginal)
    try replayData.write(to: replayTarget)
    var replay = Transfer(id: UUID(), group: legacySpec.group, source: legacySpec.sourceLabel,
                          path: replayOriginal.path, created: Date(), status: .stopped)
    replay.diskBytes = 16384
    replay.pendingMove = MoveIntent(source: replayOriginal.path, destination: replayTarget.path, volumeUUID: nil, resume: false)
    let replayHistory = history.deletingLastPathComponent().appendingPathComponent("replay.json")
    try JSONEncoder().encode([replay]).write(to: replayHistory)
    let replayStore = TransferStore(historyOverride: replayHistory, directoryOverride: folder, commandVault: vault)
    replayStore.recoverPendingMoves()
    try wait("interrupted relocation replay") { replayStore.jobs.first?.path == replayTarget.path && replayStore.jobs.first?.pendingMove == nil && !replayStore.isMigrating }
    let replayBytes = try Data(contentsOf: replayTarget)
    try check(replayBytes == replayData && !fm.fileExists(atPath: replayOriginal.path), "Journal replay lost partial bytes")
    // Same-volume rename avoids a full copy. Journal replay also works when
    // the OS rename succeeds immediately before the history commit.
    let atomicOriginal = folder.appendingPathComponent("atomic.bin")
    let atomicTarget = movedFolder.appendingPathComponent("atomic.bin")
    try replayData.write(to: atomicOriginal)
    let snapshot = try VerifiedMove.snapshot(atomicOriginal)
    var atomic = Transfer(id: UUID(), group: legacySpec.group, source: legacySpec.sourceLabel,
                          path: atomicOriginal.path, created: Date(), status: .stopped)
    atomic.diskBytes = Int64(replayData.count)
    atomic.pendingMove = MoveIntent(source: atomicOriginal.path, destination: atomicTarget.path, volumeUUID: nil,
                                   resume: false, renameSnapshot: snapshot)
    let atomicHistory = history.deletingLastPathComponent().appendingPathComponent("atomic.json")
    try JSONEncoder().encode([atomic]).write(to: atomicHistory)
    // Simulate crash after a native same-volume rename.
    try fm.moveItem(at: atomicOriginal, to: atomicTarget)
    let atomicStore = TransferStore(historyOverride: atomicHistory, directoryOverride: folder, commandVault: vault)
    atomicStore.recoverPendingMoves()
    try wait("atomic rename replay") { atomicStore.jobs.first?.path == atomicTarget.path && atomicStore.jobs.first?.pendingMove == nil && !atomicStore.isMigrating }
    let atomicBytes = try Data(contentsOf: atomicTarget)
    try check(atomicBytes == replayData && !fm.fileExists(atPath: atomicOriginal.path), "Renamed file was not recovered")
    // Existing destination must never be overwritten by the exclusive rename.
    let collisionSource = folder.appendingPathComponent("collision-source.bin")
    let collisionTarget = folder.appendingPathComponent("collision-target.bin")
    try replayData.write(to: collisionSource)
    try wrongBytes.write(to: collisionTarget)
    let collisionSnapshot = try VerifiedMove.snapshot(collisionSource)
    do {
        let renamed = try VerifiedMove.renameExclusive(collisionSource, to: collisionTarget, expected: collisionSnapshot)
        try check(!renamed, "Exclusive rename overwrote an existing file")
    } catch { /* expected collision refusal */ }
    let collisionBytes = try Data(contentsOf: collisionTarget)
    let sourceBytes = try Data(contentsOf: collisionSource)
    try check(collisionBytes == wrongBytes && sourceBytes == replayData, "Collision damaged source or destination")
    // Exercise the cross-volume copy code even on single-volume test runners.
    let verifiedCopy = folder.appendingPathComponent("verified-copy.bin")
    let copied = try VerifiedMove.copy(collisionSource, to: verifiedCopy) { _ in }
    let copiedBytes = try Data(contentsOf: verifiedCopy)
    try check(copied == Int64(replayData.count) && copiedBytes == replayData, "Verified copy bytes differ")
    // The update checkpoint contains IDs only, and restarts exactly the active
    // transfer with its existing partial file on the next launch.
    try saved.add("curl --noproxy '*' --limit-rate 64k -o checkpoint.bin '\(base)/fixture.bin'", in: folder, verbose: false)
    guard let checkpoint = saved.jobs.first(where: { $0.name == "checkpoint.bin" })?.id else { throw CommandError("Missing checkpoint transfer") }
    try wait("checkpoint partial") { (saved.jobs.first(where: { $0.id == checkpoint })?.diskBytes ?? 0) > 0 && saved.activeCount == 1 }
    try saved.pauseForUpdate()
    try wait("checkpoint paused") { saved.activeCount == 0 }
    let reopened = TransferStore(historyOverride: history, directoryOverride: folder, commandVault: vault)
    reopened.resumeAfterUpdate()
    try wait("checkpoint resumed") { reopened.jobs.first(where: { $0.id == checkpoint })?.status == .completed }
    let checkpointData = try Data(contentsOf: folder.appendingPathComponent("checkpoint.bin"))
    try check(checkpointData == expected, "Checkpoint resume lost bytes")

}
