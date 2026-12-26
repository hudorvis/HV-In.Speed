import Foundation

enum Activity: String, Codable, CaseIterable {
    case driving = "Driving", cycling = "Cycling", boating = "Boating", walking = "Walking"
    var scaleKMH: Double {
        switch self { case .driving: return 160; case .cycling: return 60; case .boating: return 80; case .walking: return 10 }
    }
    var speedLimit: Double {
        switch self {
        case .walking: return 12
        case .cycling: return 45
        case .boating, .driving: return 130
        }
    }
    var stopSpeed: Double { self == .walking ? 0.28 : (self == .driving ? 0.9 : 0.5) }
}
enum Units: String, CaseIterable, Codable {
    case metric = "Metric", imperial = "Imperial", nautical = "Nautical"
    var divisor: Double { self == .metric ? 1000 : (self == .imperial ? 1609.344 : 1852) }
    var distanceUnit: String { self == .metric ? "km" : (self == .imperial ? "mi" : "nm") }
    var speedUnit: String { self == .nautical ? "kn" : (self == .metric ? "km/h" : "mph") }
    func speed(_ value: Double) -> Double { value * 3600 / divisor }
}
struct Trip: Codable, Identifiable {
    var id = UUID()
    var start: Date
    var activity: Activity
    var metres = 0.0, seconds = 0.0, peak = 0.0
    var low: Double?, high: Double?
    var average: Double { seconds > 0 ? metres / seconds : 0 }
    mutating func include(altitude: Double) {
        low = min(low ?? altitude, altitude)
        high = max(high ?? altitude, altitude)
    }
}
func clock(_ interval: Double) -> String {
    let s = Int(max(0, interval))
    return String(format: "%02d:%02d:%02d", s / 3600, s / 60 % 60, s % 60)
}

// Driver-reported Doppler speed and a position interval are independent signals.
// Reject a solitary speed jump when the displacement cannot support it.
enum SpeedFilter {
    static func plausible(_ speed: Double, previous: Double?, seconds: Double,
                          distance: Double, uncertainty: Double, activity: Activity) -> Bool {
        guard speed.isFinite, speed >= 0 else { return false }
        guard speed <= activity.speedLimit else { return false }
        guard let previous, seconds > 0, seconds <= 10 else { return true }
        let acceleration = activity == .walking ? 3.0 : (activity == .cycling ? 5.0 : 12.0)
        return speed <= previous + acceleration * seconds ||
            speed * seconds <= distance + max(3, uncertainty)
    }
}

// Keep positions in memory only. A short window lets sub-threshold steps
// accumulate when Core Location cannot provide a valid speed.
struct MotionFilter<Position> {
    struct Sample {
        let position: Position
        let time: Date
        let accuracy: Double
    }

    struct Reading {
        let speed: Double?
        let displayed: Double?
        let metres: Double
    }

    private var recent: [Sample] = []
    private var anchor: Sample?
    private var previousSpeed: Double?
    private var displayed: Double?

    mutating func resetTrip() {
        anchor = nil
    }

    mutating func accept(_ sample: Sample, speed: Double, speedAccuracy: Double,
                         activity: Activity, smoothing: Bool, recording: Bool,
                         distance: (Position, Position) -> Double) -> Reading? {
        let previous = recent.last
        let dt = previous.map { sample.time.timeIntervalSince($0.time) } ?? 0
        guard previous == nil || dt > 0 else { return nil }
        if dt > 10 { self = MotionFilter() }
        let delta = recent.last.map { distance(sample.position, $0.position) } ?? 0
        let uncertainty = sample.accuracy + (recent.last?.accuracy ?? 0)
        guard delta.isFinite, delta <= activity.speedLimit * dt + uncertainty else { return nil }

        let hasSpeed = speed >= 0 && (0...5).contains(speedAccuracy)
        let raw: Double?
        if hasSpeed {
            // Reject implausible position jumps even below the activity cap.
            let fastest = max(speed, previousSpeed ?? speed)
            guard delta <= fastest * dt + max(5, uncertainty) + 3 * dt * dt else { return nil }
            raw = speed
        } else if let first = recent.first {
            if let previousSpeed, delta > previousSpeed * dt + 6 * dt * dt + max(5, uncertainty) {
                return nil
            }
            let elapsed = sample.time.timeIntervalSince(first.time)
            let movement = distance(sample.position, first.position)
            let noise = max(3, max(first.accuracy, sample.accuracy) * 0.7)
            raw = movement >= noise ? movement / elapsed : 0
        } else {
            raw = nil
        }
        if let raw, !SpeedFilter.plausible(raw, previous: previousSpeed, seconds: dt,
                                          distance: delta, uncertainty: sample.accuracy,
                                          activity: activity) { return nil }

        recent.removeAll { sample.time.timeIntervalSince($0.time) >= 6 }
        recent.append(sample)
        previousSpeed = raw
        let moving = (raw ?? 0) >= activity.stopSpeed
        let alpha = smoothing ? 1 - exp(-max(0.5, dt) / 1.2) : 1
        if let raw, moving {
            displayed = displayed.map { $0 + alpha * (raw - $0) } ?? raw
        } else {
            displayed = raw.map { _ in 0 }
        }

        var metres = 0.0
        if !recording {
            anchor = nil
        } else if let origin = anchor, moving {
            let travelled = distance(sample.position, origin.position)
            if travelled >= max(2, min(12, sample.accuracy * 0.65)) {
                metres = travelled
                anchor = sample
            }
        } else if anchor == nil || hasSpeed {
            anchor = sample
        } else {
            // Keep the fallback anchor within the same window as the speed estimate.
            if let first = recent.first, let origin = anchor, origin.time < first.time {
                anchor = first
            }
        }
        return Reading(speed: raw, displayed: displayed, metres: metres)
    }
}

enum AdaptiveLayout {
    /// The approved left-menu/right-clock split is retained on iPhone
    /// landscape and on sufficiently wide iPad windows. Narrow resizable iPad
    /// windows automatically fall back to the existing stacked arrangement.
    static func useSplitLayout(for size: CGSize) -> Bool {
        size.width > size.height &&
        size.width >= 500 &&
        size.height >= 300
    }

    /// Expanded metrics are based on the current app window, not the device
    /// model. An iPad in a narrow window therefore behaves like a compact app,
    /// while a full-size iPad gets appropriately larger instruments.
    static func isExpandedCanvas(_ size: CGSize) -> Bool {
        min(size.width, size.height) >= 600
    }

    static func sidebarWidth(for size: CGSize) -> CGFloat {
        guard useSplitLayout(for: size) else { return 0 }

        if size.width >= 1_000 && size.height >= 650 {
            return min(
                max(size.width * 0.28, 330),
                420
            )
        }

        return min(
            max(size.width * 0.30, 250),
            292
        )
    }
}


func headingLabel(_ angle: Double?) -> String {
    guard let angle, angle.isFinite, (0...360).contains(angle) else { return "—" }
    let degrees = Int(angle.rounded()) % 360
    let directions = ["N", "NE", "E", "SE", "S", "SW", "W", "NW"]
    return String(format: "%03d° %@", degrees, directions[Int((angle / 45).rounded()) % 8])
}
