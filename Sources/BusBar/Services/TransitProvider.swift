import Foundation

/// The stop discovery and departure data used by the app.
protocol TransitProvider {
    /// Stops within `radiusMeters` of a coordinate, nearest first-ish (provider order).
    func nearbyStops(lat: Double, lon: Double, radiusMeters: Int) async throws -> [Stop]

    /// A single stop looked up by its BusBar or Transitland ID.
    func stop(onestopID: String) async throws -> Stop?

    func departures(for stop: ConfiguredStop, withinSeconds: Int) async throws -> DepartureBoard
}

struct DepartureBoard {
    let arrivals: [Arrival]
    let routes: Set<String>

    init(arrivals: [Arrival], routes: Set<String> = []) {
        self.arrivals = arrivals
        self.routes = routes.union(arrivals.map(\.routeShortName))
    }
}

enum TransitProviderError: LocalizedError {
    case missingAPIKey
    case http(Int)
    case badResponse

    var errorDescription: String? {
        switch self {
        case .missingAPIKey: return "No Transitland API key set. Add one in Settings."
        case .http(let code): return "Transitland request failed (HTTP \(code))."
        case .badResponse: return "Unexpected response from Transitland."
        }
    }
}
