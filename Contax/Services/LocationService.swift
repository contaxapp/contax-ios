import CoreLocation
import Foundation

/// One-shot "where am I" used to remember where you met someone (when-in-use, optional).
@MainActor
final class LocationService: NSObject, CLLocationManagerDelegate {
    static let shared = LocationService()

    private let manager = CLLocationManager()
    private var continuation: CheckedContinuation<CLLocation?, Never>?

    override init() {
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyHundredMeters
    }

    var authorization: CLAuthorizationStatus { manager.authorizationStatus }

    func requestPermission() { manager.requestWhenInUseAuthorization() }

    /// Returns the current location and a short place name ("Blue Bottle, Hayes Valley").
    func currentPlace() async -> (CLLocation, String)? {
        guard Preferences.shared.recordMeetingLocation else { return nil }
        switch manager.authorizationStatus {
        case .notDetermined:
            manager.requestWhenInUseAuthorization()
            return nil
        case .authorizedWhenInUse, .authorizedAlways: break
        default: return nil
        }
        let location: CLLocation? = await withCheckedContinuation { cont in
            continuation?.resume(returning: nil)
            continuation = cont
            manager.requestLocation()
        }
        guard let location else { return nil }
        let pm = try? await CLGeocoder().reverseGeocodeLocation(location).first
        let name = [pm?.areasOfInterest?.first ?? pm?.name, pm?.subLocality ?? pm?.locality]
            .compactMap { $0 }.reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }
            .joined(separator: ", ")
        return (location, name)
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        let loc = locations.last
        Task { @MainActor in
            self.continuation?.resume(returning: loc)
            self.continuation = nil
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        Task { @MainActor in
            self.continuation?.resume(returning: nil)
            self.continuation = nil
        }
    }
}
