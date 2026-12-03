import CoreLocation
import Foundation

struct BusBarTransitProvider: TransitProvider {
    private static let oldTigerTransitFeed = "f-princeton~tigertransit"
    private let tigerTransit = TigerTransitProvider.shared
    private let transitland: TransitlandProvider?

    init(apiKey: String) {
        transitland = apiKey.isEmpty ? nil : TransitlandProvider(apiKey: apiKey)
    }

    func nearbyStops(lat: Double, lon: Double, radiusMeters: Int) async throws -> [Stop] {
        guard TigerTransitProvider.covers(lat: lat, lon: lon) else {
            guard let transitland else { throw TransitProviderError.missingAPIKey }
            return try await transitland.nearbyStops(lat: lat, lon: lon, radiusMeters: radiusMeters)
        }

        async let local = tigerTransit.nearbyStops(lat: lat, lon: lon, radiusMeters: radiusMeters)
        async let regional = transitland?.nearbyStops(lat: lat, lon: lon, radiusMeters: radiusMeters)
        var stops: [Stop] = []
        var error: Error?
        do { stops += try await local } catch let failure { error = failure }
        do { stops += try await regional ?? [] } catch let failure { error = error ?? failure }
        if stops.isEmpty, let error { throw error }

        let here = CLLocation(latitude: lat, longitude: lon)
        return stops.map { stop in
            (stop, here.distance(from: CLLocation(latitude: stop.lat, longitude: stop.lon)))
        }.sorted { $0.1 < $1.1 }.map { $0.0 }
    }

    func stop(onestopID: String) async throws -> Stop? {
        if let id = TigerTransitProvider.stopID(for: onestopID) {
            return try await tigerTransit.stop(id: id)
        }
        guard let transitland else { throw TransitProviderError.missingAPIKey }
        return try await transitland.stop(onestopID: onestopID)
    }

    func departures(for stop: ConfiguredStop, withinSeconds: Int) async throws -> DepartureBoard {
        if let id = TigerTransitProvider.stopID(for: stop.onestopID) {
            return try await tigerTransit.departures(id: id, withinSeconds: withinSeconds)
        }

        let regional = try await transitland?.departures(
            stopOnestopID: stop.onestopID, withinSeconds: withinSeconds)
        let regionalArrivals = regional?.arrivals ?? []
        if TigerTransitProvider.covers(lat: stop.lat, lon: stop.lon),
           regional == nil || regional?.feedIDs.contains(Self.oldTigerTransitFeed) == true {
            do {
                if let campusStop = try await tigerTransit.matchingStop(for: stop) {
                    let campus = try await tigerTransit.departures(
                        id: campusStop.onestopID, withinSeconds: withinSeconds)
                    let arrivals = (campus.arrivals + regionalArrivals).sorted { $0.effective < $1.effective }
                    return DepartureBoard(arrivals: arrivals, routes: campus.routes)
                }
            } catch {
                if regionalArrivals.isEmpty { throw error }
            }
        }

        guard transitland != nil else { throw TransitProviderError.missingAPIKey }
        return DepartureBoard(arrivals: regionalArrivals)
    }
}
