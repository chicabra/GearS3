import CoreLocation

/// The town the iPhone was in when Gear Bridge was last opened, so "what's the weather tomorrow" needs no place name.
/// Only the town's name is kept, on the iPhone, and it is sent to the assistant with each question.
final class Place: NSObject, CLLocationManagerDelegate {
    static let shared = Place()
    static var name: String { UserDefaults.standard.string(forKey: "place") ?? "" }
    private let manager = CLLocationManager()

    func refresh() {
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyKilometer
        switch manager.authorizationStatus {
        case .notDetermined: manager.requestWhenInUseAuthorization()
        case .authorizedWhenInUse, .authorizedAlways: manager.requestLocation()
        default: UserDefaults.standard.removeObject(forKey: "place")
        }
    }
    func locationManagerDidChangeAuthorization(_ m: CLLocationManager) {
        if m.authorizationStatus == .authorizedWhenInUse || m.authorizationStatus == .authorizedAlways { m.requestLocation() }
    }
    func locationManager(_ m: CLLocationManager, didUpdateLocations list: [CLLocation]) {
        guard let here = list.last else { return }
        CLGeocoder().reverseGeocodeLocation(here) { marks, _ in
            guard let mark = marks?.first else { return }
            let name = [mark.locality, mark.administrativeArea, mark.country].compactMap { $0 }.joined(separator: ", ")
            if !name.isEmpty { UserDefaults.standard.set(name, forKey: "place") }
        }
    }
    func locationManager(_ m: CLLocationManager, didFailWithError error: Error) {}
}
