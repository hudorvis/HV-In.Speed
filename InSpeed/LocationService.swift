import CoreLocation
import SwiftUI

// The manager is constructed on the main thread. Delegate callbacks, view actions
// and ledger transactions all execute on that same run loop.
final class LocationService: NSObject, ObservableObject, CLLocationManagerDelegate {
    private let manager = CLLocationManager()
    private let store = TripStore()
    @Published private(set) var ledger = Ledger()
    @Published var issue: String?
    @Published private(set) var speed: Double?
    @Published private(set) var altitude: Double?
    @Published private(set) var bearing: Double?
    @Published private(set) var quality = "Acquiring GPS"
    @Published private(set) var authorization = CLAuthorizationStatus.notDetermined
    @Published private(set) var paused = false
    @Published var activity: Activity {
        didSet {
            guard oldValue != activity else { return }
            defaults.set(activity.rawValue, forKey: "activity")
            invalidate()
            configure()
        }
    }
    @Published var units: Units { didSet { defaults.set(units.rawValue, forKey: "units") } }
    @Published var smoothing: Bool { didSet { defaults.set(smoothing, forKey: "smooth") } }
    @Published var autoPause: Bool {
        didSet {
            tick()
            defaults.set(autoPause, forKey: "pause")
            slowSince = nil
            paused = false
        }
    }
    @Published var heightUnit: String { didSet { defaults.set(heightUnit, forKey: "height") } }
    @Published var background: Bool { didSet { defaults.set(background, forKey: "background"); configure() } }
    private let defaults = UserDefaults.standard
    private var motion = MotionFilter<CLLocation>()
    private var previous: CLLocation?
    private var compass: CLHeading?
    private var acceptFrom = Date.distantPast
    private var lastTick = ContinuousClock.now
    private var lastSave = Date(), foreground = true, loaded = false
    private var newestFix = Date.distantPast
    private var startAfterPermission = false
    private var slowSince: Date?
    private var timer: Timer?
    var active: Trip? { ledger.active }
    var authorised: Bool { authorization == .authorizedAlways || authorization == .authorizedWhenInUse }
    override init() {
        let d = UserDefaults.standard
        activity = Activity(rawValue: d.string(forKey: "activity") ?? "") ?? .driving
        units = Units(rawValue: d.string(forKey: "units") ?? "") ?? .metric
        smoothing = d.object(forKey: "smooth") as? Bool ?? true
        autoPause = d.bool(forKey: "pause")
        background = d.object(forKey: "background") as? Bool ?? true
        heightUnit = d.string(forKey: "height") ?? "Automatic"
        super.init()
        do {
            ledger = try store.load()
            if let active { activity = active.activity }
            loaded = true
        } catch {
            issue = error.localizedDescription
        }
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyBest
        manager.pausesLocationUpdatesAutomatically = false
        authorization = manager.authorizationStatus
        configure()
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.tick() }
    }
    func request() { manager.requestWhenInUseAuthorization() }
    func orientation(_ orientation: CLDeviceOrientation) { manager.headingOrientation = orientation }
    func scene(active visible: Bool) {
        tick()
        if visible && !foreground && !(background && active != nil) {
            acceptFrom = Date()
        }
        foreground = visible
        configure()
        if !visible { checkpoint() }
    }
    func configure() {
        manager.activityType = activity == .driving ? .automotiveNavigation : (activity == .boating ? .otherNavigation : .fitness)
        manager.allowsBackgroundLocationUpdates = background && active != nil && authorised
        manager.showsBackgroundLocationIndicator = manager.allowsBackgroundLocationUpdates
        if authorised && (foreground || manager.allowsBackgroundLocationUpdates) {
            if previous == nil { quality = "Acquiring GPS" }
            manager.startUpdatingLocation()
            if foreground && CLLocationManager.headingAvailable() { manager.startUpdatingHeading() }
            else { manager.stopUpdatingHeading() }
        } else {
            manager.stopUpdatingLocation()
            manager.stopUpdatingHeading()
            compass = nil
            invalidate()
        }
    }
    func toggle() {
        guard loaded else { issue = "Trip storage is unavailable. Reopen In.Speed to retry."; return }
        if active != nil {
            tick()
            var next = ledger
            if let trip = next.active { next.trips.insert(trip, at: 0) }
            next.active = nil
            guard commit(next) else { return }
        } else {
            guard authorised else {
                if authorization == .notDetermined {
                    startAfterPermission = true
                    request()
                } else {
                    issue = "Enable location in iOS Settings to start a trip."
                }
                return
            }
            var next = ledger
            next.active = Trip(start: Date(), activity: activity)
            guard commit(next) else { return }
        }
        motion.resetTrip()
        lastTick = .now
        paused = false
        slowSince = nil
        configure()
    }
    func clear() { var next = ledger; next.trips.removeAll(); _ = commit(next) }
    private func commit(_ next: Ledger) -> Bool {
        guard loaded else { return false }
        do { try store.save(next); ledger = next; lastSave = Date(); return true }
        catch { issue = error.localizedDescription; return false }
    }
    private func checkpoint() { if active != nil { _ = commit(ledger) } }
    private func tick() {
        let now = Date()
        if now.timeIntervalSince(previous?.timestamp ?? .distantPast) > 10 && previous != nil { invalidate(); quality = "GPS unavailable" }
        if let heading = compass, now.timeIntervalSince(heading.timestamp) >= 15 {
            compass = nil
            updateBearing()
        }
        let instant = ContinuousClock.now
        if active != nil && !paused && (foreground || background) {
            let elapsed = lastTick.duration(to: instant).components
            ledger.active?.seconds += Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18
        }
        lastTick = instant
        if now.timeIntervalSince(lastSave) >= 10 { checkpoint() }
    }
    private func invalidate() {
        motion = MotionFilter()
        previous = nil
        speed = nil
        altitude = nil
        slowSince = nil
        updateBearing()
    }
    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let wasAuthorised = authorised
        authorization = manager.authorizationStatus
        if !authorised {
            quality = "Location access required"
        } else if !wasAuthorised {
            acceptFrom = Date()
        }
        configure()
        if startAfterPermission && authorization != .notDetermined {
            startAfterPermission = false
            if authorised && active == nil { toggle() }
        }
    }
    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        invalidate(); quality = "GPS unavailable"
    }
    func locationManager(_ manager: CLLocationManager, didUpdateHeading newHeading: CLHeading) {
        guard foreground, authorised else { return }
        compass = newHeading.headingAccuracy >= 0 && abs(newHeading.timestamp.timeIntervalSinceNow) < 15
            ? newHeading : nil
        updateBearing()
    }

    private func updateBearing() {
        if (speed ?? 0) >= 1.5, let course = previous?.course, (0..<360).contains(course) {
            bearing = course
        } else if let compass, abs(compass.timestamp.timeIntervalSinceNow) < 15 {
            bearing = headingDegrees(compass)
        } else {
            bearing = nil
        }
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard authorised && (foreground || (background && active != nil)) else { return }
        for fix in locations {
            guard (-10...1).contains(fix.timestamp.timeIntervalSinceNow),
                  fix.timestamp >= acceptFrom, fix.timestamp > newestFix else { continue }
            guard CLLocationCoordinate2DIsValid(fix.coordinate), (0...50).contains(fix.horizontalAccuracy) else {
                newestFix = fix.timestamp
                invalidate()
                quality = "Poor accuracy"
                continue
            }
            let recording = active.map { fix.timestamp >= $0.start } ?? false
            let sample = MotionFilter<CLLocation>.Sample(position: fix, time: fix.timestamp, accuracy: fix.horizontalAccuracy)
            guard let reading = motion.accept(sample, speed: fix.speed, speedAccuracy: fix.speedAccuracy,
                                              activity: activity, smoothing: smoothing, recording: recording,
                                              distance: { $0.distance(from: $1) }) else { continue }
            newestFix = fix.timestamp
            previous = fix
            quality = fix.horizontalAccuracy <= 15 ? "GPS accurate" : "GPS fair"
            speed = reading.displayed
            altitude = fix.altitude.isFinite && (0...30).contains(fix.verticalAccuracy) ? fix.altitude : nil
            updateBearing()
            guard recording, var trip = active else { continue }
            if let altitude { trip.include(altitude: altitude) }
            if let raw = reading.speed {
                if autoPause && raw < activity.stopSpeed {
                    let start = slowSince ?? fix.timestamp
                    slowSince = start
                    if !paused && fix.timestamp.timeIntervalSince(start) >= 4 {
                        ledger.active = trip
                        tick()
                        paused = true
                        continue
                    }
                } else {
                    slowSince = nil
                    if paused { lastTick = .now }
                    paused = false
                }
                if raw >= activity.stopSpeed {
                    trip.peak = max(trip.peak, raw)
                    trip.metres += reading.metres
                }
            }
            ledger.active = trip
        }
    }
    private func headingDegrees(_ heading: CLHeading) -> Double? {
        let value = heading.trueHeading >= 0 ? heading.trueHeading : heading.magneticHeading
        return (0..<360).contains(value) ? value : nil
    }
    func height(_ metres: Double?) -> String {
        guard let metres else { return "—" }
        let feet = heightUnit == "Feet" || (heightUnit == "Automatic" && units != .metric)
        return String(format: "%.0f %@", feet ? metres / 0.3048 : metres, feet ? "ft" : "m")
    }
}
