import CoreLocation

/// The Core Location members the service uses, so that tests can play the
/// phone: permissions that change, fixes, and a relaunch.
protocol LocationProvider: AnyObject {
  var delegate: CLLocationManagerDelegate? { get set }
  var desiredAccuracy: CLLocationAccuracy { get set }
  var distanceFilter: CLLocationDistance { get set }
  var activityType: CLActivityType { get set }
  var pausesLocationUpdatesAutomatically: Bool { get set }
  var allowsBackgroundLocationUpdates: Bool { get set }
  var showsBackgroundLocationIndicator: Bool { get set }

  /// The phone's Location Services switch. Apple warns that reading it can
  /// block, so it is not read for every status.
  var servicesEnabled: Bool { get }
  var authorization: CLAuthorizationStatus { get }
  var isPrecise: Bool { get }

  func startUpdatingLocation()
  func stopUpdatingLocation()
  func startMonitoringSignificantLocationChanges()
  func stopMonitoringSignificantLocationChanges()
  func requestWhenInUseAuthorization()
  func requestAlwaysAuthorization()
}

extension CLLocationManager: LocationProvider {
  var servicesEnabled: Bool { Self.locationServicesEnabled() }

  var authorization: CLAuthorizationStatus {
    if #available(iOS 14.0, *) { return authorizationStatus }
    return Self.authorizationStatus()
  }

  var isPrecise: Bool {
    if #available(iOS 14.0, *) { return accuracyAuthorization == .fullAccuracy }
    return true
  }
}

/// Why a running route cannot record right now (`captureBlocker`). The route
/// goes on: it waits, and a new capture generation starts once access is back.
enum CaptureBlocker {
  static let locationServicesDisabled = "location_services_disabled"
  static let foregroundLocationRequired = "foreground_location_required"
  static let preciseLocationRequired = "precise_location_required"

  /// Nil while the route can record. "While Using" is enough for a route that
  /// already runs: Apple lets it go on in the background.
  static func current(_ provider: LocationProvider) -> String? {
    guard provider.servicesEnabled else { return locationServicesDisabled }
    switch provider.authorization {
    case .authorizedAlways, .authorizedWhenInUse:
      return provider.isPrecise ? nil : preciseLocationRequired
    default:
      return foregroundLocationRequired
    }
  }
}
