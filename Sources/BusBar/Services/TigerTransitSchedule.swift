import Foundation

/// The boarding times and service calendars published by TigerTransit's TripShot feed.
struct TigerTransitSchedule {
    let stops: [Stop]
    private let calendar: Calendar
    private let services: [String: Service]
    private let exceptions: [Int: [String: Bool]]
    private let departuresByStop: [String: [Departure]]

    private struct Service {
        let startDate: Int
        let endDate: Int
        let weekdays: Set<Int>
    }

    private struct Departure {
        let tripID: String
        let sequence: String
        let serviceID: String
        let seconds: Int
        let route: String
        let headsign: String
    }

    init(read: (String) throws -> String?) throws {
        func table(_ file: String) throws -> [[String: String]] {
            try read(file).map(Self.csvRows) ?? []
        }

        let agency = try table("agency.txt")
        guard let zone = agency.first?["agency_timezone"], let timeZone = TimeZone(identifier: zone) else {
            throw TigerTransitError.invalidSchedule
        }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        self.calendar = calendar

        stops = try table("stops.txt").compactMap { row in
            guard let id = row.nonEmpty("stop_id"), let name = row.nonEmpty("stop_name"),
                  let lat = Double(row["stop_lat"] ?? ""), let lon = Double(row["stop_lon"] ?? ""),
                  (-90...90).contains(lat), (-180...180).contains(lon),
                  (row.nonEmpty("location_type") ?? "0") == "0" else { return nil }
            return Stop(onestopID: TigerTransitProvider.stopPrefix + id, name: name,
                        lat: lat, lon: lon, feedOnestopID: TigerTransitProvider.feedID)
        }

        var routes: [String: (label: String, name: String)] = [:]
        for row in try table("routes.txt") {
            if let id = row.nonEmpty("route_id"),
               let label = row.nonEmpty("route_short_name") ?? row.nonEmpty("route_long_name") {
                routes[id] = (label, row["route_long_name"] ?? "")
            }
        }
        var trips: [String: (service: String, route: String, headsign: String)] = [:]
        for row in try table("trips.txt") {
            if let id = row.nonEmpty("trip_id"), let service = row.nonEmpty("service_id"),
               let route = routes[row["route_id"] ?? ""] {
                trips[id] = (service, route.label, row.nonEmpty("trip_headsign") ?? route.name)
            }
        }

        let weekdays = ["sunday", "monday", "tuesday", "wednesday", "thursday", "friday", "saturday"]
        var services: [String: Service] = [:]
        for row in try table("calendar.txt") {
            guard let id = row.nonEmpty("service_id"), let start = Int(row["start_date"] ?? ""),
                  let end = Int(row["end_date"] ?? "") else { continue }
            let operatingDays = weekdays.indices.filter { row[weekdays[$0]] == "1" }.map { $0 + 1 }
            services[id] = Service(startDate: start, endDate: end, weekdays: Set(operatingDays))
        }
        self.services = services

        var exceptions: [Int: [String: Bool]] = [:]
        for row in try table("calendar_dates.txt") {
            guard let id = row.nonEmpty("service_id"), let date = Int(row["date"] ?? ""),
                  let kind = row["exception_type"], kind == "1" || kind == "2" else { continue }
            exceptions[date, default: [:]][id] = kind == "1"
        }
        self.exceptions = exceptions

        let stopIDs = Set(stops.map(\.onestopID))
        var departures: [String: [Departure]] = [:]
        for row in try table("stop_times.txt") where row["pickup_type"] != "1" {
            guard let id = row.nonEmpty("stop_id"), let tripID = row.nonEmpty("trip_id"),
                  let trip = trips[tripID], let sequence = row.nonEmpty("stop_sequence"),
                  let time = row.nonEmpty("departure_time") ?? row.nonEmpty("arrival_time"),
                  let seconds = Self.secondsSinceServiceStart(time) else { continue }
            let stopID = TigerTransitProvider.stopPrefix + id
            guard stopIDs.contains(stopID) else { continue }
            departures[stopID, default: []].append(Departure(
                tripID: tripID, sequence: sequence, serviceID: trip.service, seconds: seconds,
                route: trip.route, headsign: row.nonEmpty("stop_headsign") ?? trip.headsign))
        }
        guard !departures.isEmpty, !services.isEmpty || !exceptions.isEmpty else {
            throw TigerTransitError.invalidSchedule
        }
        departuresByStop = departures
    }

    func departures(at id: String, now: Date, withinSeconds: Int) -> DepartureBoard {
        let departures = departuresByStop[id] ?? []
        let cutoff = now.addingTimeInterval(-30)
        let end = now.addingTimeInterval(TimeInterval(withinSeconds))
        // The prior service day can contain departures after midnight.
        let lookback = (departures.map(\.seconds).max() ?? 0) / 86_400 + 1
        let firstDay = calendar.date(byAdding: .day, value: -lookback,
                                     to: calendar.startOfDay(for: cutoff))!
        // On a spring DST transition, the next day's service time can start before midnight.
        let lastDay = calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: end))!
        var day = firstDay
        var arrivals: [Arrival] = []

        while day <= lastDay {
            let parts = calendar.dateComponents([.year, .month, .day, .weekday], from: day)
            let date = parts.year! * 10_000 + parts.month! * 100 + parts.day!
            let weekday = parts.weekday!
            // GTFS times start at local noon minus 12 hours, including on DST transitions.
            let start = calendar.date(bySettingHour: 12, minute: 0, second: 0, of: day)!
                .addingTimeInterval(-43_200)
            for departure in departures {
                let scheduled = start.addingTimeInterval(TimeInterval(departure.seconds))
                guard scheduled >= cutoff, scheduled <= end,
                      runs(departure.serviceID, on: date, weekday: weekday) else { continue }
                arrivals.append(Arrival(id: "\(departure.tripID)-\(date)-\(departure.sequence)",
                                        routeShortName: departure.route, headsign: departure.headsign,
                                        scheduled: scheduled, estimated: nil))
            }
            day = calendar.date(byAdding: .day, value: 1, to: day)!
        }
        return DepartureBoard(arrivals: arrivals.sorted { $0.scheduled < $1.scheduled },
                              routes: Set(departures.map(\.route)))
    }

    private func runs(_ serviceID: String, on date: Int, weekday: Int) -> Bool {
        if let exception = exceptions[date]?[serviceID] { return exception }
        guard let service = services[serviceID] else { return false }
        return service.startDate <= date && date <= service.endDate && service.weekdays.contains(weekday)
    }

    private static func secondsSinceServiceStart(_ value: String) -> Int? {
        let parts = value.split(separator: ":", omittingEmptySubsequences: false).compactMap { Int($0) }
        guard parts.count == 3, (0...99).contains(parts[0]),
              (0..<60).contains(parts[1]), (0..<60).contains(parts[2]) else { return nil }
        return parts[0] * 3600 + parts[1] * 60 + parts[2]
    }

    /// GTFS tables use CSV quoting, including doubled quotes and line breaks in quoted fields.
    private static func csvRows(_ text: String) -> [[String: String]] {
        var rows: [[String]] = []
        var row: [String] = []
        var field = ""
        var quoted = false
        var characters = text.makeIterator()
        var next = characters.next()
        while let character = next {
            next = characters.next()
            switch character {
            case "\"" where quoted && next == "\"":
                field.append("\"")
                next = characters.next()
            case "\"":
                quoted.toggle()
            case "," where !quoted:
                row.append(field)
                field = ""
            case "\n" where !quoted, "\r\n" where !quoted, "\r" where !quoted:
                row.append(field)
                rows.append(row)
                row = []
                field = ""
            default:
                field.append(character)
            }
        }
        if !row.isEmpty || !field.isEmpty {
            row.append(field)
            rows.append(row)
        }
        guard var headers = rows.first else { return [] }
        if headers[0].hasPrefix("\u{FEFF}") { headers[0].removeFirst() }
        return rows.dropFirst().filter { $0.count == headers.count }.map { values in
            Dictionary(zip(headers, values), uniquingKeysWith: { first, _ in first })
        }
    }
}

private extension Dictionary where Key == String, Value == String {
    func nonEmpty(_ key: String) -> String? {
        guard let value = self[key], !value.isEmpty else { return nil }
        return value
    }
}
