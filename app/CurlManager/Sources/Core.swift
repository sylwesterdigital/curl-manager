import Foundation

struct CommandError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

// Tokenize a pasted command without running a shell, expanding variables,
// evaluating substitutions, executing pipelines, or sourcing a curl config.
enum CommandLexer {
    static func tokens(_ input: String) throws -> [String] {
        var result: [String] = [], token = ""
        var quote: Character? = nil, started = false
        let chars = Array(input.replacingOccurrences(of: "\r\n", with: "\n"))
        var i = 0
        func finish() { if started { result.append(token); token = ""; started = false } }
        while i < chars.count {
            let c = chars[i]; i += 1
            if quote == "'" {
                if c == "'" { quote = nil } else { token.append(c) }
                continue
            }
            if c == "\\" {
                guard i < chars.count else { throw CommandError("Trailing backslash.") }
                let next = chars[i]; i += 1
                if next == "\n" { continue }
                if quote == "\"" && !["\"", "\\", "$", "`"].contains(next) { token.append("\\") }
                token.append(next); started = true; continue
            }
            if let q = quote {
                if c == q { quote = nil }
                else {
                    if c == "`" || c == "$" { throw CommandError("Shell expansions are not supported; paste the literal value or use single quotes.") }
                    token.append(c)
                }
                continue
            }
            if c == "'" || c == "\"" { quote = c; started = true; continue }
            if c.isWhitespace { finish(); continue }
            if [";", "|", "&", ">", "<", "`", "$", "(", ")"].contains(c) {
                throw CommandError("Shell operators and expansions are not supported. Quote literal URL values; paste one curl command.")
            }
            token.append(c); started = true
        }
        guard quote == nil else { throw CommandError("Unclosed quotation mark.") }
        finish()
        return result
    }
}

struct DownloadSpec: Codable {
    let url: URL
    let arguments: [String]
    let destination: URL
    let directory: URL
    let group: String
    let sourceLabel: String
    let explicitDestination: Bool
    let initialResume: Bool
    let verbose: Bool

    func relocated(to target: URL) -> DownloadSpec {
        DownloadSpec(url: url, arguments: arguments, destination: target, directory: directory,
                     group: group, sourceLabel: sourceLabel, explicitDestination: true,
                     initialResume: true, verbose: verbose)
    }

    func processArguments(resume: Bool) -> [String] {
        // --disable must be first: do not import terminal ~/.curlrc options that
        // could redirect output, disable progress or execute another transfer.
        var args = ["--disable", "--globoff", "--location", "--fail", "--show-error", "--proto", "=http,https", "--proto-redir", "=http,https"]
        args += arguments
        if verbose { args.append("--verbose") }
        if resume { args += ["--continue-at", "-"] }
        args += ["--output", destination.path, "--url", url.absoluteString]
        return args
    }
}

enum CurlCommand {
    private static let executables: Set<String> = ["curl", "/usr/bin/curl", "/opt/homebrew/bin/curl", "/usr/local/bin/curl"]

    // Classify only the executable, not the whole command: an incomplete or
    // unsupported curl command can still be edited in the creation dialog.
    // This does not execute, normalize, or log clipboard contents.
    static func clipboardCommand(_ text: String) -> String? {
        guard text.utf8.count <= 1_048_576 else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let tokens = try? CommandLexer.tokens(trimmed),
           let first = tokens.first, executables.contains(first) { return text }
        let first = trimmed.split(whereSeparator: { $0.isWhitespace }).first.map(String.init) ?? ""
        let unquoted = first.trimmingCharacters(in: CharacterSet(charactersIn: "'\""))
        return executables.contains(unquoted) ? text : nil
    }

    private static let flagOptions: Set<String> = [
        "location", "fail", "show-error", "remote-name", "silent", "progress-bar",
        "compressed", "ipv4", "ipv6", "http1.0", "http1.1", "http2",
        "retry-all-errors", "retry-connrefused", "insecure", "create-dirs", "globoff",
        "no-keepalive", "tcp-nodelay", "disable", "verbose", "no-verbose"
    ]
    private static let valueOptions: Set<String> = [
        "url", "output", "continue-at", "header", "user-agent", "referer", "cookie",
        "user", "oauth2-bearer", "proxy", "proxy-user", "noproxy", "connect-timeout",
        "max-time", "retry", "retry-delay", "retry-max-time", "limit-rate",
        "speed-limit", "speed-time", "cacert", "cert", "key", "request", "resolve"
    ]
    private static let short: [Character:String] = [
        "L":"location", "f":"fail", "S":"show-error", "O":"remote-name", "s":"silent",
        "#":"progress-bar", "4":"ipv4", "6":"ipv6", "0":"http1.0", "k":"insecure",
        "g":"globoff", "q":"disable", "o":"output", "C":"continue-at", "H":"header",
        "A":"user-agent", "e":"referer", "b":"cookie", "u":"user", "x":"proxy",
        "U":"proxy-user", "m":"max-time", "Y":"speed-limit", "y":"speed-time",
        "X":"request", "E":"cert", "v":"verbose"
    ]
    static func fromMigration(args: [String], source: String, destination: String, directory: String) throws -> DownloadSpec {
        let prefix = ["--disable", "--globoff", "--location", "--fail", "--show-error", "--proto", "=http,https", "--proto-redir", "=http,https"]
        guard args.count >= prefix.count + 4, Array(args.prefix(prefix.count)) == prefix,
              args[args.count - 4] == "--output", args[args.count - 3] == source,
              args[args.count - 2] == "--url", source.hasPrefix("/"), destination.hasPrefix("/"), directory.hasPrefix("/") else {
            throw CommandError("Migration arguments do not match curl-manager's download format.")
        }
        let src = URL(fileURLWithPath: source)
        let dst = URL(fileURLWithPath: destination).standardizedFileURL
        guard src.lastPathComponent == dst.lastPathComponent else { throw CommandError("Migration filename changed.") }
        func quote(_ token: String) -> String { "'" + token.replacingOccurrences(of: "'", with: "'\\''") + "'" }
        let command = (["curl"] + Array(args.dropFirst(prefix.count))).map(quote).joined(separator: " ")
        let spec = try parse(command, directory: URL(fileURLWithPath: directory, isDirectory: true),
                             destinationFolder: dst.deletingLastPathComponent(), verbose: true)
        return spec.relocated(to: dst)
    }

    static func parse(_ command: String, directory: URL, destinationFolder: URL? = nil, verbose: Bool = true) throws -> DownloadSpec {
        let tokens = try CommandLexer.tokens(command)
        guard let first = tokens.first, executables.contains(first) else {
            throw CommandError("Paste a command beginning with curl.")
        }
        var i = 1, urls: [String] = [], args: [String] = []
        var output: String? = nil, remoteName = false, resume = false, end = false
        func nextValue(_ option: String) throws -> String {
            guard i < tokens.count else { throw CommandError("Missing value for --\(option).") }
            defer { i += 1 }; return tokens[i]
        }
        func apply(_ name: String, _ value: String?) throws {
            switch name {
            case "url":
                guard let value = value else { throw CommandError("Missing URL.") }; urls.append(value)
            case "output":
                guard output == nil, let value = value, !value.isEmpty, value != "-" else {
                    throw CommandError("Use one real output file, not stdout.")
                }; output = value
            case "remote-name": remoteName = true
            case "continue-at":
                guard value == "-" else { throw CommandError("Only automatic resume (-C -) is supported.") }
                resume = true
            case "request":
                guard value?.uppercased() == "GET" else { throw CommandError("Only GET downloads are supported.") }
            case "silent", "progress-bar", "disable", "globoff", "location", "fail", "show-error", "verbose", "no-verbose":
                break // enforce the standard curl progress meter
            default:
                args.append("--" + name)
                if let value = value { args.append(value) }
            }
        }
        while i < tokens.count {
            let t = tokens[i]; i += 1
            if t == "--" && !end { end = true; continue }
            if !end && t.hasPrefix("--") {
                let pair = t.dropFirst(2).split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                guard let part = pair.first else { throw CommandError("Invalid option.") }
                let key = String(part)
                if flagOptions.contains(key) {
                    guard pair.count == 1 else { throw CommandError("Unexpected value for --\(key).") }
                    try apply(key, nil)
                } else if valueOptions.contains(key) {
                    let val: String
                    if pair.count == 2 { val = String(pair[1]) } else { val = try nextValue(key) }
                    try apply(key, val)
                } else { throw CommandError("Unsupported option: --\(key). This version handles one HTTP(S) file per command.") }
            } else if !end && t.hasPrefix("-") && t != "-" {
                let flags = Array(t.dropFirst()); var j = 0
                while j < flags.count {
                    let c = flags[j]; j += 1
                    guard let key = short[c] else { throw CommandError("Unsupported option: -\(c).") }
                    if valueOptions.contains(key) {
                        let val: String
                        if j < flags.count { val = String(flags[j...]) } else { val = try nextValue(key) }
                        try apply(key, val); break
                    }
                    try apply(key, nil)
                }
            } else { urls.append(t) }
        }
        guard urls.count == 1, let url = URL(string: urls[0]),
              ["http","https"].contains(url.scheme?.lowercased() ?? ""),
              let host = url.host, !host.isEmpty else {
            throw CommandError("Provide exactly one HTTP or HTTPS URL.")
        }
        guard !(remoteName && output != nil) else { throw CommandError("Choose either -O or -o, not both.") }
        let components = url.path.split(separator: "/").map(String.init)
        let group = host.lowercased() + (components.count > 1 ? "/" + components[0] : "")
        let rawName = url.lastPathComponent
        let invalid = CharacterSet.controlCharacters.union(CharacterSet(charactersIn: "/:"))
        var filename = rawName.components(separatedBy: invalid).joined(separator: "_")
        if filename.isEmpty || filename == "." || filename == ".." || url.path.hasSuffix("/") { filename = "download" }
        let target: URL
        if let output = output {
            let path = (output as NSString).expandingTildeInPath
            target = path.hasPrefix("/") ? URL(fileURLWithPath: path) : directory.appendingPathComponent(path)
        } else {
            target = directory.appendingPathComponent(filename)
        }
        let original = target.standardizedFileURL
        guard !original.hasDirectoryPath, original.path != "/" else { throw CommandError("Choose an output file, not a directory.") }
        // An explicit folder override changes only the output location, retaining
        // the filename and original working directory for relative input paths.
        let dest = (destinationFolder?.appendingPathComponent(original.lastPathComponent) ?? original).standardizedFileURL
        return DownloadSpec(url: url, arguments: args, destination: dest, directory: directory, group: group,
                            sourceLabel: host + url.path, explicitDestination: output != nil, initialResume: resume, verbose: verbose)
    }
}

struct CurlMeter: Codable, Equatable {
    var percent: Int = 0
    var total = "—", received = "—", xfer = "—", upload = "—"
    var percentReceived = "—", percentXfer = "—"
    var averageDownload = "—", averageUpload = "—"
    var totalTime = "—", spent = "—", left = "—", currentSpeed = "—"

    static func parse(_ line: String) -> CurlMeter? {
        let a = line.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard a.count >= 12, let percent = Int(a[0]), (0...100).contains(percent),
              let r = Int(a[2]), (0...100).contains(r),
              let x = Int(a[4]), (0...100).contains(x),
              a[7].first?.isNumber == true, a[8].contains(":"), a[9].contains(":"), a[10].contains(":") else { return nil }
        // A verbose line can begin immediately after the meter's speed
        // (e.g. "0* Trying ...") without a newline. Preserve the numeric speed.
        let speed = String(a[11].prefix(while: { "0123456789.kKMGTPE".contains($0) }))
        guard !speed.isEmpty else { return nil }
        return CurlMeter(percent: percent, total: a[1], received: a[3], xfer: a[5], upload: a[5],
                         percentReceived: a[2], percentXfer: a[4], averageDownload: a[6], averageUpload: a[7],
                         totalTime: a[8], spent: a[9], left: a[10], currentSpeed: speed)
    }
    var fraction: Double? { total == "0" || total == "—" ? nil : Double(percent) / 100 }
}

// curl terminates progress records with carriage returns, not newlines.
// Preserve partial UTF-8 records across arbitrary pipe read boundaries.
struct MeterLines {
    private var pending = Data()
    mutating func feed(_ data: Data) -> [String] {
        var lines: [String] = []
        for byte in data {
            if byte == 10 || byte == 13 {
                if !pending.isEmpty { lines.append(String(decoding: pending, as: UTF8.self)); pending.removeAll(keepingCapacity: true) }
            } else {
                pending.append(byte)
                if pending.count >= 65536 { lines.append(String(decoding: pending, as: UTF8.self)); pending.removeAll(keepingCapacity: true) }
            }
        }
        return lines
    }
    var pendingMeter: CurlMeter? { CurlMeter.parse(String(decoding: pending, as: UTF8.self)) }
    mutating func finish() -> [String] {
        guard !pending.isEmpty else { return [] }
        let line = String(decoding: pending, as: UTF8.self); pending.removeAll(); return [line]
    }
}
