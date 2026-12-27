import CoreLocation
import Foundation

enum IOSTerminationRecoveryMode: String {
  case interrupted
  case significantChange
}

struct TrackingConfiguration {
  let movingIntervalMs: Double
  let movingDistanceFilterMeters: Double
  let stationaryIntervalMs: Double
  let stationaryDistanceFilterMeters: Double
  let stationaryTimeoutMs: Double
  let stationaryProbeDisplacementMeters: Double
  let maximumAcceptedAccuracyMeters: Double
  /// Course change at which the moving profile records a fix between its
  /// regular ones; 0 is off. A configuration without the key predates turn
  /// capture and keeps sampling without it.
  let turnCaptureDegrees: Double
  /// The host's preset. Medium asks Core Location for `high`, so it differs
  /// from the desired accuracy; nil for a configuration persisted before the
  /// key was kept.
  let accuracyPreset: String?
  let movingDesiredAccuracy: CLLocationAccuracy
  let stationaryDesiredAccuracy: CLLocationAccuracy
  let activityType: CLActivityType
  let allowBackgroundLocationUpdates: Bool
  let requireAlwaysAuthorization: Bool
  let showBackgroundLocationIndicator: Bool
  let stationaryConfidenceThreshold: Int
  let movingConfidenceThreshold: Int
  let movingConfirmationCount: Int
  let captureIntent: String
  let activityFreshnessThresholdMs: Double
  let staleActivityFallback: String
  let motionFusionMode: String
  let unknownMotionFallback: String
  let motionEvidenceFreshnessMs: Double
  let sensorProbeDurationMs: Double
  let sensorProbeCooldownMs: Double
  let sensorProbeMaximumDurationPerHourMs: Double
  let terminationRecoveryMode: IOSTerminationRecoveryMode
  /// Motion state machine version. A configuration without the key predates
  /// motion policy 2 and keeps the legacy state machine, so a route that was
  /// recording across an upgrade resumes with the policy it started with.
  let motionPolicyVersion: Int
  /// Fix sampling version. A configuration without the key predates sampling
  /// policy 2 and keeps sampling as it did, so a route that was recording
  /// across an upgrade resumes with the sampling it started with.
  let samplingPolicyVersion: Int

  static let legacyMotionPolicyVersion = 1
  static let currentMotionPolicyVersion = 2
  static let legacySamplingPolicyVersion = 1
  static let currentSamplingPolicyVersion = 3

  /// Whether motion policy 2 decides the moving/stationary profile.
  var usesStationaryPolicyV2: Bool {
    motionPolicyVersion >= 2 && captureIntent == "adaptive"
  }

  /// Whether the moving profile samples an unfiltered stream and records one
  /// fix per interval or a turn (sampling policy 2). Only the high-accuracy
  /// presets with an interval above a second do; the stationary profile and
  /// the Medium and Low presets keep their distance filter.
  var samplesUnfilteredMovingStream: Bool {
    samplingPolicyVersion >= 2 && usesHighAccuracyPreset
      && movingDesiredAccuracy <= kCLLocationAccuracyBest
      && movingIntervalMs > 1_000
  }

  /// Whether sampling policy 3 applies: policy 2 with stops that need less
  /// energy (``StopSamplingPolicy``).
  var usesSamplingPolicyV3: Bool {
    samplingPolicyVersion >= StopSamplingPolicy.samplingPolicyVersion && usesHighAccuracyPreset
  }

  private var usesHighAccuracyPreset: Bool {
    accuracyPreset.map { $0 == "high" || $0 == "precised" } ?? true
  }

  /// What a long stop asks for: Wi-Fi and cells often suffice for it.
  static let lowPowerStopAccuracy = kCLLocationAccuracyNearestTenMeters

  static let defaults = TrackingConfiguration(dictionary: [:])

  init(dictionary: [String: Any]) {
    movingIntervalMs = Self.number(
      dictionary["movingIntervalMs"],
      defaultValue: 5_000,
      minimum: 1_000
    )
    movingDistanceFilterMeters = Self.number(
      dictionary["movingDistanceFilterMeters"],
      defaultValue: 5,
      minimum: 0
    )
    stationaryIntervalMs = Self.number(
      dictionary["stationaryIntervalMs"],
      defaultValue: 20_000,
      minimum: 5_000
    )
    stationaryDistanceFilterMeters = Self.number(
      dictionary["stationaryDistanceFilterMeters"],
      defaultValue: 20,
      minimum: 0
    )
    stationaryTimeoutMs = Self.number(
      dictionary["stationaryTimeoutMs"] ?? dictionary["stationaryConfirmationMs"],
      defaultValue: 90_000,
      minimum: 0
    )
    stationaryProbeDisplacementMeters = Self.number(
      dictionary["stationaryProbeDisplacementMeters"],
      defaultValue: 30,
      minimum: 0
    )
    maximumAcceptedAccuracyMeters = Self.number(
      dictionary["maximumAcceptedAccuracyMeters"],
      defaultValue: 20,
      minimum: 1
    )
    turnCaptureDegrees = min(
      Self.number(dictionary["turnCaptureDegrees"], defaultValue: 0, minimum: 0),
      180
    )
    accuracyPreset = (dictionary["accuracy"] as? String)?.lowercased()
    samplingPolicyVersion = Self.samplingPolicy(dictionary["samplingPolicyVersion"])
    let resolvedMovingDesiredAccuracy = Self.accuracy(
      dictionary["desiredAccuracy"],
      defaultValue: kCLLocationAccuracyBestForNavigation
    )
    let resolvedStationaryDesiredAccuracy = Self.accuracy(
      dictionary["stationaryDesiredAccuracy"],
      // A missing stationary override must not ask Core Location for fixes
      // looser than the active moving/acceptance profile. The interval and
      // distance filter still provide the stationary battery savings.
      defaultValue: resolvedMovingDesiredAccuracy
    )
    // Apple means "best for navigation" for phones on a charger. From sampling
    // policy 3 on only Precised asks for it.
    let forNavigation = samplingPolicyVersion < 3 || accuracyPreset != "high"
    func resolved(_ accuracy: CLLocationAccuracy) -> CLLocationAccuracy {
      forNavigation ? accuracy : max(accuracy, kCLLocationAccuracyBest)
    }
    movingDesiredAccuracy = resolved(resolvedMovingDesiredAccuracy)
    stationaryDesiredAccuracy = resolved(resolvedStationaryDesiredAccuracy)
    activityType = Self.activityType(dictionary["activityType"])
    allowBackgroundLocationUpdates = Self.boolean(
      dictionary["allowBackgroundLocationUpdates"],
      defaultValue: true
    )
    requireAlwaysAuthorization = Self.boolean(
      dictionary["requireAlwaysAuthorization"],
      defaultValue: true
    )
    showBackgroundLocationIndicator = Self.boolean(
      dictionary["showBackgroundLocationIndicator"],
      defaultValue: true
    )
    stationaryConfidenceThreshold = Self.integer(
      dictionary["stationaryConfidenceThreshold"],
      defaultValue: 75,
      minimum: 0,
      maximum: 100
    )
    movingConfidenceThreshold = Self.integer(
      dictionary["movingConfidenceThreshold"],
      defaultValue: 60,
      minimum: 0,
      maximum: 100
    )
    movingConfirmationCount = Self.integer(
      dictionary["movingConfirmationCount"],
      defaultValue: 1,
      minimum: 1,
      maximum: 20
    )
    captureIntent = (dictionary["captureIntent"] as? String) ?? "adaptive"
    activityFreshnessThresholdMs = Self.number(
      dictionary["activityFreshnessThresholdMs"],
      defaultValue: 30_000,
      minimum: 1_000
    )
    staleActivityFallback =
      (dictionary["staleActivityFallback"] as? String) ?? "keepMovingProfile"
    motionFusionMode =
      (dictionary["motionFusionMode"] as? String) ?? "platformActivityOnly"
    unknownMotionFallback =
      (dictionary["unknownMotionFallback"] as? String) ?? "keepMovingProfile"
    motionEvidenceFreshnessMs = Self.number(
      dictionary["motionEvidenceFreshnessMs"],
      defaultValue: 30_000,
      minimum: 1_000
    )
    sensorProbeDurationMs = min(
      Self.number(dictionary["sensorProbeDurationMs"], defaultValue: 4_000, minimum: 500),
      30_000
    )
    sensorProbeCooldownMs = Self.number(
      dictionary["sensorProbeCooldownMs"],
      defaultValue: 20_000,
      minimum: 1_000
    )
    sensorProbeMaximumDurationPerHourMs = min(
      Self.number(
        dictionary["sensorProbeMaximumDurationPerHourMs"],
        defaultValue: 180_000,
        minimum: 1_000
      ),
      3_600_000
    )
    terminationRecoveryMode = IOSTerminationRecoveryMode(
      rawValue: (dictionary["iosTerminationRecoveryMode"] as? String) ?? ""
    ) ?? .interrupted
    let requestedMotionPolicy =
      (dictionary["motionPolicyVersion"] as? NSNumber)?.intValue
      ?? Self.legacyMotionPolicyVersion
    motionPolicyVersion =
      (Self.legacyMotionPolicyVersion...Self.currentMotionPolicyVersion)
        .contains(requestedMotionPolicy)
      ? requestedMotionPolicy : Self.currentMotionPolicyVersion
  }

  var dictionary: [String: Any] {
    var values: [String: Any] = [
      "movingIntervalMs": movingIntervalMs,
      "movingDistanceFilterMeters": movingDistanceFilterMeters,
      "stationaryIntervalMs": stationaryIntervalMs,
      "stationaryDistanceFilterMeters": stationaryDistanceFilterMeters,
      "stationaryTimeoutMs": stationaryTimeoutMs,
      "stationaryConfirmationMs": stationaryTimeoutMs,
      "stationaryProbeDisplacementMeters": stationaryProbeDisplacementMeters,
      "maximumAcceptedAccuracyMeters": maximumAcceptedAccuracyMeters,
      "turnCaptureDegrees": turnCaptureDegrees,
      "desiredAccuracy": movingDesiredAccuracy,
      "stationaryDesiredAccuracy": stationaryDesiredAccuracy,
      "activityType": Self.activityTypeName(activityType),
      "allowBackgroundLocationUpdates": allowBackgroundLocationUpdates,
      "requireAlwaysAuthorization": requireAlwaysAuthorization,
      "showBackgroundLocationIndicator": showBackgroundLocationIndicator,
      "stationaryConfidenceThreshold": stationaryConfidenceThreshold,
      "movingConfidenceThreshold": movingConfidenceThreshold,
      "movingConfirmationCount": movingConfirmationCount,
      "captureIntent": captureIntent,
      "activityFreshnessThresholdMs": activityFreshnessThresholdMs,
      "staleActivityFallback": staleActivityFallback,
      "motionFusionMode": motionFusionMode,
      "unknownMotionFallback": unknownMotionFallback,
      "motionEvidenceFreshnessMs": motionEvidenceFreshnessMs,
      "sensorProbeDurationMs": sensorProbeDurationMs,
      "sensorProbeCooldownMs": sensorProbeCooldownMs,
      "sensorProbeMaximumDurationPerHourMs": sensorProbeMaximumDurationPerHourMs,
      "iosTerminationRecoveryMode": terminationRecoveryMode.rawValue,
      "motionPolicyVersion": motionPolicyVersion,
      "samplingPolicyVersion": samplingPolicyVersion,
    ]
    values["accuracy"] = accuracyPreset
    return values
  }

  /// A missing or invalid sampling version keeps the legacy sampling; one
  /// newer than this side knows samples with the newest it does.
  private static func samplingPolicy(_ value: Any?) -> Int {
    let requested: Int?
    if let number = value as? NSNumber {
      requested = number.intValue
    } else if let string = value as? String {
      requested = Int(string)
    } else {
      requested = nil
    }
    guard let requested, requested >= legacySamplingPolicyVersion else {
      return legacySamplingPolicyVersion
    }
    return min(requested, currentSamplingPolicyVersion)
  }

  private static func number(
    _ value: Any?,
    defaultValue: Double,
    minimum: Double
  ) -> Double {
    let parsed: Double
    if let number = value as? NSNumber {
      parsed = number.doubleValue
    } else if let string = value as? String, let number = Double(string) {
      parsed = number
    } else {
      parsed = defaultValue
    }
    return parsed.isFinite ? max(parsed, minimum) : defaultValue
  }

  private static func integer(
    _ value: Any?,
    defaultValue: Int,
    minimum: Int,
    maximum: Int
  ) -> Int {
    let parsed: Int
    if let number = value as? NSNumber {
      parsed = number.intValue
    } else if let string = value as? String, let number = Int(string) {
      parsed = number
    } else {
      parsed = defaultValue
    }
    return min(max(parsed, minimum), maximum)
  }

  private static func boolean(_ value: Any?, defaultValue: Bool) -> Bool {
    if let bool = value as? Bool {
      return bool
    }
    if let number = value as? NSNumber {
      return number.boolValue
    }
    if let string = value as? String {
      switch string.lowercased() {
      case "true", "yes", "1": return true
      case "false", "no", "0": return false
      default: break
      }
    }
    return defaultValue
  }

  private static func accuracy(
    _ value: Any?,
    defaultValue: CLLocationAccuracy
  ) -> CLLocationAccuracy {
    if let number = value as? NSNumber {
      let meters = number.doubleValue
      switch meters {
      case kCLLocationAccuracyBestForNavigation,
        kCLLocationAccuracyBest,
        kCLLocationAccuracyNearestTenMeters,
        kCLLocationAccuracyHundredMeters,
        kCLLocationAccuracyKilometer,
        kCLLocationAccuracyThreeKilometers:
        return meters
      default:
        return meters > 0 ? meters : defaultValue
      }
    }

    guard let name = value as? String else {
      return defaultValue
    }
    switch name.replacingOccurrences(of: "_", with: "").lowercased() {
    case "bestfornavigation", "navigation", "precise", "precised":
      return kCLLocationAccuracyBestForNavigation
    case "best", "high":
      return kCLLocationAccuracyBest
    case "nearesttenmeters", "medium":
      return kCLLocationAccuracyNearestTenMeters
    case "hundredmeters", "low":
      return kCLLocationAccuracyHundredMeters
    case "kilometer", "lowest":
      return kCLLocationAccuracyKilometer
    case "threekilometers":
      return kCLLocationAccuracyThreeKilometers
    default:
      return defaultValue
    }
  }

  private static func activityType(_ value: Any?) -> CLActivityType {
    guard let name = value as? String else {
      return .fitness
    }
    switch name.replacingOccurrences(of: "_", with: "").lowercased() {
    case "automotivenavigation", "automotive": return .automotiveNavigation
    case "othernavigation", "navigation": return .otherNavigation
    case "airbornenavigation", "airborne": return .airborne
    case "other": return .other
    default: return .fitness
    }
  }

  private static func activityTypeName(_ value: CLActivityType) -> String {
    switch value {
    case .automotiveNavigation: return "automotiveNavigation"
    case .otherNavigation: return "otherNavigation"
    case .airborne: return "airborne"
    case .other: return "other"
    default: return "fitness"
    }
  }
}
