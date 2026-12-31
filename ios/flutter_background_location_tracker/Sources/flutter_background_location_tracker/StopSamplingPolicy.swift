import Foundation

/// How often an adaptive route is sampled. Motion policy 2
/// (``StationaryPolicyV2``) says when a stop begins and what may end it;
/// sampling policy 3 (`adaptsStops`) saves energy around it without losing
/// path:
///
/// - A departure that turns out to be none (somebody picks up the phone, walks
///   to the next room) goes back to the stop once `patienceMs` passed without
///   more movement and a good, recent fix is still at the place.
/// - A measured speed at the place counts as movement at once, so a departure
///   that begins inside the stop's radius is recorded from its start.
/// - From `lowPowerAfterMs` on a stop needs less accuracy. The first hint of
///   movement asks for full accuracy again, before movement is certain. A
///   phone whose satellites need too long keeps the ordinary rate at its stops.
///
/// Mirrors the Kotlin `StopSamplingPolicy`; the shared fixture
/// `stop_sampling_v1.json` keeps the two in step. Pure Swift, confined to the
/// main queue; every time is on one clock. Which fixes belong to a stop is
/// decided in Dart and doesn't depend on it.
struct StopSamplingPolicy {
  enum Rate: String {
    case moving
    case stop
    case lowPower = "low_power"

    var isStop: Bool { self != .moving }
  }

  static let samplingPolicyVersion = 3

  /// Without more movement for this long, a departure may have been none.
  static let patienceMs = 90_000.0

  /// The same on a phone that counts no steps, which notices less.
  static let patienceWithoutStepsMs = 105_000.0
  static let recentFixMs = 20_000.0
  static let goodAccuracyMeters = 30.0
  static let speedMaximumAccuracyMeters = 20.0

  /// Fewer steps within `stepWindowMs` are fidgeting.
  static let stepsOfMovement = 10
  static let stepWindowMs = 30_000.0

  static let lowPowerAfterMs = 600_000.0
  static let lowPowerDistanceMeters = 50.0
  private static let goneAccuracyFactor = 1.5

  /// How long a hint of movement keeps the full accuracy on.
  static let alertMs = 60_000.0
  static let slowWakeMs = 10_000.0

  /// So many slow answers in a row end low power for the capture.
  static let slowWakesAllowed = 2

  private static let evaluationIntervalMs = 5_000.0
  private static let revocableReasons: Set<String> = [
    StationaryPolicyV2.reasonMovingReadings,
    StationaryPolicyV2.reasonMovingTransition,
    StationaryPolicyV2.reasonTransitionExit,
    StationaryPolicyV2.reasonMovingEvidence,
    StationaryPolicyV2.reasonSpeedAtStop,
  ]

  private struct StepReport {
    let atMs: Double
    let total: Int
  }

  private var motion: StationaryPolicyV2
  private let adaptsStops: Bool

  private(set) var rate: Rate = .moving

  /// Whether steps are counted, which notice movement that readings miss.
  var countsSteps = false

  /// Why the profile last changed, a `reason` code of the motion policy.
  var lastTransitionReason: String? { motion.lastTransitionReason }

  // The stop just left while it may still turn out to be a false alarm.
  private var left: StationaryPolicyV2.Evidence?
  private var movementAtMs = 0.0
  private var lastGoodFix: StationaryPolicyV2.Evidence?

  // Core Motion reports only changes: its newest moving reading holds until
  // another one replaces it.
  private var coreMotionMoves = false

  private var stopSinceMs = 0.0
  private var alertUntilMs = -Double.infinity

  // The reports of the last window, and the one before it.
  private var stepReports: [StepReport] = []

  private var lowPowerEndedAtMs: Double?
  private var satellitesAskedAtMs: Double?
  private var slowWakes = 0
  private var satellitesWokeAfterMs: Double?

  init(motion: StationaryPolicyV2, adaptsStops: Bool) {
    self.motion = motion
    self.adaptsStops = adaptsStops
  }

  mutating func onReading(_ reading: StationaryPolicyV2.Reading, nowMs: Double) -> Rate {
    _ = motion.onReading(reading, nowMs: nowMs)
    let moves = motion.isMovingReading(reading)
    let stoppedMoving = coreMotionMoves && !moves
    if reading.source == StationaryPolicyV2.coreMotionSource { coreMotionMoves = moves }
    if moves || stoppedMoving { noteMovement(atMs: reading.recordedAtMs, nowMs: nowMs) }
    return review(nowMs)
  }

  /// Fused sensor evidence of movement.
  mutating func onMovingEvidence(nowMs: Double) -> Rate {
    _ = motion.onMovingEvidence(nowMs: nowMs)
    noteMovement(atMs: nowMs, nowMs: nowMs)
    return review(nowMs)
  }

  mutating func onActivityUnavailable(nowMs: Double) -> Rate {
    _ = motion.onActivityUnavailable(nowMs: nowMs)
    return review(nowMs)
  }

  /// The steps counted so far in this capture, `total`.
  mutating func onSteps(_ total: Int, nowMs: Double) -> Rate {
    if let last = stepReports.last, total < last.total { stepReports.removeAll() }
    while stepReports.count > 1, nowMs - stepReports[1].atMs > Self.stepWindowMs {
      stepReports.removeFirst()
    }
    let moved = stepReports.first.map { total - $0.total >= Self.stepsOfMovement } ?? false
    if moved { stepReports.removeAll() }
    stepReports.append(StepReport(atMs: nowMs, total: total))
    if moved { noteMovement(atMs: nowMs, nowMs: nowMs) }
    return review(nowMs)
  }

  mutating func onFix(_ fix: StationaryPolicyV2.Fix, nowMs: Double) -> Rate {
    _ = motion.onFix(fix)
    if rate == .lowPower, looksGone(fix) { alertUntilMs = nowMs + Self.alertMs }
    if adaptsStops, let evidence = motion.evidenceOf(fix) {
      noteSatellites(fix)
      let moves = StationaryPolicyV2.dopplerConfirmsDeparture(
        speed: fix.speed, speedAccuracy: fix.speedAccuracy)
      let accuracy = fix.accuracyMeters ?? .infinity
      if motion.profile == .stationary {
        if moves, motion.place != nil, accuracy <= Self.speedMaximumAccuracyMeters {
          motion.endForSpeed(atMs: fix.observedAtMs)
        }
      } else {
        if accuracy <= Self.goodAccuracyMeters { lastGoodFix = evidence }
        // Certainly gone: nothing to return to.
        if let place = left, moves, !StationaryPolicyV2.isInside(place, evidence) { left = nil }
      }
    }
    return review(nowMs)
  }

  /// Advances the rules that depend on time alone.
  mutating func evaluate(nowMs: Double) -> Rate {
    _ = motion.evaluate(nowMs: nowMs)
    return review(nowMs)
  }

  /// When a rule that depends on time alone needs its next look, from now;
  /// nil while only new evidence can change something.
  func evaluationDelayMs(nowMs: Double) -> Double? {
    if motion.needsEvaluation || left != nil { return Self.evaluationIntervalMs }
    guard adaptsStops, rate == .stop, slowWakes < Self.slowWakesAllowed else { return nil }
    return max(
      Self.evaluationIntervalMs,
      max(stopSinceMs + Self.lowPowerAfterMs, alertUntilMs) - nowMs
    )
  }

  /// How long the satellites took after a low-power stop, once per answer;
  /// nil when nothing new is known.
  mutating func takeSatelliteWake() -> Double? {
    defer { satellitesWokeAfterMs = nil }
    return satellitesWokeAfterMs
  }

  private mutating func noteMovement(atMs: Double, nowMs: Double) {
    if rate == .moving { movementAtMs = max(movementAtMs, atMs) }
    if rate.isStop { alertUntilMs = nowMs + Self.alertMs }
  }

  private mutating func review(_ nowMs: Double) -> Rate {
    let wasStop = rate.isStop
    if motion.profile == .moving {
      if wasStop {
        // A departure seen in the fixes themselves is no false alarm.
        let revocable = motion.lastTransitionReason.map(Self.revocableReasons.contains) ?? false
        left = adaptsStops && revocable ? motion.leftPlace : nil
        movementAtMs = nowMs
        lastGoodFix = nil
      } else {
        returnIfFalseAlarm(nowMs)
      }
    }
    let stops = motion.profile == .stationary
    if stops, !wasStop {
      left = nil
      stopSinceMs = nowMs
      alertUntilMs = -.infinity
    }
    let next: Rate
    if !stops {
      next = .moving
    } else if adaptsStops, slowWakes < Self.slowWakesAllowed,
      nowMs - stopSinceMs >= Self.lowPowerAfterMs, nowMs >= alertUntilMs
    {
      next = .lowPower
    } else {
      next = .stop
    }
    if rate == .lowPower, next != .lowPower { lowPowerEndedAtMs = nowMs }
    if next == .stop { satellitesAskedAtMs = nil }
    if wasStop, next == .moving {
      satellitesAskedAtMs = lowPowerEndedAtMs.flatMap { nowMs - $0 <= Self.alertMs ? nowMs : nil }
    }
    rate = next
    return next
  }

  private mutating func returnIfFalseAlarm(_ nowMs: Double) {
    guard let place = left, !coreMotionMoves else { return }
    let patience = countsSteps ? Self.patienceMs : Self.patienceWithoutStepsMs
    guard nowMs - movementAtMs >= patience, let fix = lastGoodFix,
      fix.observedAtMs > movementAtMs, nowMs - fix.observedAtMs <= Self.recentFixMs,
      StationaryPolicyV2.isInside(place, fix)
    else {
      return
    }
    motion.returnTo(place, nowMs: nowMs)
  }

  /// A hint only, so also from a fix too coarse to end a stop.
  private func looksGone(_ fix: StationaryPolicyV2.Fix) -> Bool {
    guard let place = motion.place, let accuracy = fix.accuracyMeters, accuracy.isFinite,
      !fix.mocked
    else {
      return false
    }
    return StationaryPolicyV2.distanceMeters(
      place, latitude: fix.latitude, longitude: fix.longitude)
      > max(Self.lowPowerDistanceMeters, Self.goneAccuracyFactor * accuracy)
  }

  /// How long a departure waits for its first satellite fix. Only satellites
  /// report how precise a speed is, and only the moving rate delivers a fix
  /// without a distance to cover first.
  private mutating func noteSatellites(_ fix: StationaryPolicyV2.Fix) {
    guard let askedAt = satellitesAskedAtMs, fix.observedAtMs > askedAt,
      fix.speedAccuracy != nil
    else {
      return
    }
    satellitesAskedAtMs = nil
    let wake = fix.observedAtMs - askedAt
    // More than a minute says that the place has no view of the sky, not that
    // the phone is slow.
    guard wake <= Self.alertMs else { return }
    satellitesWokeAfterMs = wake
    slowWakes = wake > Self.slowWakeMs ? slowWakes + 1 : 0
  }
}
