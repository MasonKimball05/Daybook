#if os(macOS)
import CoreLocation
import DaybookCore
import Foundation

/// Where the Mac is, roughly (to about a kilometer), for today's sunrise and
/// sunset in the daily summary. Looked up by the open app, which can ask for
/// permission, and saved, so the unattended morning export can use it. The
/// summary files get the times and the town's name, never the coordinates.
@MainActor
final class SunLocation: NSObject, CLLocationManagerDelegate {
    static let shared = SunLocation()
    private let manager = CLLocationManager()
    /// Called with each new fix, to rewrite the summary.
    private var found: () -> Void = {}

    /// The saved place, if it's ever been found.
    nonisolated static var saved: (latitude: Double, longitude: Double)? {
        let defaults = UserDefaults.standard
        guard defaults.object(forKey: "sunLatitude") != nil else { return nil }
        return (defaults.double(forKey: "sunLatitude"), defaults.double(forKey: "sunLongitude"))
    }

    /// Today's sunrise and sunset where the Mac last was, and the town's name.
    nonisolated static func today(now: Date = .now) -> Sun.Times? {
        guard var times = saved.flatMap({ Sun.times(on: now, latitude: $0.latitude, longitude: $0.longitude) }) else { return nil }
        times.place = UserDefaults.standard.string(forKey: "sunPlace")
        return times
    }

    /// Asks for permission the first time, then for one fix.
    func update(then found: @escaping () -> Void) {
        self.found = found
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyKilometer
        switch manager.authorizationStatus {
        case .notDetermined: manager.requestWhenInUseAuthorization()
        case .authorized, .authorizedAlways: manager.requestLocation()
        default: break
        }
    }

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let status = manager.authorizationStatus
        if status == .authorized || status == .authorizedAlways { manager.requestLocation() }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let place = locations.last?.coordinate else { return }
        // Two decimal places is about a kilometer: plenty for the sun, and no closer than that.
        UserDefaults.standard.set((place.latitude * 100).rounded() / 100, forKey: "sunLatitude")
        UserDefaults.standard.set((place.longitude * 100).rounded() / 100, forKey: "sunLongitude")
        Task { @MainActor in
            await self.name(CLLocation(latitude: place.latitude, longitude: place.longitude))
            self.found()
        }
    }

    /// The town's name, so the summary says where the times are for (they're
    /// wrong once you've traveled and the Mac hasn't caught up). Apple's lookup
    /// needs the network; without it the last name stays.
    private func name(_ location: CLLocation) async {
        guard let mark = try? await CLGeocoder().reverseGeocodeLocation(location).first else { return }
        let town = mark.locality ?? mark.subAdministrativeArea ?? mark.name
        // "Birmingham, AL" at home; "Lisbon, Portugal" abroad.
        let area = mark.isoCountryCode == Locale.current.region?.identifier ? mark.administrativeArea : mark.country
        let name = [town, area].compactMap { $0 }.joined(separator: ", ")
        if !name.isEmpty { UserDefaults.standard.set(name, forKey: "sunPlace") }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {}
}
#endif
