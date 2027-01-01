import Foundation
import Combine

enum TransferFilter: String, CaseIterable, Hashable {
    case all = "All", active = "Active", paused = "Paused", finished = "Finished", failed = "Failed"
}

enum TransferSort: String, CaseIterable, Hashable {
    case newest = "Date added", progress = "Progress", speed = "Speed", name = "Name"

    func directionLabel(reversed: Bool) -> String {
        switch self {
        case .newest: return reversed ? "Oldest first" : "Newest first"
        case .progress: return reversed ? "Lowest first" : "Highest first"
        case .speed: return reversed ? "Slowest first" : "Fastest first"
        case .name: return reversed ? "Z–A" : "A–Z"
        }
    }

    func directionIcon(reversed: Bool) -> String {
        let ascending = self == .name ? !reversed : reversed
        return ascending ? "arrow.up" : "arrow.down"
    }
}

enum TransferAppearance: String, CaseIterable, Hashable {
    case system = "System", light = "Light", dark = "Dark"

    var icon: String {
        switch self {
        case .system: return "circle.lefthalf.filled"
        case .light: return "sun.max"
        case .dark: return "moon"
        }
    }
}

// Shared by the full and compact layouts of the same window. Only appearance
// and ordering preferences persist; search, filtering and compact mode are session-local.
final class TransferListSettings: ObservableObject {
    private let defaults: UserDefaults?
    @Published var compactMode = false
    @Published var query = ""
    @Published var filter: TransferFilter = .all
    @Published var sort: TransferSort {
        didSet { defaults?.set(sort.rawValue, forKey: "transferList.sort") }
    }
    @Published var reversed: Bool {
        didSet { defaults?.set(reversed, forKey: "transferList.reversed") }
    }
    @Published var appearance: TransferAppearance {
        didSet { defaults?.set(appearance.rawValue, forKey: "transferList.appearance") }
    }

    init(defaults: UserDefaults? = .standard) {
        self.defaults = defaults
        sort = TransferSort(rawValue: defaults?.string(forKey: "transferList.sort") ?? "") ?? .newest
        reversed = defaults?.bool(forKey: "transferList.reversed") ?? false
        appearance = TransferAppearance(rawValue: defaults?.string(forKey: "transferList.appearance") ?? "") ?? .system
    }

    var isFiltered: Bool {
        filter != .all || !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
    func resetFilters() {
        query = ""
        filter = .all
    }
}

extension Transfer {
    // Never change the actual destination name.
    var displayName: String { name.removingPercentEncoding ?? name }
}

// The same numeric measurements drive the full row, compact strip, and sort.
// Curl's abbreviated numbers use binary units. On resume its total is the
// remaining request size, so the pre-existing byte offset must be added.
struct TransferMetrics {
    let job: Transfer
    let live: LiveTransfer?

    static func quantity(_ value: String) -> Double? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let suffixes = ["k": 1, "K": 1, "M": 2, "G": 3, "T": 4, "P": 5, "E": 6]
        let amount: Double
        if let last = trimmed.last, let exponent = suffixes[String(last)],
           let count = Double(trimmed.dropLast()) {
            amount = count * pow(1024.0, Double(exponent))
        } else if let raw = Double(trimmed) {
            amount = raw
        } else { return nil }
        guard amount.isFinite, amount >= 0, amount < Double(Int64.max) else { return nil }
        return amount
    }

    var fullTotal: Double? {
        if job.status == .completed { return Double(job.diskBytes) }
        if let exact = job.expectedBytes, exact >= 0 { return Double(exact) }
        guard let total = Self.quantity(job.meter.total), total > 0 else { return nil }
        if job.resumed && job.resumeOffset == nil { return nil }
        let size = total + Double(job.resumeOffset ?? 0)
        return size > 0 && size < Double(Int64.max) ? size : nil
    }

    var fraction: Double? {
        if job.status == .completed { return 1 }
        if let total = fullTotal, total > 0 {
            return min(0.999, max(0, Double(job.diskBytes) / total))
        }
        if !job.resumed, let meterFraction = job.meter.fraction, meterFraction.isFinite {
            return min(0.999, max(0, meterFraction))
        }
        return nil
    }

    var percentage: String {
        if job.status == .completed { return "100%" }
        guard let fraction = fraction else { return "—" }
        return (job.resumed && job.expectedBytes == nil ? "~" : "") + "\(Int(fraction * 100))%"
    }

    var totalText: String {
        guard let total = fullTotal else { return "?" }
        let size = total >= Double(Int64.max) ? Int64.max : Int64(max(0, total))
        return ByteCountFormatter.string(fromByteCount: size, countStyle: .file)
    }

    var speedBytes: Double? {
        guard job.status.active else { return nil }
        if let speed = Self.quantity(job.meter.currentSpeed) { return speed }
        guard let disk = live?.diskRate, disk.isFinite, disk >= 0, disk < Double(Int64.max) else { return nil }
        return disk
    }

    var speedText: String {
        guard job.status.active else { return "—" }
        if Self.quantity(job.meter.currentSpeed) != nil { return job.meter.currentSpeed + "B/s" }
        if let disk = speedBytes {
            return ByteCountFormatter.string(fromByteCount: Int64(disk), countStyle: .file) + "/s disk"
        }
        return "—"
    }
}

enum TransferList {
    static func statusLabel(_ job: Transfer, moving: [UUID: String]) -> String {
        if let value = moving[job.id] { return value }
        return job.status == .stopped || job.status == .interrupted ? "Paused" : job.status.label
    }

    static func visible(_ jobs: [Transfer], live: [UUID: LiveTransfer], moving: [UUID: String],
                        query: String, filter: TransferFilter, sort: TransferSort, reversed: Bool) -> [Transfer] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let filtered = jobs.filter { job in
            let active = job.status.active || moving[job.id] != nil
            switch filter {
            case .all: break
            case .active: guard active else { return false }
            case .paused: guard !active && (job.status == .stopped || job.status == .interrupted) else { return false }
            case .finished: guard !active && job.status == .completed else { return false }
            case .failed: guard !active && job.status == .failed else { return false }
            }
            guard !needle.isEmpty else { return true }
            return [job.displayName, job.name, job.path, job.group, job.source, statusLabel(job, moving: moving)]
                .contains { $0.range(of: needle, options: [.caseInsensitive, .diacriticInsensitive]) != nil }
        }
        let measurements = Dictionary(uniqueKeysWithValues: filtered.map { job in
            (job.id, TransferMetrics(job: job, live: live[job.id]))
        })
        // Nil (unknown/not transferring) sorts last in both directions.
        func numeric(_ left: Double?, _ right: Double?) -> ComparisonResult {
            switch (left, right) {
            case (nil, nil): return .orderedSame
            case (nil, _): return .orderedDescending
            case (_, nil): return .orderedAscending
            case let (l?, r?):
                if l == r { return .orderedSame }
                return (reversed ? l < r : l > r) ? .orderedAscending : .orderedDescending
            }
        }

        return filtered.sorted { left, right in
            let comparison: ComparisonResult
            switch sort {
            case .name:
                let result = left.displayName.localizedStandardCompare(right.displayName)
                if reversed && result != .orderedSame {
                    comparison = result == .orderedAscending ? .orderedDescending : .orderedAscending
                } else { comparison = result }
            case .newest:
                if left.created == right.created { comparison = .orderedSame }
                else { comparison = (reversed ? left.created < right.created : left.created > right.created) ? .orderedAscending : .orderedDescending }
            case .progress:
                comparison = numeric(measurements[left.id]?.fraction, measurements[right.id]?.fraction)
            case .speed:
                comparison = numeric(measurements[left.id]?.speedBytes, measurements[right.id]?.speedBytes)
            }
            if comparison != .orderedSame { return comparison == .orderedAscending }
            // Stable, deterministic tie-breaks even when live values match.
            if left.created != right.created { return left.created > right.created }
            return left.id.uuidString < right.id.uuidString
        }
    }

    static func visible(_ store: TransferStore, settings: TransferListSettings) -> [Transfer] {
        visible(store.jobs, live: store.live, moving: store.moving, query: settings.query,
                filter: settings.filter, sort: settings.sort, reversed: settings.reversed)
    }
}
