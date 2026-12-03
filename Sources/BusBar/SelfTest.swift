import Foundation

/// Headless end-to-end check of the data pipeline (provider + Arrival parsing), run with
/// `BusBar --selftest`. Prints computed arrivals for a couple of known Princeton stops so the
/// whole path can be verified without the menu bar UI. Uses the dev `.env` key for NJ Transit.
enum SelfTest {
    static func run() {
        let sema = DispatchSemaphore(value: 0)
        Task {
            guard await perform() else { exit(1) }
            sema.signal()
        }
        sema.wait()
        exit(0)
    }

    private static func perform() async -> Bool {
        do {
            guard try checksTigerTransitCalendar() else {
                print("[selftest] TigerTransit calendar check failed.")
                return false
            }
            print("[selftest] TigerTransit calendar and overnight trips passed.")
        } catch {
            print("[selftest] TigerTransit calendar check failed: \(error)")
            return false
        }
        let key = Env.transitlandAPIKey ?? ""
        let provider = BusBarTransitProvider(apiKey: key)
        var success = true

        var stops = [
            ConfiguredStop(onestopID: "s-dr4vt3855t-friendcenter", displayName: "Friend Center",
                           fullName: "Friend Center", lat: 40.35058, lon: -74.65195),
        ]
        if !key.isEmpty {
            stops.append(ConfiguredStop(
                onestopID: "s-dr4vt1wx0h-rt~27nassaustatcharltonst", displayName: "Nassau & Charlton",
                fullName: "RT-27 (NASSAU ST) AT CHARLTON ST", lat: 40.3512, lon: -74.6542))
        }
        for stop in stops {
            print("\n== \(stop.displayName) ==")
            do {
                let board = try await provider.departures(for: stop, withinSeconds: 3 * 3600)
                print("  Routes: \(board.routes.sorted().joined(separator: ", "))")
                if board.arrivals.isEmpty { print("  (no upcoming departures)") }
                for a in board.arrivals.prefix(6) {
                    let badge = a.isRealtime ? "live " : "sched"
                    print(String(format: "  %-5@ %3dm  %@  %@",
                                 a.routeShortName as NSString,
                                 a.minutesUntil(),
                                 badge,
                                 a.headsign))
                }
            } catch {
                print("  ERROR: \(error)")
                success = false
            }
        }

        print("\n== nearby search (campus center, 500m) ==")
        do {
            let nearby = try await provider.nearbyStops(lat: 40.3467, lon: -74.6551, radiusMeters: 500)
            print("  \(nearby.count) stops")
            for s in nearby.prefix(6) {
                print("  \(s.onestopID)  —  \(s.name)  [\(s.feedOnestopID ?? "?")]")
            }
        } catch {
            print("  ERROR: \(error)")
            success = false
        }
        return success
    }

    private static func checksTigerTransitCalendar() throws -> Bool {
        let tables = [
            "agency.txt": "agency_timezone\nAmerica/New_York\n",
            "stops.txt": "stop_id,stop_name,stop_lat,stop_lon\r\ncenter,Friend Center,40.35,-74.65\r\n",
            "routes.txt": "route_id,route_short_name\nlate,6A\nregular,2\nextra,3",
            "trips.txt": """
                trip_id,route_id,service_id
                overnight,late,weekday
                cancelled,regular,weekday
                added,extra,special
                """,
            "stop_times.txt": #"""
                trip_id,stop_id,stop_sequence,departure_time,pickup_type,stop_headsign
                overnight,center,1,24:10:00,0,"Campus, via ""EQuad"""
                cancelled,center,1,00:20:00,0,
                added,center,1,00:15:00,0,
                added,center,2,00:25:00,1,
                """#,
            "calendar.txt": "service_id,start_date,end_date,monday,tuesday\nweekday,20261201,20261231,1,1",
            "calendar_dates.txt": "service_id,date,exception_type\nweekday,20261208,2\nspecial,20261208,1",
        ]
        let schedule = try TigerTransitSchedule { tables[$0] }
        guard let stop = schedule.stops.first,
              let now = ISO8601DateFormatter().date(from: "2026-12-08T05:05:00Z") else { return false }
        let board = schedule.departures(at: stop.onestopID, now: now, withinSeconds: 3600)
        return board.routes == ["2", "3", "6A"]
            && board.arrivals.map(\.routeShortName) == ["6A", "3"]
            && board.arrivals.map { $0.minutesUntil(from: now) } == [5, 10]
            && board.arrivals.first?.headsign == "Campus, via \"EQuad\""
            && board.arrivals.allSatisfy { !$0.isRealtime }
    }
}
