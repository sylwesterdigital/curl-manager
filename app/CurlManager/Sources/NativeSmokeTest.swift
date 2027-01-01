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
    let multiline = "curl -L " + "\\" + "\n" + " --url=https://example.org/a.zip"
    let joined = try CurlCommand.parse(multiline, directory: folder)
    try check(joined.destination.lastPathComponent == "a.zip", "Line continuation")
    for bad in ["curl https://example.org/x; rm -rf /", "curl --config hidden https://example.org/x",
                "curl https://example.org/a https://example.org/b", "curl -o - https://example.org/x",
                "curl --next https://example.org/x", "curl file:///etc/passwd", "curl -X POST https://example.org/x",
                "curl -C 100 https://example.org/x", "curl 'https://example.org/x"] {
        try rejects(bad, folder: folder)
    }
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
}

func runIntegrationTest(base: String) throws {
    let fm = FileManager.default
    let folder = fm.temporaryDirectory.appendingPathComponent("curl-manager-test-\(UUID())", isDirectory: true)
    try fm.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    defer { try? fm.removeItem(at: folder) }
    let history = folder.appendingPathComponent("state/history.json")
    let store = TransferStore(historyOverride: history, directoryOverride: folder)
    defer { store.stopAll() }
    func wait(_ description: String, timeout: TimeInterval = 20, until predicate: () -> Bool) throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !predicate() && Date() < deadline {
            _ = RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.03))
        }
        try check(predicate(), "Timed out: " + description)
    }
    try store.add("curl --noproxy '*' --limit-rate 64k -o one.bin '\(base)/fixture.bin'", in: folder)
    try store.add("curl --noproxy '*' --limit-rate 64k -o two.bin '\(base)/fixture.bin'", in: folder)
    try check(store.activeCount == 2, "Transfers are not concurrent")
    guard let one = store.jobs.first(where: { $0.name == "one.bin" })?.id else { throw CommandError("Missing transfer") }
    try wait("first partial") {
        let file = folder.appendingPathComponent("one.bin")
        let attr = try? fm.attributesOfItem(atPath: file.path)
        let bytes = (attr?[.size] as? NSNumber)?.intValue ?? 0
        return bytes > 0 && bytes < 262144
    }
    store.stop(one)
    try wait("stop") { store.jobs.first(where: { $0.id == one })?.status == .stopped }
    store.retry(one, resume: true)
    try wait("complete transfers") { store.activeCount == 0 }
    try check(store.jobs.count == 2 && store.jobs.allSatisfy { $0.status == .completed }, "Unexpected transfer state: \(store.jobs.map { $0.status.rawValue })")
    let expected = Data((0..<262144).map { UInt8($0 % 251) })
    let oneData = try Data(contentsOf: folder.appendingPathComponent("one.bin"))
    let twoData = try Data(contentsOf: folder.appendingPathComponent("two.bin"))
    try check(oneData == expected && twoData == expected, "Downloaded bytes mismatch")
    let saved = TransferStore(historyOverride: history, directoryOverride: folder)
    try check(saved.jobs.count == 2 && saved.jobs.allSatisfy { $0.status == .completed }, "History did not survive reopening")
    try check(!saved.canRetry(one), "Command should not persist with history")
}
