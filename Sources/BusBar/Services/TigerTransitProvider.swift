import CoreLocation
import Foundation

actor TigerTransitProvider {
    static let shared = TigerTransitProvider()
    static let feedID = "TigerTransit"
    static let stopPrefix = "tigertransit:"
    // IDs used by existing BusBar installations and documented in earlier versions.
    private static let legacyStopIDs = [
        "s-dr4vt3855t-friendcenter": stopPrefix + "f1b6d6c5-5b51-4bf3-a664-fcaccc7b40ca",
        "s-dr4vw0dtyh-forrestalsb": stopPrefix + "43015778-cbaf-4f30-81f8-abca4ffd69bb",
    ]

    private static let feedURL = URL(string: "https://princeton-mv.tripshot.com/v1/gtfs.zip")!
    private var cachedSchedule: (schedule: TigerTransitSchedule, fetchedAt: Date)?
    private var pendingDownload: Task<TigerTransitSchedule, Error>?
    private let refreshInterval: TimeInterval = 15 * 60

    static func stopID(for id: String) -> String? {
        id.hasPrefix(stopPrefix) ? id : legacyStopIDs[id]
    }

    static func covers(lat: Double, lon: Double) -> Bool {
        // Only request the campus feed for nearby searches in the Princeton area.
        (40.2...40.5).contains(lat) && (-74.85 ... -74.45).contains(lon)
    }

    func nearbyStops(lat: Double, lon: Double, radiusMeters: Int) async throws -> [Stop] {
        let here = CLLocation(latitude: lat, longitude: lon)
        return try await schedule().stops.filter {
            here.distance(from: CLLocation(latitude: $0.lat, longitude: $0.lon)) <= Double(radiusMeters)
        }
    }

    func stop(id: String) async throws -> Stop? {
        try await schedule().stops.first { $0.onestopID == id }
    }

    /// Recover an older saved stop by its name and location when Transitland no longer serves it.
    func matchingStop(for saved: ConfiguredStop) async throws -> Stop? {
        let name = normalized(saved.fullName)
        let location = CLLocation(latitude: saved.lat, longitude: saved.lon)
        let matches = try await schedule().stops.filter {
            normalized($0.name) == name &&
                location.distance(from: CLLocation(latitude: $0.lat, longitude: $0.lon)) <= 150
        }
        return matches.count == 1 ? matches.first : nil
    }

    func departures(id: String, withinSeconds: Int) async throws -> DepartureBoard {
        let schedule = try await schedule()
        guard schedule.stops.contains(where: { $0.onestopID == id }) else {
            throw TigerTransitError.stopUnavailable
        }
        return schedule.departures(at: id, now: Date(), withinSeconds: withinSeconds)
    }

    private func normalized(_ name: String) -> String {
        name.lowercased().components(separatedBy: CharacterSet.alphanumerics.inverted).joined()
    }

    private func schedule() async throws -> TigerTransitSchedule {
        if let cachedSchedule, Date().timeIntervalSince(cachedSchedule.fetchedAt) < refreshInterval {
            return cachedSchedule.schedule
        }
        if let pendingDownload { return try await pendingDownload.value }

        let download = Task { try await Self.downloadSchedule() }
        pendingDownload = download
        defer { pendingDownload = nil }
        let schedule = try await download.value
        cachedSchedule = (schedule, Date())
        return schedule
    }

    private static func downloadSchedule() async throws -> TigerTransitSchedule {
        var request = URLRequest(url: feedURL)
        request.timeoutInterval = 15
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw TigerTransitError.invalidSchedule }
        guard (200..<300).contains(http.statusCode) else {
            throw TigerTransitError.http(http.statusCode)
        }
        let archive = FileManager.default.temporaryDirectory
            .appendingPathComponent("BusBar-\(UUID().uuidString).zip")
        defer { try? FileManager.default.removeItem(at: archive) }
        try data.write(to: archive, options: .withoutOverwriting)
        return try TigerTransitSchedule { try read(file: $0, from: archive) }
    }

    private static func read(file: String, from archive: URL) throws -> String? {
        // Pipe each known table directly to the parser without extracting archive paths.
        let reader = Process()
        reader.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
        reader.arguments = ["-p", archive.path, file]
        let output = Pipe()
        reader.standardOutput = output
        reader.standardError = FileHandle.nullDevice
        try reader.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        reader.waitUntilExit()
        if reader.terminationStatus == 11 { return nil } // Table absent.
        guard reader.terminationStatus == 0, let contents = String(data: data, encoding: .utf8) else {
            throw TigerTransitError.invalidSchedule
        }
        return contents
    }
}

enum TigerTransitError: LocalizedError {
    case http(Int)
    case invalidSchedule
    case stopUnavailable

    var errorDescription: String? {
        switch self {
        case .http(let code): return "TigerTransit schedule request failed (HTTP \(code))."
        case .invalidSchedule: return "Couldn’t read the TigerTransit schedule."
        case .stopUnavailable: return "TigerTransit no longer lists this stop."
        }
    }
}
