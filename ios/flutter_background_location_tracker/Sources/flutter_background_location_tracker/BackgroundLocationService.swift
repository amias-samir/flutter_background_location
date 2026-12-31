import CoreLocation
import CoreMotion
import Foundation
import UIKit
import UserNotifications

protocol BackgroundLocationServiceDelegate: AnyObject {
  func backgroundLocationService(
    _ service: BackgroundLocationService,
    didReceiveLocation event: [String: Any]
  )
  func backgroundLocationService(
    _ service: BackgroundLocationService,
    didReceiveActivity event: [String: Any]
  )
  func backgroundLocationService(
    _ service: BackgroundLocationService,
    didChangeStatus status: [String: Any]
  )
}

enum BackgroundLocationServiceError: LocalizedError {
  case alreadyTracking
  case invalidTrackId
  case invalidState(String)
  case locationServicesDisabled
  case locationPermissionDenied
  case backgroundPermissionRequired
  case preciseLocationRequired
  case missingUsageDescription(String)
  case backgroundModeMissing
  case permissionRequestInProgress
  case invalidArguments(String)
  case locationJournalCapacity(current: Int, maximum: Int)
  case locationJournalStorageFull
  case locationJournalFailure(String)
  case nativeJournalCursorInvalid

  var code: String {
    switch self {
    case .alreadyTracking: return "already_tracking"
    case .invalidTrackId: return "invalid_track_id"
    case .invalidState: return "invalid_state"
    case .locationServicesDisabled: return "location_services_disabled"
    case .locationPermissionDenied: return "location_permission_denied"
    case .backgroundPermissionRequired: return "background_permission_required"
    case .preciseLocationRequired: return "precise_location_required"
    case .missingUsageDescription: return "missing_usage_description"
    case .backgroundModeMissing: return "background_mode_missing"
    case .permissionRequestInProgress: return "permission_request_in_progress"
    case .invalidArguments: return "invalid_arguments"
    case .locationJournalCapacity: return "location_journal_capacity"
    case .locationJournalStorageFull: return "location_journal_storage_full"
    case .locationJournalFailure: return "location_journal_failure"
    case .nativeJournalCursorInvalid: return "native_journal_cursor_invalid"
    }
  }

  var errorDescription: String? {
    switch self {
    case .alreadyTracking:
      return "Location tracking is already active."
    case .invalidTrackId:
      return "startTracking requires a non-empty trackId."
    case .invalidState(let message):
      return message
    case .locationServicesDisabled:
      return "Location Services are disabled."
    case .locationPermissionDenied:
      return "Location permission is denied or restricted."
    case .backgroundPermissionRequired:
      return "Always location permission is required for background tracking."
    case .preciseLocationRequired:
      return "Precise Location is required for route tracking."
    case .missingUsageDescription(let key):
      return "The host app Info.plist must define \(key)."
    case .backgroundModeMissing:
      return "The host app must enable the Location updates background mode."
    case .permissionRequestInProgress:
      return "A location permission request is already in progress."
    case .invalidArguments(let message):
      return message
    case .locationJournalCapacity(let current, let maximum):
      return "The durable location journal is full (\(current)/\(maximum) pending fixes)."
    case .locationJournalStorageFull:
      return "The phone has no storage space left for new fixes."
    case .locationJournalFailure(let message):
      return message
    case .nativeJournalCursorInvalid:
      return "The native journal cursor is invalid; restart paging from the first page."
    }
  }

  /// What the caller of a journal operation is told about its error.
  init(journalError error: Error) {
    guard let error = error as? NativeLocationJournalError else {
      self = .locationJournalFailure(
        "The durable location journal failed (\(redactedErrorSummary(error)))."
      )
      return
    }
    switch error {
    case .capacity(let current, let maximum):
      self = .locationJournalCapacity(current: current, maximum: maximum)
    case .storageFull:
      self = .locationJournalStorageFull
    case .invalidCursor:
      self = .nativeJournalCursorInvalid
    default:
      self = .locationJournalFailure(error.localizedDescription)
    }
  }
}

private enum TrackingLifecycle: String {
  case idle
  case starting
  case tracking
  case paused
  case stopping
  case interrupted
  case failed
}

private enum TrackingProfile: String {
  case idle
  case moving
  case stationary
  case paused
}

final class BackgroundLocationService: NSObject, CLLocationManagerDelegate {
  static let shared = BackgroundLocationService()

  private let observers = NSHashTable<AnyObject>.weakObjects()

  func addObserver(_ observer: BackgroundLocationServiceDelegate) {
    observers.add(observer)
  }

  func removeObserver(_ observer: BackgroundLocationServiceDelegate) {
    observers.remove(observer)
  }

  private func notifyObservers(
    _ notification: (BackgroundLocationServiceDelegate) -> Void
  ) {
    for case let observer as BackgroundLocationServiceDelegate in observers.allObjects {
      notification(observer)
    }
  }

  private enum PersistenceKey {
    /// Present once any state was written; tells an empty state from an
    /// unreadable one.
    static let stateMarker = "flutter_background_location.state_marker"
    static let lifecycle = "flutter_background_location.lifecycle"
    static let trackId = "flutter_background_location.track_id"
    static let configuration = "flutter_background_location.configuration"
    static let sessionControlToken = "flutter_background_location.session_control_token"
    static let commandRevision = "flutter_background_location.command_revision"
    static let lastCommandId = "flutter_background_location.last_command_id"
    static let captureGenerationId = "flutter_background_location.capture_generation_id"
    static let nativeSessionStartedAt = "flutter_background_location.native_session_started_at"
    static let lastProviderCallbackAt = "flutter_background_location.last_provider_callback_at"
    static let lastProfileTransitionAt = "flutter_background_location.last_profile_transition_at"
    static let lastProfileTransitionReason =
      "flutter_background_location.last_profile_transition_reason"
    static let lastProbeRequestedAt = "flutter_background_location.last_probe_requested_at"
    static let lastProbeCompletedAt = "flutter_background_location.last_probe_completed_at"
    static let lastProbeOutcome = "flutter_background_location.last_probe_outcome"
    /// iOS asks for Always once; from then on only Settings can grant it.
    static let alwaysPromptUsed = "flutter_background_location.always_prompt_used"
    static let stepFinal = "flutter_background_location.step_final"
    static let stepCheckpoint = "flutter_background_location.step_checkpoint"
    static let captureBlocker = "flutter_background_location.capture_blocker"
    static let captureBlockedSince = "flutter_background_location.capture_blocked_since"
    static let blockerBeforeNextFix = "flutter_background_location.blocker_before_next_fix"
  }

  /// A capture generation that ended without its final step count.
  private struct ClosedStepGeneration {
    let generationId: String
    let trackId: String?
    let startedAt: Date
    let endedAt: Date
    /// The live count persisted before the process ended, if any.
    let checkpoint: StepCountRecord?
  }

  private let locationManager: LocationProvider
  private let userDefaults: UserDefaults
  private let locationJournalQueue: NativeLocationJournalQueue
  private let notifications: NotificationClient
  private let notifier: RecordingNotifier
  /// Created with the first state it counts, once `userDefaults` can be read.
  private lazy var meter = CaptureMeter(userDefaults: userDefaults)
  private let recordingMarker: RecordingMarker
  private let notificationCenter: NotificationCenter
  private var appObservers: [NSObjectProtocol] = []

  private var motionManager: CMMotionActivityManager?
  private var motionPermissionProbe: CMMotionActivityManager?
  private var stationaryTransitionWorkItem: DispatchWorkItem?
  // Motion policy 2 state machine; nil while motion policy 1 applies.
  private var stationaryPolicy: StopSamplingPolicy?
  private var stationaryPolicyTick: DispatchWorkItem?
  private var stationaryPolicyTickAt = Date.distantFuture
  private let clock: () -> Date
  /// Whether the current stop does without the best accuracy.
  private var lowPowerStop = false

  private var lifecycle: TrackingLifecycle = .idle
  private var profile: TrackingProfile = .idle
  /// Why the running route records nothing right now (``CaptureBlocker``).
  /// While it is set the lifecycle stays `tracking`, but no capture
  /// generation runs.
  private var captureBlocker: String?
  private var captureBlockedSince: Date?
  /// The blocker the next journaled fix reports: it explains the gap before
  /// that fix, also when the user paused or iOS ended the app in between.
  private var blockerBeforeNextFix: String?
  private var trackId: String?
  private var configuration = TrackingConfiguration.defaults
  private var lastLocationEvent: [String: Any]?
  private var lastActivityEvent: [String: Any]?
  private var lastContinuityHealthPersistedAt: Date?

  /// Unplugged at or below 5 %. Requires battery monitoring, which capture
  /// enables; an unknown level (-1) never counts as nearly empty.
  private var isBatteryNearlyEmpty: Bool {
    let device = UIDevice.current
    guard device.isBatteryMonitoringEnabled, device.batteryState == .unplugged else {
      return false
    }
    let level = device.batteryLevel
    return level >= 0 && level <= 0.05
  }
  private static let continuityHealthPersistInterval: TimeInterval = 15
  private var lastMotionEvidence: [String: Any]?
  private let stepCounter: StepCounter
  private var lastStepCounterAttemptAt = Date.distantPast
  private static let stepCounterRetryInterval: TimeInterval = 60
  /// The newest ended generation's final step count, kept until a newer
  /// generation ends.
  private var stepFinal: StepCountRecord?
  /// The generation that ended last. A late pedometer answer for an older one
  /// is ignored.
  private var endedStepGenerationId: String?
  /// A generation the previous process left without a final step count.
  private var closedStepGeneration: ClosedStepGeneration?
  private static let closedSpanQueryTimeout: TimeInterval = 10
  /// Rotates with every lifecycle request, so a pause or stop waiting for
  /// its final step count never undoes a later command.
  private var lifecycleRequest = 0
  /// Activity readings and profile switches each journaled fix carries.
  private var decisionInputs = DecisionInputJournal()
  private lazy var motionSensorFusion = MotionSensorFusion { [weak self] evidence in
    DispatchQueue.main.async {
      guard let self, self.lifecycle == .tracking || self.lifecycle == .starting else { return }
      self.lastMotionEvidence = evidence
      if evidence["state"] as? String == "moving", self.stationaryPolicy != nil {
        if let next = self.stationaryPolicy?.onMovingEvidence(nowMs: self.nowMs()) {
          self.applyStationaryPolicy(next)
        }
      } else if evidence["state"] as? String == "moving" {
        self.stationaryTransitionWorkItem?.cancel()
        self.stationaryTransitionWorkItem = nil
        self.resetStationaryCandidate()
        self.transition(to: .moving, reason: Self.profileReasonLegacyPolicy)
      } else if evidence["state"] as? String == "stationary" {
        self.finishStationaryTransitionIfQualified()
      }
      self.emitStatus()
    }
  }
  private var lastEmittedLocation: CLLocation?
  /// The system-wide Location Services switch, read for every status map.
  /// `locationServicesEnabled()` is a synchronous call Apple warns can block
  /// the main thread, so it is read once and again whenever Core Location
  /// reports an authorization change, which a switch change also triggers.
  private lazy var locationServicesEnabledCache = locationManager.servicesEnabled
  private var cachedLocationServicesEnabled: Bool { locationServicesEnabledCache }
  /// Records a fix at sharp turns while the moving profile captures them;
  /// under sampling policy 2 it alone chooses the moving profile's fixes.
  private var turnSampler: TurnCaptureSampler?
  private var lastReliableLocation: CLLocation?
  private var stationaryReferenceLocation: CLLocation?
  private var stationaryCandidateLocation: CLLocation?
  private var stationaryCandidateMaximumDisplacement = 0.0
  private var stationaryCandidateHasFollowUpFix = false
  private var movingEvidence = 0
  private var journalPendingCount: Int?
  private var journalFailureMessage: String?
  private var sessionGeneration: Int64 = 0
  private var captureGeneration = IOSCaptureGenerationState()
  private var lastProviderCallbackAt: Date?
  private var lastProfileTransitionAt: Date?
  private var lastProfileTransitionReason: String?

  private static let profileReasonLegacyPolicy = "legacy_policy"
  private static let profileReasonConfigurationUpdate = "configuration_update"
  private var lastProbeRequestedAt: Date?
  private var lastProbeCompletedAt: Date?
  private var lastProbeOutcome: String?
  private var probeTimeoutWorkItem: DispatchWorkItem?
  /// End of the active probe burst; nil when no burst is running.
  private var probeBurstEndsAt: Date?
  private var probeBurstConvergedFixes = 0
  private static let probeBurstDuration: TimeInterval = 15
  private static let probeBurstConvergedFixTarget = 3
  private var recentProviderFixKeys: Set<String> = []
  private var recentProviderFixKeyOrder: [String] = []
  private var pendingTerminationRecovery = false
  /// Fixes delivered by the relaunch itself, before recovery can resume:
  /// recovery waits for Dart's initialize and the journal, and the fix that
  /// woke the app used to be dropped. Bounded; replayed once recovery tracks.
  private var relaunchFixBuffer: [CLLocation] = []
  private static let maximumRelaunchFixes = 5
  /// After this long without a fix a relaunched route doesn't go on by itself:
  /// the user may have ended the day long ago, and is asked instead.
  static let maximumUnattendedGap: TimeInterval = 12 * 60 * 60
  private var replayingRelaunchFixes = false
  private var recoveredFromTermination = false
  private var terminationRecoveryGapStartedAt: Date?
  // Stored as AnyObject so this package can keep its iOS 13 deployment target
  // while using CLBackgroundActivitySession on iOS 17 and later.
  private var backgroundActivitySession: AnyObject?
  private let monotonicDomainId = "ios_process_\(UUID().uuidString)"

  var nativeCommandTrackId: String? { trackId }
  var nativeCommandLifecycleIsIdle: Bool { lifecycle == .idle }
  /// `failed` always means capture has stopped (see `failCapture`).
  var nativeCommandLifecycleIsFailed: Bool { lifecycle == .failed }
  var nativeSessionControlToken: String? {
    userDefaults.string(forKey: PersistenceKey.sessionControlToken)
  }
  var nativeCommandRevision: Int64 {
    max(0, Int64(userDefaults.integer(forKey: PersistenceKey.commandRevision)))
  }
  var nativeLastCommandId: String? {
    userDefaults.string(forKey: PersistenceKey.lastCommandId)
  }

  /// Puts the service in a session state without capturing, for tests.
  func setSessionForTesting(lifecycle: String, trackId: String?) {
    self.lifecycle = TrackingLifecycle(rawValue: lifecycle) ?? .idle
    self.trackId = trackId
  }

  func claimNativeSessionControl(_ token: String) throws {
    guard !token.isEmpty else {
      throw BackgroundLocationServiceError.invalidArguments(
        "Session-control token must not be empty."
      )
    }
    if nativeSessionControlToken != token {
      userDefaults.set(0, forKey: PersistenceKey.commandRevision)
      userDefaults.removeObject(forKey: PersistenceKey.lastCommandId)
    }
    userDefaults.set(token, forKey: PersistenceKey.sessionControlToken)
    guard userDefaults.synchronize() else {
      throw BackgroundLocationServiceError.invalidState(
        "Could not persist native session control."
      )
    }
  }

  func recordNativeCommandResult(token: String, commandId: String, revision: Int64) throws {
    userDefaults.set(token, forKey: PersistenceKey.sessionControlToken)
    userDefaults.set(commandId, forKey: PersistenceKey.lastCommandId)
    userDefaults.set(revision, forKey: PersistenceKey.commandRevision)
    guard userDefaults.synchronize() else {
      throw BackgroundLocationServiceError.invalidState(
        "Could not persist the native command result."
      )
    }
  }

  init(
    userDefaults: UserDefaults = .standard,
    locationManager: LocationProvider = CLLocationManager(),
    locationJournalQueue: NativeLocationJournalQueue = NativeLocationJournalQueue(
      journal: NativeLocationJournal()),
    notifications: NotificationClient = SystemNotificationClient(),
    recordingMarker: RecordingMarker = RecordingMarker(),
    stepCounter: StepCounter = StepCounter(),
    notificationCenter: NotificationCenter = .default,
    clock: @escaping () -> Date = Date.init,
    protectedDataAvailable: @escaping () -> Bool = BackgroundLocationService.protectedDataAvailable,
    isCovered: @escaping () -> Bool = PermissionDialogWatch.appIsCovered
  ) {
    self.userDefaults = userDefaults
    self.locationManager = locationManager
    self.locationJournalQueue = locationJournalQueue
    self.notifications = notifications
    notifier = RecordingNotifier(client: notifications)
    self.recordingMarker = recordingMarker
    self.stepCounter = stepCounter
    self.notificationCenter = notificationCenter
    self.clock = clock
    permissionDialog = PermissionDialogWatch(center: notificationCenter, isCovered: isCovered)
    self.protectedDataAvailable = protectedDataAvailable
    super.init()
    locationManager.delegate = self
    stepCounter.onSteps = { [weak self] generationId, steps in
      self?.handleSteps(steps, generationId: generationId)
    }
    notifier.onLate = { [weak self] lateness in
      self?.count(lateness)
    }
    observeApp()
    if persistedStateReadable() {
      restorePersistedState()
      persistedStateRestored = true
    } else {
      // A relaunch before the first unlock after a reboot cannot read
      // UserDefaults (protected until first user authentication). Restoring
      // then would leave the service idle for the life of the process, and
      // persisting would overwrite the real route state, so both wait.
      protectedDataObserver = notificationCenter.addObserver(
        forName: UIApplication.protectedDataDidBecomeAvailableNotification,
        object: nil,
        queue: .main
      ) { [weak self] _ in
        self?.restoreAfterFirstUnlock()
      }
    }
  }

  deinit {
    (appObservers + [protectedDataObserver].compactMap { $0 })
      .forEach(notificationCenter.removeObserver)
  }

  private func observeApp() {
    // Without a queue the blocks run before `post` returns, on the main thread
    // for UIKit. The process ends right after `willTerminate`.
    let observe = { [notificationCenter] (name: Notification.Name, run: @escaping () -> Void) in
      notificationCenter.addObserver(forName: name, object: nil, queue: nil) { _ in run() }
    }
    appObservers = [
      // iOS reports a change of access by itself; this only makes sure that a
      // waiting route goes on when the user comes back from Settings.
      observe(UIApplication.didBecomeActiveNotification) { [weak self] in
        guard let self, self.captureBlocker != nil else { return }
        self.reviewAccess(reason: "app_active")
      },
      observe(UIApplication.willTerminateNotification) { [weak self] in
        self?.appWillTerminate()
      },
    ]
  }

  /// iOS calls this only while the app still runs, as it does while recording.
  private func appWillTerminate() {
    guard lifecycle == .tracking || lifecycle == .starting else { return }
    persistContinuityHealth()
    userDefaults.synchronize()
    let handedOver = DispatchSemaphore(value: 0)
    notifier.show(.appClosed) { handedOver.signal() }
    _ = handedOver.wait(timeout: .now() + 1)
  }

  private var persistedStateRestored = false
  private var protectedDataObserver: NSObjectProtocol?
  private var initializeRequested = false

  private let protectedDataAvailable: () -> Bool

  /// Whether the persisted state can be read now. `isProtectedDataAvailable`
  /// is false whenever the phone is locked, but UserDefaults stays readable
  /// from the first unlock after a boot on; waiting for the next unlock lost
  /// every route iOS relaunched the app for in a pocket. Any value of ours
  /// proves that it is readable: the marker is written with the state and
  /// never removed.
  private func persistedStateReadable() -> Bool {
    if protectedDataAvailable() { return true }
    return [
      PersistenceKey.stateMarker, PersistenceKey.lifecycle, PersistenceKey.sessionControlToken,
    ].contains { userDefaults.object(forKey: $0) != nil }
  }

  static func protectedDataAvailable() -> Bool {
    // UIApplication may only be read on the main thread; elsewhere keep the
    // previous behavior and restore immediately.
    guard Thread.isMainThread else { return true }
    return UIApplication.shared.isProtectedDataAvailable
  }

  /// Restores the state left unread at launch as soon as it can be read, or
  /// at once for a [command]: Dart only sends one with its own database open,
  /// which has the same protection, so an absent state is really empty.
  private func restoreStateIfPending(forCommand command: Bool = false) {
    guard !persistedStateRestored, command || persistedStateReadable() else { return }
    restoreAfterFirstUnlock()
  }

  private func restoreAfterFirstUnlock() {
    if let observer = protectedDataObserver {
      notificationCenter.removeObserver(observer)
      protectedDataObserver = nil
    }
    guard !persistedStateRestored else { return }
    // Reads again what could not be read at launch.
    userDefaults.synchronize()
    restorePersistedState()
    persistedStateRestored = true
    if !pendingTerminationRecovery {
      // Nothing goes on, so iOS need not start the app again.
      relaunchFixBuffer.removeAll()
      locationManager.stopMonitoringSignificantLocationChanges()
      if recordingMarker.exists, userDefaults.object(forKey: PersistenceKey.stateMarker) == nil {
        // A route was being recorded, but its settings cannot be read. Some
        // iOS versions answer with nothing in an app they started before the
        // first unlock; opened again, it can go on.
        recordingMarker.set(false)
        notifier.show(.askToContinue)
      }
    }
    // Dart may have initialized while the data was locked; prepare the
    // journal and recover now that the route state is known.
    if initializeRequested {
      initialize { _ in }
    } else {
      emitStatus(message: recoveryStatusMessage)
    }
  }

  func initialize(completion: @escaping (Result<[String: Any], Error>) -> Void) {
    restoreStateIfPending()
    initializeRequested = true
    if !persistedStateRestored, recordingMarker.exists {
      // iOS started the app before the phone was first unlocked. Nothing about
      // the route can be read or stored yet. Asking for the next relaunch keeps
      // the app in reach until it can.
      locationManager.startMonitoringSignificantLocationChanges()
    }
    locationJournalQueue.prepare { [weak self] result in
      guard let self else { return }
      switch result {
      case .success(let pendingCount):
        self.journalPendingCount = pendingCount
        self.journalFailureMessage = nil
        self.attemptTerminationRecoveryIfNeeded()
        self.resolveRelaunchStepFinal {
          self.emitStatus(message: self.recoveryStatusMessage)
          completion(.success(self.stateMap()))
        }
      case .failure(let error):
        // The route iOS started the app for cannot go on without the journal.
        if self.pendingTerminationRecovery {
          self.pendingTerminationRecovery = false
          self.relaunchFixBuffer.removeAll()
          self.failCapture(error)
        }
        completion(.failure(BackgroundLocationServiceError(journalError: error)))
      }
    }
  }

  // MARK: - Permissions

  private let permissionDialog: PermissionDialogWatch
  /// The request iOS is being asked for, one question after the other.
  private var permissionRequest: PermissionRequest?
  private var permissionCompletion: (([String: Any]) -> Void)?
  private var remainingPermissionSteps: [PermissionRequest.Step] = []
  private var permissionStep: PermissionRequest.Step?
  /// Rotates with every question, so a late answer to an earlier one is
  /// ignored.
  private var permissionStepNumber = 0
  private var notificationAuthorization = UNAuthorizationStatus.notDetermined
  /// How long iOS may take to say whether notifications are allowed.
  private static let notificationStatusTimeout: TimeInterval = 1

  func requestPermissions(
    _ request: PermissionRequest,
    completion: @escaping ([String: Any]) -> Void
  ) throws {
    guard permissionCompletion == nil else {
      throw BackgroundLocationServiceError.permissionRequestInProgress
    }
    var steps: [PermissionRequest.Step] = []
    switch currentAuthorizationStatus() {
    case .notDetermined where request.location || request.background:
      try requireUsageDescription("NSLocationWhenInUseUsageDescription")
      steps.append(.whileUsing)
    case .authorizedWhenInUse where request.background:
      try requireUsageDescription("NSLocationAlwaysAndWhenInUseUsageDescription")
      steps.append(.always)
    default:
      break
    }
    if request.motion { steps.append(.motion) }
    if request.notifications { steps.append(.notifications) }
    permissionRequest = request
    permissionCompletion = completion
    remainingPermissionSteps = steps
    askNextPermission()
  }

  /// Asks one question at a time. iOS answers each in its own way, or not at
  /// all when nothing changed; ``PermissionDialogWatch`` notices that.
  private func askNextPermission() {
    permissionStepNumber += 1
    let number = permissionStepNumber
    guard let request = permissionRequest, !remainingPermissionSteps.isEmpty else {
      finishPermissionRequest()
      return
    }
    let step = remainingPermissionSteps.removeFirst()
    permissionStep = step
    let answered = { [weak self] in
      DispatchQueue.main.async { self?.permissionAnswered(number) }
    }
    switch step {
    case .whileUsing:
      // Undetermined again, for example after "Allow Once": iOS will ask.
      userDefaults.removeObject(forKey: PersistenceKey.alwaysPromptUsed)
      permissionDialog.begin(answered)
      locationManager.requestWhenInUseAuthorization()
    case .always:
      permissionDialog.begin(
        appearLimit: PermissionDialogWatch.repeatedQuestionLimit, answered)
      locationManager.requestAlwaysAuthorization()
    case .motion:
      let refused = !hasLocationAuthorization && (request.location || request.background)
      guard !refused, CMMotionActivityManager.isActivityAvailable(),
        CMMotionActivityManager.authorizationStatus() == .notDetermined,
        MotionAccess.isDescribed
      else {
        askNextPermission()
        return
      }
      permissionDialog.begin(answered)
      askForMotion(answered)
    case .notifications:
      notifications.readAuthorization { [weak self] status in
        DispatchQueue.main.async {
          guard let self, number == self.permissionStepNumber else { return }
          guard status == .notDetermined else {
            self.askNextPermission()
            return
          }
          self.permissionDialog.begin(answered)
          self.notifications.requestAuthorization(answered)
        }
      }
    }
  }

  private func permissionAnswered(_ number: Int) {
    guard number == permissionStepNumber, permissionCompletion != nil else { return }
    permissionDialog.end()
    if permissionStep == .always, currentAuthorizationStatus() == .authorizedWhenInUse {
      userDefaults.set(true, forKey: PersistenceKey.alwaysPromptUsed)
    }
    askNextPermission()
  }

  /// iOS reported a new authorization, which may be the answer.
  private func locationAuthorizationReported() {
    let authorization = currentAuthorizationStatus()
    if authorization == .authorizedAlways {
      userDefaults.removeObject(forKey: PersistenceKey.alwaysPromptUsed)
    }
    switch permissionStep {
    case .whileUsing where authorization != .notDetermined,
      .always where authorization != .authorizedWhenInUse:
      permissionAnswered(permissionStepNumber)
    default:
      break
    }
  }

  private func finishPermissionRequest() {
    let completion = permissionCompletion
    permissionRequest = nil
    permissionCompletion = nil
    permissionStep = nil
    if let completion { permissionStatus(completion: completion) }
  }

  /// The query's answer comes once the user has answered the question.
  private func askForMotion(_ answered: @escaping () -> Void) {
    let probe = CMMotionActivityManager()
    motionPermissionProbe = probe
    probe.queryActivityStarting(
      from: Date(timeIntervalSinceNow: -60),
      to: Date(),
      to: .main
    ) { [weak self] _, _ in
      self?.motionPermissionProbe = nil
      answered()
    }
  }

  func permissionStatus(completion: @escaping ([String: Any]) -> Void) {
    var waiting = true
    let answer = { [weak self] (status: UNAuthorizationStatus?) in
      guard waiting, let self else { return }
      waiting = false
      if let status { self.notificationAuthorization = status }
      completion(self.permissionMap())
    }
    notifications.readAuthorization { status in
      DispatchQueue.main.async { answer(status) }
    }
    DispatchQueue.main.asyncAfter(deadline: .now() + Self.notificationStatusTimeout) {
      answer(nil)
    }
  }

  private var hasLocationAuthorization: Bool {
    [.authorizedAlways, .authorizedWhenInUse].contains(currentAuthorizationStatus())
  }

  private func permissionMap() -> [String: Any] {
    let authorization = currentAuthorizationStatus()
    let authorized = hasLocationAuthorization
    let motionStatus = CMMotionActivityManager.authorizationStatus()

    let activityGranted = motionStatus == .authorized
    let notificationsGranted =
      notificationAuthorization != .notDetermined && notificationAuthorization != .denied
    let serviceEnabled = locationManager.servicesEnabled
    let preciseLocation = authorized && hasPreciseLocationAuthorization()
    let requiresSettings =
      !serviceEnabled || authorization == .denied
      || authorization == .restricted || (authorized && !preciseLocation)
    let canRequestBackground =
      (authorization == .notDetermined
        || (authorization == .authorizedWhenInUse
          && !userDefaults.bool(forKey: PersistenceKey.alwaysPromptUsed)))
      && hasUsageDescription("NSLocationAlwaysAndWhenInUseUsageDescription")

    var permissions: [String: Any] = [
      "platform": "ios",
      "location": publicLocationPermission(authorization),
      "locationAuthorizationStatus": locationAuthorizationStatus(authorization),
      "locationServicesEnabled": serviceEnabled,
      "locationServiceEnabled": serviceEnabled,
      "preciseLocation": preciseLocation,
      "backgroundLocation": authorization == .authorizedAlways,
      "backgroundModeConfigured": hasLocationBackgroundMode(),
      // Off for this app, or for every app in Low Power Mode, iOS does not
      // start an app again for its location.
      "backgroundRefreshAvailable": UIApplication.shared.backgroundRefreshStatus == .available,
      "activityRecognition": activityGranted,
      "activityRecognitionGranted": activityGranted,
      "motionAuthorization": motionAuthorizationStatus(motionStatus),
      "notifications": notificationsGranted,
      "notificationGranted": notificationsGranted,
      // iOS asks about notifications once.
      "notificationRequiresSettings": notificationAuthorization == .denied,
      // They only tell the user that a recording ended.
      "notificationRequired": false,
      "canRequestBackground": canRequestBackground,
      "requiresSettings": requiresSettings,
      // iOS asks about Motion & Fitness once.
      "activityRequiresSettings": motionStatus == .denied || motionStatus == .restricted,
    ]
    if let message = permissionMessage(
      authorization: authorization,
      serviceEnabled: serviceEnabled,
      preciseLocation: preciseLocation,
      canRequestBackground: canRequestBackground
    ) {
      permissions["message"] = message
    }
    return permissions
  }

  func capabilitiesMap() -> [String: Any] {
    let mockDetectionAvailable: Bool
    if #available(iOS 15.0, *) {
      mockDetectionAvailable = true
    } else {
      mockDetectionAvailable = false
    }

    return [
      "platform": "ios",
      "backgroundTracking": true,
      "backgroundModeConfigured": hasLocationBackgroundMode(),
      "activityRecognition": CMMotionActivityManager.isActivityAvailable(),
      "mockDetection": mockDetectionAvailable,
      "mockDetectionAvailable": mockDetectionAvailable,
      "pauseResume": true,
      "adaptiveSampling": true,
      "durableNativeHandoff": true,
      "nativeJournalCapacity": NativeLocationJournal.maximumPendingEvents,
      "terminatedRecovery": true,
      // Whether that works without a line in the host app.
      "launchObserverActive": LaunchRecovery.isObserving,
      "terminationRecoveryModes": [
        IOSTerminationRecoveryMode.interrupted.rawValue,
        IOSTerminationRecoveryMode.significantChange.rawValue,
      ],
      "motorizedTwoWheelerDetection": false,
    ]
  }

  func start(
    trackId: String,
    configuration: TrackingConfiguration,
    completion: @escaping (Result<[String: Any], Error>) -> Void
  ) {
    restoreStateIfPending(forCommand: true)
    guard lifecycle != .tracking && lifecycle != .starting else {
      completion(.failure(BackgroundLocationServiceError.alreadyTracking))
      return
    }
    guard !trackId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
      completion(.failure(BackgroundLocationServiceError.invalidTrackId))
      return
    }

    do {
      try validateTrackingPreconditions(configuration)
    } catch {
      completion(.failure(error))
      return
    }

    locationJournalQueue.ensureCapacityForCapture { [weak self] result in
      guard let self else { return }
      switch result {
      case .success(let pendingCount):
        self.journalPendingCount = pendingCount
        self.journalFailureMessage = nil
        completion(.success(self.startAfterJournalPrepared(trackId: trackId, configuration: configuration)))
      case .failure(let error):
        completion(.failure(BackgroundLocationServiceError(journalError: error)))
      }
    }
  }

  private func startAfterJournalPrepared(
    trackId: String,
    configuration: TrackingConfiguration
  ) -> [String: Any] {
    lifecycleRequest += 1
    stationaryTransitionWorkItem?.cancel()
    stationaryTransitionWorkItem = nil
    movingEvidence = 0
    lastEmittedLocation = nil
    lastReliableLocation = nil
    stationaryReferenceLocation = nil
    resetStationaryCandidate()
    resetStationaryPolicy()
    if self.trackId != trackId {
      lastLocationEvent = nil
      lastActivityEvent = nil
      blockerBeforeNextFix = nil
    }
    self.trackId = trackId
    self.configuration = configuration
    startCapture(mayAskForMotion: true)
    emitStatus()
    return stateMap()
  }

  /// Starts a capture generation for the current route: when the user starts
  /// or resumes it, when iOS started the app again for it, and when the access
  /// it was waiting for is back. Only the first may ask for a permission.
  private func startCapture(mayAskForMotion: Bool) {
    sessionGeneration += 1
    rotateCaptureGeneration()
    captureBlocker = nil
    captureBlockedSince = nil
    // A route that waited is `tracking` all along.
    if lifecycle != .tracking { lifecycle = .starting }
    profile = .moving
    persistState()
    emitStatus()

    configureLocationManager(for: .moving)
    UIDevice.current.isBatteryMonitoringEnabled = true
    startBackgroundActivitySessionIfNeeded()
    startMotionUpdatesIfPossible(mayAsk: mayAskForMotion)
    motionSensorFusion.start(configuration: configuration, mayAsk: mayAskForMotion)
    startStepCounter()
    startConfiguredLocationUpdates()
    // Actively acquire a fresh fix instead of waiting for a cached or deferred
    // standard-location callback.
    requestStationaryExitProbe()

    lifecycle = .tracking
    persistState()
    notifier.recordingRuns(atStop: false)
  }

  func pause(completion: @escaping (Result<[String: Any], Error>) -> Void) {
    if lifecycle == .paused {
      completion(.success(stateMap()))
      return
    }
    guard lifecycle == .tracking || lifecycle == .starting else {
      completion(
        .failure(
          BackgroundLocationServiceError.invalidState(
            "pauseTracking can only be called while tracking is active."
          )))
      return
    }

    beginEnding()
    emitStatus(message: "user_paused")
    lifecycleRequest += 1
    let request = lifecycleRequest
    // The pedometer is read before capture stops.
    finalizeStepCount { [weak self] in
      guard let self else { return }
      guard request == self.lifecycleRequest else {
        completion(.success(self.stateMap()))
        return
      }
      self.stopNativeUpdates()
      self.locationJournalQueue.fence { [weak self] in
        guard let self else { return }
        self.lifecycle = .paused
        self.profile = .paused
        self.captureBlocker = nil
        self.captureBlockedSince = nil
        self.persistState()
        self.emitStatus()
        completion(.success(self.stateMap()))
      }
    }
  }

  /// The user ended the recording. Stored at once: should the app end before
  /// the last steps and fixes are in, iOS must not start it again to record.
  private func beginEnding() {
    lifecycle = .stopping
    locationManager.stopMonitoringSignificantLocationChanges()
    persistState()
    notifier.clear()
  }

  func resume(
    trackId suppliedTrackId: String?,
    configuration suppliedConfiguration: TrackingConfiguration?,
    completion: @escaping (Result<[String: Any], Error>) -> Void
  ) {
    guard lifecycle == .paused || lifecycle == .interrupted else {
      completion(
        .failure(
          BackgroundLocationServiceError.invalidState(
            "resumeTracking requires a paused or interrupted track."
          )))
      return
    }
    guard let resumedTrackId = suppliedTrackId ?? trackId else {
      completion(.failure(BackgroundLocationServiceError.invalidTrackId))
      return
    }
    start(
      trackId: resumedTrackId,
      configuration: suppliedConfiguration ?? configuration,
      completion: completion
    )
  }

  func stop(
    expectedTrackId: String? = nil,
    reason: String?,
    completion: @escaping (Result<[String: Any], Error>) -> Void
  ) {
    guard lifecycle != .idle else {
      completion(.success(stateMap()))
      return
    }
    if let expectedTrackId,
      let trackId,
      expectedTrackId != trackId
    {
      completion(
        .failure(
          BackgroundLocationServiceError.invalidState(
            "The requested track does not match the native session."
          )))
      return
    }

    beginEnding()
    emitStatus(message: reason)
    lifecycleRequest += 1
    let request = lifecycleRequest
    // The pedometer is read before capture stops.
    finalizeStepCount { [weak self] in
      guard let self else { return }
      guard request == self.lifecycleRequest else {
        completion(.success(self.stateMap()))
        return
      }
      self.stopNativeUpdates()
      self.locationJournalQueue.fence { [weak self] in
        guard let self else { return }
        self.lifecycle = .idle
        self.profile = .idle
        self.trackId = nil
        self.clearPersistedSession()
        self.emitStatus(message: reason)
        completion(.success(self.stateMap()))
      }
    }
  }

  /// Applies new settings to the running or waiting capture, in place: iOS may
  /// refuse to start location updates that were stopped in the background.
  func update(configuration: TrackingConfiguration) -> [String: Any] {
    // A new state machine starts its evidence over, so a stationary route
    // governed by motion policy 2 fails open to moving.
    let usedStationaryPolicy = stationaryPolicy != nil
    self.configuration = configuration
    resetStationaryPolicy()
    if captureBlocker != nil {
      // The rest applies once access is back.
      monitorForRelaunch()
    } else if lifecycle == .tracking {
      if (usedStationaryPolicy || configuration.usesStationaryPolicyV2) && profile == .stationary {
        transition(to: .moving, reason: Self.profileReasonConfigurationUpdate)
      } else {
        configureLocationManager(for: profile)
      }
      if configuration.allowBackgroundLocationUpdates {
        startBackgroundActivitySessionIfNeeded()
      } else {
        stopBackgroundActivitySession()
      }
      monitorForRelaunch()
      // Core Motion reports changes only. Started again it says what the
      // person does now, which the new evidence begins with.
      motionManager?.stopActivityUpdates()
      startMotionUpdatesIfPossible(mayAsk: false)
      motionSensorFusion.start(configuration: configuration, mayAsk: false)
      startStepCounter()
    }
    persistState()
    emitStatus(message: "configuration_updated")
    return stateMap()
  }

  func stateMap(message: String? = nil) -> [String: Any] {
    let motionState: String
    switch profile {
    case _ where captureBlocker != nil:
      motionState = "unknown"
    case .stationary:
      motionState = "stationary"
    case .moving where lifecycle == .tracking || lifecycle == .starting:
      motionState = "moving"
    default:
      motionState = "unknown"
    }
    let locationServicesEnabled = cachedLocationServicesEnabled
    var state: [String: Any] = [
      "platform": "ios",
      "state": lifecycle.rawValue,
      "lifecycle": lifecycle.rawValue,
      "isTracking": lifecycle == .tracking || lifecycle == .starting,
      "isPaused": lifecycle == .paused,
      "nativeServiceActive": lifecycle == .tracking || lifecycle == .starting,
      "backgroundActivitySessionActive": backgroundActivitySession != nil,
      "trackingProfile": profile.rawValue,
      "samplingProfile": profile == .stationary ? "stationary" : "moving",
      "batteryMode": profile == .stationary ? "stationary" : "moving",
      "motionState": motionState,
      "mockDetectionAvailable": isMockDetectionAvailable,
      "locationServicesEnabled": locationServicesEnabled,
      "locationServiceEnabled": locationServicesEnabled,
      "locationJournalHealthy": journalPendingCount != nil && journalFailureMessage == nil,
      "locationJournalCapacity": NativeLocationJournal.maximumPendingEvents,
      "timestamp": epochMilliseconds(Date()),
      "commandRevision": nativeCommandRevision,
      "iosTerminationRecoveryMode": configuration.terminationRecoveryMode.rawValue,
      "recoveredFromTermination": recoveredFromTermination,
    ]
    state["captureBlocker"] = captureBlocker ?? NSNull()
    state["captureBlockedSince"] = captureBlockedSince.map(epochMilliseconds) ?? NSNull()
    if let lastMotionEvidence {
      state["motionEvidence"] = lastMotionEvidence
    }
    if let captureGenerationId = captureGeneration.id {
      state["captureGenerationId"] = captureGenerationId
    }
    if let nativeSessionStartedAt = captureGeneration.startedAt {
      state["nativeSessionStartedAt"] = epochMilliseconds(nativeSessionStartedAt)
    }
    if let steps = stepCounter.steps(for: captureGeneration.id) {
      state["stepCount"] = steps
    }
    if let stepCoverage = currentStepCoverage() {
      state["stepCoverage"] = stepCoverage.map
    }
    if let stepFinal {
      state["stepFinal"] = stepFinal.map
    }
    if let lastProviderCallbackAt {
      state["lastProviderCallbackAt"] = epochMilliseconds(lastProviderCallbackAt)
    }
    if let lastProfileTransitionAt {
      state["lastProfileTransitionAt"] = epochMilliseconds(lastProfileTransitionAt)
    }
    if let lastProfileTransitionReason {
      state["profileTransitionReason"] = lastProfileTransitionReason
    }
    if let lastProbeRequestedAt {
      state["lastProbeRequestedAt"] = epochMilliseconds(lastProbeRequestedAt)
    }
    if let lastProbeCompletedAt {
      state["lastProbeCompletedAt"] = epochMilliseconds(lastProbeCompletedAt)
    }
    if let lastProbeOutcome {
      state["lastProbeOutcome"] = lastProbeOutcome
    }
    if let journalPendingCount {
      state["pendingLocationCount"] = journalPendingCount
    }
    if let journalFailureMessage {
      state["locationJournalError"] = journalFailureMessage
    }
    if let trackId {
      state["trackId"] = trackId
    }
    if let terminationRecoveryGapStartedAt {
      state["terminationRecoveryGapStartedAt"] = epochMilliseconds(
        terminationRecoveryGapStartedAt
      )
    }
    // Always send the key: Dart treats an absent key as a legacy native and
    // falls back to the status time, which would invent a fix that never came.
    state["lastPointAt"] = lastLocationEvent?["timestamp"] ?? NSNull()
    if let lastLocationEvent {
      state["lastLocation"] = lastLocationEvent
    }
    if let lastActivityEvent {
      state["lastActivity"] = lastActivityEvent
    }
    if let message {
      state["message"] = message
    }
    return state
  }

  func lastLocationMap() -> [String: Any]? {
    lastLocationEvent
  }

  func pendingLocations(completion: @escaping (Result<[[String: Any]], Error>) -> Void) {
    locationJournalQueue.pendingLocations { [weak self] result in
      guard let self else { return }
      switch result {
      case .success(let events):
        self.journalPendingCount = events.count
        self.journalFailureMessage = nil
        completion(.success(events))
      case .failure(let error):
        completion(.failure(BackgroundLocationServiceError(journalError: error)))
      }
    }
  }

  func pendingLocationPage(
    cursor: String?,
    maxRecords: Int,
    maxEncodedBytes: Int,
    completion: @escaping (Result<[String: Any], Error>) -> Void
  ) {
    locationJournalQueue.pendingLocationPage(
      cursor: cursor,
      maxRecords: maxRecords,
      maxEncodedBytes: maxEncodedBytes
    ) { [weak self] result in
      guard let self else { return }
      switch result {
      case .success(let page):
        if cursor == nil {
          self.journalPendingCount = page.events.count + page.remainingCount
        }
        self.journalFailureMessage = nil
        completion(.success(page.map))
      case .failure(let error):
        completion(.failure(BackgroundLocationServiceError(journalError: error)))
      }
    }
  }

  func nativeJournalDiagnostic(
    performMaintenance: Bool,
    completion: @escaping ([String: Any]) -> Void
  ) {
    locationJournalQueue.diagnostic(
      performMaintenance: performMaintenance,
      completion: completion
    )
  }

  func acknowledgeLocations(
    eventIds: [String],
    completion: @escaping (Result<[String: Any], Error>) -> Void
  ) {
    locationJournalQueue.acknowledge(eventIds: eventIds) { [weak self] result in
      guard let self else { return }
      switch result {
      case .success(let acknowledgement):
        self.journalPendingCount = acknowledgement.remaining
        self.journalFailureMessage = nil
        completion(
          .success([
            "acknowledged": acknowledgement.deleted,
            "remaining": acknowledgement.remaining,
          ]))
      case .failure(let error):
        completion(.failure(BackgroundLocationServiceError(journalError: error)))
      }
    }
  }

  func deletePendingLocations(
    trackId: String,
    completion: @escaping (Result<Int, Error>) -> Void
  ) {
    locationJournalQueue.deleteTrack(trackId: trackId) { [weak self] result in
      guard let self else { return }
      switch result {
      case .success(let deleted):
        if let pendingCount = self.journalPendingCount {
          self.journalPendingCount = max(0, pendingCount - deleted)
        }
        self.journalFailureMessage = nil
        if self.stepFinal?.trackId == trackId {
          self.stepFinal = nil
          self.userDefaults.removeObject(forKey: PersistenceKey.stepFinal)
        }
        completion(.success(deleted))
      case .failure(let error):
        completion(.failure(BackgroundLocationServiceError(journalError: error)))
      }
    }
  }

  /// How many fixes of a route each capture generation has journaled, so Dart
  /// can tell whether every one of them arrived.
  func journaledFixCounts(
    trackId: String,
    completion: @escaping (Result<[[String: Any]], Error>) -> Void
  ) {
    locationJournalQueue.fixCounts(trackId: trackId) { result in
      completion(result.mapError { BackgroundLocationServiceError(journalError: $0) })
    }
  }

  private func validateTrackingPreconditions(_ configuration: TrackingConfiguration) throws {
    guard locationManager.servicesEnabled else {
      throw BackgroundLocationServiceError.locationServicesDisabled
    }
    guard hasLocationAuthorization else {
      throw BackgroundLocationServiceError.locationPermissionDenied
    }
    if configuration.requireAlwaysAuthorization
      && currentAuthorizationStatus() != .authorizedAlways
    {
      throw BackgroundLocationServiceError.backgroundPermissionRequired
    }
    try validateHostSetup(configuration)
    guard hasPreciseLocationAuthorization() else {
      throw BackgroundLocationServiceError.preciseLocationRequired
    }
  }

  /// Without the background mode, asking for background updates ends the app.
  private func validateHostSetup(_ configuration: TrackingConfiguration) throws {
    guard configuration.allowBackgroundLocationUpdates else { return }
    try requireUsageDescription("NSLocationAlwaysAndWhenInUseUsageDescription")
    guard hasLocationBackgroundMode() else {
      throw BackgroundLocationServiceError.backgroundModeMissing
    }
  }

  // MARK: - Waiting for access

  /// Compares the access to the location with what a running route needs. The
  /// route waits while something is missing and goes on by itself afterwards.
  private func reviewAccess(reason: String) {
    locationServicesEnabledCache = locationManager.servicesEnabled
    // A relaunched route looks for itself once it can go on.
    guard lifecycle == .tracking, !pendingTerminationRecovery else {
      emitStatus(message: reason)
      return
    }
    let blocker = CaptureBlocker.current(locationManager)
    if let blocker, blocker != captureBlocker {
      waitForAccess(blocker)
    } else if blocker == nil, captureBlocker != nil {
      startCapture(mayAskForMotion: false)
      emitStatus(message: "capture_continued")
    } else {
      emitStatus(message: reason)
    }
  }

  /// Ends the capture generation but not the route. Also what a relaunched
  /// route does when it cannot record.
  private func waitForAccess(_ blocker: String) {
    // The user is told once; iOS may start the app many times.
    let isKnown = blocker == captureBlocker
    stopNativeUpdates(waiting: true)
    lifecycle = .tracking
    captureBlocker = blocker
    captureBlockedSince = captureBlockedSince ?? Date()
    blockerBeforeNextFix = blocker
    persistState()
    monitorForRelaunch()
    if !isKnown { notifier.show(.waiting(blocker)) }
    emitStatus(message: "capture_waiting")
  }

  /// Ends a recording whose fixes can no longer be stored.
  private func failCapture(_ error: Error) {
    let failure = BackgroundLocationServiceError(journalError: error)
    journalFailureMessage = failure.localizedDescription
    stopNativeUpdates()
    lifecycle = .failed
    profile = .paused
    captureBlocker = nil
    captureBlockedSince = nil
    persistState()
    if case .locationJournalStorageFull = failure {
      notifier.show(.storageFull)
    } else {
      notifier.show(.notStored)
    }
    emitStatus(message: failure.localizedDescription)
  }

  private func newTurnSampler(for profile: TrackingProfile) -> TurnCaptureSampler? {
    guard profile == .moving,
      configuration.samplesUnfilteredMovingStream || configuration.turnCaptureDegrees > 0
    else {
      return nil
    }
    return TurnCaptureSampler(
      intervalMs: configuration.movingIntervalMs,
      turnDegrees: configuration.turnCaptureDegrees,
      minimumDistanceMeters: configuration.movingDistanceFilterMeters
    )
  }

  private func configureLocationManager(for profile: TrackingProfile) {
    let useStationaryProfile = profile == .stationary
    // Sampling policy 2 takes every fix the moving profile delivers and
    // records one per interval or a turn, whatever the distance moved.
    let unfilteredMoving = profile == .moving && configuration.samplesUnfilteredMovingStream
    turnSampler = newTurnSampler(for: profile)
    // Reconfiguring never emits an extra fix: turns are measured from the
    // last emitted one.
    if let last = lastEmittedLocation { turnSampler?.record(Self.turnFix(last)) }
    locationManager.desiredAccuracy =
      useStationaryProfile
      ? lowPowerStop
        ? max(configuration.stationaryDesiredAccuracy, TrackingConfiguration.lowPowerStopAccuracy)
        : configuration.stationaryDesiredAccuracy
      : configuration.movingDesiredAccuracy
    if useStationaryProfile {
      locationManager.distanceFilter = configuration.stationaryDistanceFilterMeters
    } else {
      locationManager.distanceFilter =
        unfilteredMoving ? kCLDistanceFilterNone : configuration.movingDistanceFilterMeters
    }
    locationManager.activityType = configuration.activityType
    // Core Location's automatic pause can suspend the app before Core Motion
    // has a chance to restore the moving profile. Keep the stream alive and
    // obtain stationary savings from accuracy, distance, and event throttling.
    locationManager.pausesLocationUpdatesAutomatically = false
    locationManager.allowsBackgroundLocationUpdates = configuration.allowBackgroundLocationUpdates
    // iOS 16.4 and later may suspend an app that also monitors significant
    // changes unless its indicator is on.
    locationManager.showsBackgroundLocationIndicator =
      configuration.allowBackgroundLocationUpdates
      && (configuration.showBackgroundLocationIndicator || goesOnAfterRelaunch)
  }

  private var goesOnAfterRelaunch: Bool {
    configuration.terminationRecoveryMode == .significantChange
  }

  /// `mayAsk`: see ``MotionAccess``.
  private func startMotionUpdatesIfPossible(mayAsk: Bool) {
    guard CMMotionActivityManager.isActivityAvailable() else {
      emitStatus(message: "motion_activity_unavailable")
      return
    }
    guard MotionAccess.isDescribed else {
      emitStatus(message: "motion_usage_description_missing")
      return
    }
    guard MotionAccess.isAllowed(mayAsk: mayAsk) else {
      emitStatus(message: "motion_permission_unavailable")
      return
    }

    let manager = CMMotionActivityManager()
    motionManager = manager
    manager.startActivityUpdates(to: .main) { [weak self] activity in
      guard let self, let activity else { return }
      self.handle(activity)
    }
  }

  /// Counts the capture generation's steps when the device and Motion &
  /// Fitness allow.
  private func startStepCounter(at now: Date = Date()) {
    guard lifecycle == .tracking || lifecycle == .starting,
      let generationId = captureGeneration.id,
      let startedAt = captureGeneration.startedAt
    else {
      return
    }
    lastStepCounterAttemptAt = now
    stepCounter.start(generationId: generationId, startedAt: startedAt)
  }

  /// Reads the step count up to now, then calls [then] on the main thread,
  /// so a state read before a pause has every step.
  func flushStepCount(then: @escaping () -> Void) {
    stepCounter.flush(then: then)
  }

  /// Count-free step counter health entries, oldest first.
  /// Applies the detail Dart sent with `initialize` ([DiagnosticsMode]);
  /// clean drops the step counter's diagnostics. Called on the main thread.
  func applyRecordingDetail(_ detail: Any?) {
    if DiagnosticsMode.apply(detail) == DiagnosticsMode.clean {
      stepCounter.clearDiagnostics()
    }
  }

  func stepCounterDiagnostics() -> [[String: Any]] {
    DiagnosticsMode.isFull ? stepCounter.diagnostics : []
  }

  /// The capturing generation's step coverage: `unavailable` while its steps
  /// are not counted, nil without a pedometer or a capturing generation.
  private func currentStepCoverage() -> StepCoverage? {
    if let coverage = stepCounter.coverage(for: captureGeneration.id) {
      return coverage
    }
    guard lifecycle == .tracking || lifecycle == .starting,
      captureBlocker == nil,
      captureGeneration.id != nil,
      StepCounter.isAvailable
    else {
      return nil
    }
    return StepCoverage(state: StepCoverage.unavailable)
  }

  /// Keeps [record] as `stepFinal`, durably, until a newer generation ends.
  /// [trackId] is the route the generation belonged to.
  private func setStepFinal(_ record: StepCountRecord, trackId: String?) {
    var final = record
    final.trackId = trackId
    guard final != stepFinal else { return }
    stepFinal = final
    endedStepGenerationId = final.captureGenerationId
    userDefaults.set(final.propertyList, forKey: PersistenceKey.stepFinal)
  }

  /// Reads the generation's final step count before capture stops, keeps it
  /// as `stepFinal` and reports it in a status, then calls [then] on the main
  /// thread: at once when no steps are counted.
  private func finalizeStepCount(then: @escaping () -> Void) {
    guard stepCounter.isCounting(captureGeneration.id) else {
      then()
      return
    }
    let trackId = trackId
    stepCounter.finalize { [weak self] record in
      guard let self else { return }
      if let record { self.setStepFinal(record, trackId: trackId) }
      self.emitStatus()
      then()
    }
  }

  /// Keeps the final step count of a generation that stops without a flush,
  /// such as on lost access or a journal failure: the count so far at
  /// once, then the pedometer's answer for the generation's whole span.
  private func closeStepGeneration() {
    guard let generationId = captureGeneration.id,
      let startedAt = captureGeneration.startedAt,
      stepCounter.isCounting(generationId),
      endedStepGenerationId != generationId
    else {
      return
    }
    endedStepGenerationId = generationId
    if let record = stepCounter.record(for: generationId) {
      setStepFinal(record, trackId: trackId)
    }
    resolveClosedStepGeneration(
      ClosedStepGeneration(
        generationId: generationId,
        trackId: trackId,
        startedAt: startedAt,
        endedAt: Date(),
        checkpoint: nil
      ),
      timeout: Self.closedSpanQueryTimeout
    )
  }

  /// Resolves, once per process, the final step count of a generation that
  /// was still capturing when the previous process ended. Calls [then] once
  /// the answer is kept, or after the flush timeout; a later answer still
  /// reaches `stepFinal` and a status.
  private func resolveRelaunchStepFinal(then: @escaping () -> Void) {
    guard let closed = closedStepGeneration else {
      then()
      return
    }
    closedStepGeneration = nil
    endedStepGenerationId = closed.generationId
    var waiting = true
    let proceed = {
      guard waiting else { return }
      waiting = false
      then()
    }
    DispatchQueue.main.asyncAfter(deadline: .now() + StepCounter.flushTimeout, execute: proceed)
    resolveClosedStepGeneration(closed, timeout: Self.closedSpanQueryTimeout, then: proceed)
  }

  /// Asks the pedometer for an ended generation's steps and keeps the result
  /// as `stepFinal` (iOS answers for the last seven days).
  private func resolveClosedStepGeneration(
    _ closed: ClosedStepGeneration,
    timeout: TimeInterval,
    then: @escaping () -> Void = {}
  ) {
    stepCounter.querySpan(from: closed.startedAt, to: closed.endedAt, timeout: timeout) {
      [weak self] answer in
      defer { then() }
      guard let self, closed.generationId == self.endedStepGenerationId else { return }
      let before = self.stepFinal
      let known = before?.captureGenerationId == closed.generationId ? before : nil
      guard
        let final = StepCountRecord.closing(
          generationId: closed.generationId,
          answer: answer,
          known: known ?? closed.checkpoint,
          knownFromCheckpoint: known == nil && closed.checkpoint != nil
        )
      else {
        return
      }
      self.setStepFinal(final, trackId: closed.trackId)
      if self.stepFinal != before { self.emitStatus() }
    }
  }

  /// Ends the capture generation. A route that waits for access keeps what
  /// lets it go on by itself: the session that counts the app as in use, and
  /// the relaunch by iOS. Its last fixes still reach Dart.
  private func stopNativeUpdates(waiting: Bool = false) {
    if !waiting { sessionGeneration += 1 }
    // Before the pedometer stops: the generation keeps a final step count on
    // every stop path, not only on a flushed pause or stop.
    closeStepGeneration()
    probeTimeoutWorkItem?.cancel()
    probeTimeoutWorkItem = nil
    probeBurstEndsAt = nil
    locationManager.stopUpdatingLocation()
    locationManager.allowsBackgroundLocationUpdates = false
    locationManager.showsBackgroundLocationIndicator = false
    if !waiting {
      locationManager.stopMonitoringSignificantLocationChanges()
      stopBackgroundActivitySession()
    }
    motionManager?.stopActivityUpdates()
    motionManager = nil
    motionSensorFusion.stop()
    stepCounter.stop()
    lastMotionEvidence = nil
    stationaryTransitionWorkItem?.cancel()
    stationaryTransitionWorkItem = nil
    movingEvidence = 0
    lastEmittedLocation = nil
    lastReliableLocation = nil
    stationaryReferenceLocation = nil
    resetStationaryCandidate()
    resetStationaryPolicy()
  }

  private func startBackgroundActivitySessionIfNeeded() {
    guard configuration.allowBackgroundLocationUpdates,
      backgroundActivitySession == nil
    else {
      return
    }
    if #available(iOS 17.0, *) {
      backgroundActivitySession = CLBackgroundActivitySession()
    }
  }

  private func startConfiguredLocationUpdates() {
    // Standard updates remain the live route provider. Significant-change
    // monitoring is an additional relaunch safety net, never a replacement
    // for the configured interval/distance capture while the route is active.
    locationManager.startUpdatingLocation()
    monitorForRelaunch()
  }

  /// Lets iOS start the app again, after about 500 m, if it ends.
  private func monitorForRelaunch() {
    if goesOnAfterRelaunch {
      locationManager.startMonitoringSignificantLocationChanges()
    } else {
      locationManager.stopMonitoringSignificantLocationChanges()
    }
  }

  private var recoveryStatusMessage: String? {
    if recoveredFromTermination {
      return "termination_recovery_started_gap_possible"
    }
    return lifecycle == .interrupted ? "previous_session_interrupted" : nil
  }

  /// Goes on with the route that was recording when the app ended.
  private func attemptTerminationRecoveryIfNeeded() {
    guard pendingTerminationRecovery else { return }
    pendingTerminationRecovery = false
    let blocker = CaptureBlocker.current(locationManager)
    let asks = blocker == nil && isUnattendedGapTooLong
    guard trackId != nil, !asks, (try? validateHostSetup(configuration)) != nil else {
      // Significant-change monitoring would keep relaunching the app for a
      // route that does not go on.
      relaunchFixBuffer.removeAll()
      locationManager.stopMonitoringSignificantLocationChanges()
      lifecycle = .interrupted
      profile = .paused
      captureBlocker = nil
      captureBlockedSince = nil
      persistState()
      if asks { notifier.show(.askToContinue) }
      return
    }
    if let blocker {
      relaunchFixBuffer.removeAll()
      waitForAccess(blocker)
      return
    }
    startCapture(mayAskForMotion: false)
    recoveredFromTermination = true
    replayRelaunchFixes()
  }

  private var isUnattendedGapTooLong: Bool {
    guard let last = [lastProviderCallbackAt, captureGeneration.startedAt].compactMap({ $0 }).max()
    else { return false }
    return Date().timeIntervalSince(last) > Self.maximumUnattendedGap
  }

  /// Journals the fixes the relaunch delivered before recovery, under the
  /// recovered generation, through the normal delivery path.
  private func replayRelaunchFixes() {
    guard !relaunchFixBuffer.isEmpty else { return }
    let buffered = relaunchFixBuffer
    relaunchFixBuffer.removeAll()
    replayingRelaunchFixes = true
    defer { replayingRelaunchFixes = false }
    receive(buffered)
  }

  private func stopBackgroundActivitySession() {
    if #available(iOS 17.0, *),
      let session = backgroundActivitySession as? CLBackgroundActivitySession
    {
      session.invalidate()
    }
    backgroundActivitySession = nil
  }

  private func handle(_ activity: CMMotionActivity) {
    let event = activityMap(activity)
    lastActivityEvent = event
    decisionInputs.recordReading(event)
    notifyObservers { $0.backgroundLocationService(self, didReceiveActivity: event) }

    let type = event["type"] as? String ?? "unknown"
    let confidence = event["confidence"] as? Int ?? 0
    let evidenceState = event["evidenceState"] as? String ?? "unavailable"

    if ensureStationaryPolicy() {
      if type == "stationary" && confidence >= configuration.stationaryConfidenceThreshold {
        motionSensorFusion.requestAmbiguityProbe(stationaryCandidate: true)
      } else if !StationaryPolicyV2.movingTypes.contains(type) {
        motionSensorFusion.requestAmbiguityProbe()
      }
      noteReading(
        StationaryPolicyV2.Reading(
          type: type,
          confidence: confidence,
          recordedAtMs: (event["timestamp"] as? NSNumber)?.doubleValue ?? nowMs(),
          source: event["source"] as? String ?? StationaryPolicyV2.coreMotionSource
        ))
      return
    }

    guard evidenceState == "fresh" else {
      stationaryTransitionWorkItem?.cancel()
      stationaryTransitionWorkItem = nil
      resetStationaryCandidate()
      movingEvidence = 0
      motionSensorFusion.requestAmbiguityProbe()
      if configuration.staleActivityFallback == "keepMovingProfile"
        || configuration.captureIntent != "adaptive"
      {
        transition(to: .moving, reason: Self.profileReasonLegacyPolicy)
      }
      return
    }

    if type == "stationary" && confidence >= configuration.stationaryConfidenceThreshold {
      // Explicit walking/cycling/vehicle intent keeps the dense moving
      // profile. A pocketed rider may be classified as stationary even while
      // Core Location shows travel; adaptive intent remains battery-aware.
      if configuration.captureIntent != "adaptive" {
        stationaryTransitionWorkItem?.cancel()
        stationaryTransitionWorkItem = nil
        resetStationaryCandidate()
        transition(to: .moving, reason: Self.profileReasonLegacyPolicy)
        return
      }
      movingEvidence = 0
      motionSensorFusion.requestAmbiguityProbe(stationaryCandidate: true)
      scheduleStationaryTransition()
      return
    }

    stationaryTransitionWorkItem?.cancel()
    stationaryTransitionWorkItem = nil
    resetStationaryCandidate()
    guard type != "stationary", type != "unknown",
      confidence >= configuration.movingConfidenceThreshold
    else {
      movingEvidence = 0
      motionSensorFusion.requestAmbiguityProbe()
      if configuration.unknownMotionFallback == "keepMovingProfile"
        || configuration.captureIntent != "adaptive"
      {
        transition(to: .moving, reason: Self.profileReasonLegacyPolicy)
      }
      return
    }

    movingEvidence += 1
    if movingEvidence >= configuration.movingConfirmationCount {
      movingEvidence = 0
      transition(to: .moving, reason: Self.profileReasonLegacyPolicy)
    }
  }

  private func scheduleStationaryTransition() {
    guard profile != .stationary, stationaryTransitionWorkItem == nil else { return }

    stationaryCandidateLocation = lastReliableLocation
    stationaryCandidateMaximumDisplacement = 0
    stationaryCandidateHasFollowUpFix = false

    let workItem = DispatchWorkItem { [weak self] in
      guard let self,
        self.lifecycle == .tracking,
        self.lastActivityEvent?["type"] as? String == "stationary"
      else {
        return
      }
      self.stationaryTransitionWorkItem = nil
      self.finishStationaryTransitionIfQualified()
    }
    stationaryTransitionWorkItem = workItem
    DispatchQueue.main.asyncAfter(
      deadline: .now() + configuration.stationaryTimeoutMs / 1_000,
      execute: workItem
    )
  }

  private func finishStationaryTransitionIfQualified() {
    if stationaryPolicy != nil {
      evaluateStationaryPolicy()
      return
    }
    guard lifecycle == .tracking,
      configuration.captureIntent == "adaptive",
      lastActivityEvent?["type"] as? String == "stationary"
    else {
      return
    }
    if configuration.motionFusionMode == "enhancedSensorFusion" {
      guard let evidence = lastMotionEvidence,
        evidence["state"] as? String == "stationary",
        let observedAt = evidence["observedAt"] as? NSNumber,
        max(0, Date().timeIntervalSince1970 * 1_000 - observedAt.doubleValue)
          <= configuration.motionEvidenceFreshnessMs
      else {
        return
      }
    }
    guard hasLowStationaryDisplacementEvidence() else {
      resetStationaryCandidate()
      emitStatus(message: "stationary_entry_rejected_gps_evidence")
      return
    }
    transition(to: .stationary, reason: Self.profileReasonLegacyPolicy)
  }

  /// Creates the motion-policy-2 state machine when the configuration uses it.
  private func ensureStationaryPolicy() -> Bool {
    guard configuration.usesStationaryPolicyV2 else { return false }
    if stationaryPolicy == nil {
      stationaryPolicy = StopSamplingPolicy(
        motion: StationaryPolicyV2(
          stationaryConfidenceThreshold: configuration.stationaryConfidenceThreshold,
          movingConfidenceThreshold: configuration.movingConfidenceThreshold,
          movingConfirmationCount: configuration.movingConfirmationCount,
          confirmationMs: configuration.stationaryTimeoutMs,
          maximumAcceptedAccuracyMeters: configuration.maximumAcceptedAccuracyMeters
        ),
        adaptsStops: configuration.usesSamplingPolicyV3
      )
    }
    return true
  }

  /// An activity reading for the stop rules.
  func noteReading(_ reading: StationaryPolicyV2.Reading) {
    guard ensureStationaryPolicy(),
      let next = stationaryPolicy?.onReading(reading, nowMs: nowMs())
    else {
      return
    }
    applyStationaryPolicy(next)
  }

  private func handleStationaryPolicyFix(_ location: CLLocation) {
    if isMotionEvidenceEligible(location) { lastReliableLocation = location }
    var mocked = false
    if #available(iOS 15.0, *) {
      mocked = location.sourceInformation?.isSimulatedBySoftware == true
    }
    let fix = StationaryPolicyV2.Fix(
      latitude: location.coordinate.latitude,
      longitude: location.coordinate.longitude,
      accuracyMeters: location.horizontalAccuracy > 0 ? location.horizontalAccuracy : nil,
      speed: location.speed >= 0 ? location.speed : nil,
      speedAccuracy: location.speedAccuracy >= 0 ? location.speedAccuracy : nil,
      hasVerticalAccuracy: location.verticalAccuracy > 0,
      mocked: mocked,
      observedAtMs: location.timestamp.timeIntervalSince1970 * 1_000
    )
    stationaryPolicy?.countsSteps = stepCounter.isCounting(captureGeneration.id)
    if let next = stationaryPolicy?.onFix(fix, nowMs: nowMs()) {
      applyStationaryPolicy(next)
    }
  }

  private func handleSteps(_ steps: Int, generationId: String) {
    guard lifecycle == .tracking, generationId == captureGeneration.id,
      let next = stationaryPolicy?.onSteps(steps, nowMs: nowMs())
    else {
      return
    }
    applyStationaryPolicy(next)
  }

  private func applyStationaryPolicy(_ next: StopSamplingPolicy.Rate) {
    let target: TrackingProfile = next.isStop ? .stationary : .moving
    let changesPower = lowPowerStop != (next == .lowPower)
    lowPowerStop = next == .lowPower
    if profile == .moving || profile == .stationary {
      if changesPower, profile == target, lifecycle == .tracking {
        configureLocationManager(for: profile)
      }
      transition(to: target, reason: stationaryPolicy?.lastTransitionReason)
    }
    scheduleStationaryPolicyTick()
  }

  /// Core Motion reports only changes and a still phone may deliver no fix, so
  /// a pending entry or persistence check needs its own clock.
  private func scheduleStationaryPolicyTick() {
    guard lifecycle == .tracking,
      let delayMs = stationaryPolicy?.evaluationDelayMs(nowMs: nowMs())
    else {
      return
    }
    let dueAt = Date(timeIntervalSinceNow: delayMs / 1_000)
    guard stationaryPolicyTick == nil || dueAt < stationaryPolicyTickAt.addingTimeInterval(-1)
    else {
      return
    }
    stationaryPolicyTick?.cancel()
    stationaryPolicyTickAt = dueAt
    let workItem = DispatchWorkItem { [weak self] in
      guard let self else { return }
      self.stationaryPolicyTick = nil
      self.evaluateStationaryPolicy()
    }
    stationaryPolicyTick = workItem
    // The other clock stands still while the phone sleeps.
    DispatchQueue.main.asyncAfter(
      wallDeadline: .now() + delayMs / 1_000,
      execute: workItem
    )
  }

  private func evaluateStationaryPolicy() {
    guard lifecycle == .tracking,
      let next = stationaryPolicy?.evaluate(nowMs: nowMs())
    else {
      return
    }
    applyStationaryPolicy(next)
  }

  private func resetStationaryPolicy() {
    stationaryPolicyTick?.cancel()
    stationaryPolicyTick = nil
    stationaryPolicy = nil
    lowPowerStop = false
  }

  /// The stop rules' clock.
  private func nowMs() -> Double {
    clock().timeIntervalSince1970 * 1_000
  }

  private func transition(to newProfile: TrackingProfile, reason: String?) {
    guard lifecycle == .tracking, profile != newProfile else { return }
    let now = Date()
    if [.moving, .stationary].contains(profile), [.moving, .stationary].contains(newProfile) {
      decisionInputs.recordTransition(
        atMs: epochMilliseconds(now),
        from: profile.rawValue,
        to: newProfile.rawValue,
        reason: reason
      )
    }
    lastProfileTransitionReason = reason
    stationaryReferenceLocation = newProfile == .stationary ? lastEmittedLocation : nil
    resetStationaryCandidate()
    profile = newProfile
    lastEmittedLocation = nil
    lastProfileTransitionAt = now
    probeBurstEndsAt = nil
    configureLocationManager(for: newProfile)
    persistState()
    if newProfile == .moving {
      requestStationaryExitProbe()
    }
    notifier.recordingRuns(atStop: newProfile == .stationary)
    emitStatus(message: "tracking_profile_changed")
  }

  /// Starts a new native capture generation. Generations rotate only when a
  /// genuine provider session starts or resumes, not for profile/configuration
  /// changes inside the same session.
  private func rotateCaptureGeneration(at date: Date = Date()) {
    captureGeneration.rotate(at: date)
    lastProviderCallbackAt = nil
    lastProfileTransitionAt = date
    lastProfileTransitionReason = nil
    lastProbeRequestedAt = nil
    lastProbeCompletedAt = nil
    lastProbeOutcome = nil
    probeTimeoutWorkItem?.cancel()
    probeTimeoutWorkItem = nil
    probeBurstEndsAt = nil
    recentProviderFixKeys.removeAll(keepingCapacity: true)
    recentProviderFixKeyOrder.removeAll(keepingCapacity: true)
    decisionInputs.reset()
  }

  /// Acquires fresh fixes at start, resume, and stationary exit. The normal
  /// provider remains active, and timeout/failure is health evidence, never
  /// a reason to stop capture.
  ///
  /// `requestLocation()` does nothing while standard updates run, so the probe
  /// is an in-place burst instead: at least Best accuracy with no distance
  /// filter until three converged fixes arrive or 15 s pass, then the active
  /// profile's configuration is restored. Every burst fix is emitted and
  /// tagged `captureOrigin: probeBurst`.
  private func requestStationaryExitProbe() {
    guard lifecycle == .tracking || lifecycle == .starting else { return }

    let requestedAt = Date()
    lastProbeRequestedAt = requestedAt
    lastProbeCompletedAt = nil
    lastProbeOutcome = "pending"
    persistContinuityHealth()

    probeBurstEndsAt = requestedAt.addingTimeInterval(Self.probeBurstDuration)
    probeBurstConvergedFixes = 0
    locationManager.desiredAccuracy = min(
      configuration.movingDesiredAccuracy,
      kCLLocationAccuracyBest
    )
    locationManager.distanceFilter = kCLDistanceFilterNone

    probeTimeoutWorkItem?.cancel()
    let workItem = DispatchWorkItem { [weak self] in
      guard let self else { return }
      self.probeTimeoutWorkItem = nil
      self.endProbeBurst()
      guard self.lastProbeOutcome == "pending" else { return }
      self.lastProbeCompletedAt = Date()
      self.lastProbeOutcome = "timed_out"
      self.persistContinuityHealth()
      self.emitStatus(message: "stationary_exit_probe_timed_out")
    }
    probeTimeoutWorkItem = workItem
    DispatchQueue.main.asyncAfter(deadline: .now() + Self.probeBurstDuration, execute: workItem)
    emitStatus(message: "stationary_exit_probe_requested")
  }

  /// Restores the active profile's request after a probe burst.
  private func endProbeBurst() {
    guard probeBurstEndsAt != nil else { return }
    probeBurstEndsAt = nil
    probeBurstConvergedFixes = 0
    guard lifecycle == .tracking || lifecycle == .starting else { return }
    configureLocationManager(for: profile)
  }

  private func completeStationaryExitProbe(outcome: String) {
    guard lastProbeOutcome == "pending" else { return }
    probeTimeoutWorkItem?.cancel()
    probeTimeoutWorkItem = nil
    lastProbeCompletedAt = Date()
    lastProbeOutcome = outcome
    persistContinuityHealth()
  }

  private func providerFixKey(_ location: CLLocation) -> String {
    let generation = captureGeneration.id ?? "missing_generation"
    return [
      generation,
      String(epochMilliseconds(location.timestamp)),
      String(location.coordinate.latitude.bitPattern, radix: 16),
      String(location.coordinate.longitude.bitPattern, radix: 16),
      String(location.altitude.bitPattern, radix: 16),
      String(location.horizontalAccuracy.bitPattern, radix: 16),
    ].joined(separator: ":")
  }

  private func providerFixEventId(_ providerFixKey: String) -> String {
    // Stable FNV-1a keeps identifiers privacy-safe while making a probe and its
    // matching stream callback idempotent across the native journal handoff.
    var hash: UInt64 = 14_695_981_039_346_656_037
    for byte in providerFixKey.utf8 {
      hash ^= UInt64(byte)
      hash = hash &* 1_099_511_628_211
    }
    return "ios_\(String(hash, radix: 16))"
  }

  private func rememberProviderFix(_ key: String) -> Bool {
    guard recentProviderFixKeys.insert(key).inserted else { return false }
    recentProviderFixKeyOrder.append(key)
    if recentProviderFixKeyOrder.count > 512 {
      let oldest = recentProviderFixKeyOrder.removeFirst()
      recentProviderFixKeys.remove(oldest)
    }
    return true
  }

  private func shouldEmit(_ location: CLLocation) -> Bool {
    guard location.horizontalAccuracy >= 0 else { return false }
    guard let previous = lastEmittedLocation else { return true }
    guard location.timestamp >= previous.timestamp else { return false }

    let stationary = profile == .stationary
    return FixEmissionRule.shouldEmit(
      Self.turnFix(location),
      elapsedMs: location.timestamp.timeIntervalSince(previous.timestamp) * 1_000,
      distanceMeters: location.distance(from: previous),
      intervalMs: stationary ? configuration.stationaryIntervalMs : configuration.movingIntervalMs,
      distanceFilterMeters: stationary
        ? configuration.stationaryDistanceFilterMeters
        : configuration.movingDistanceFilterMeters,
      sampler: turnSampler,
      samplerOnly: profile == .moving && configuration.samplesUnfilteredMovingStream
    )
  }

  private static func turnFix(_ location: CLLocation) -> TurnCaptureSampler.Fix {
    var courseAccuracy: Double?
    if #available(iOS 13.4, *), location.courseAccuracy >= 0 {
      courseAccuracy = location.courseAccuracy
    }
    return TurnCaptureSampler.Fix(
      elapsedMs: location.timestamp.timeIntervalSince1970 * 1_000,
      latitude: location.coordinate.latitude,
      longitude: location.coordinate.longitude,
      speedMetersPerSecond: location.speed >= 0 ? location.speed : nil,
      bearingDegrees: location.course >= 0 ? location.course : nil,
      bearingAccuracyDegrees: courseAccuracy
    )
  }

  private func shouldExitStationary(for location: CLLocation) -> Bool {
    guard profile == .stationary,
      isMotionEvidenceEligible(location),
      let reference = stationaryReferenceLocation,
      isMotionEvidenceEligible(reference),
      location.timestamp >= reference.timestamp
    else {
      return false
    }
    let certainDisplacement = location.distance(from: reference)
      - location.horizontalAccuracy - reference.horizontalAccuracy
    return certainDisplacement
      >= configuration.stationaryProbeDisplacementMeters
  }

  private func recordStationaryCandidateEvidence(_ location: CLLocation) {
    guard isMotionEvidenceEligible(location) else { return }
    lastReliableLocation = location
    guard stationaryTransitionWorkItem != nil else { return }
    guard let candidate = stationaryCandidateLocation else {
      stationaryCandidateLocation = location
      return
    }
    guard location.timestamp > candidate.timestamp else { return }
    stationaryCandidateHasFollowUpFix = true
    stationaryCandidateMaximumDisplacement = max(
      stationaryCandidateMaximumDisplacement,
      location.distance(from: candidate)
        + location.horizontalAccuracy + candidate.horizontalAccuracy
    )
  }

  private func isMotionEvidenceEligible(_ location: CLLocation) -> Bool {
    guard location.horizontalAccuracy > 0,
      location.horizontalAccuracy <= configuration.maximumAcceptedAccuracyMeters
    else { return false }
    if #available(iOS 15.0, *), location.sourceInformation?.isSimulatedBySoftware == true {
      return false
    }
    return true
  }

  /// Whether Core Motion's newest reading is a confident vehicle or bicycle.
  /// It reports only changes, so that reading stays current until the next.
  private var isInVehicleOrOnBicycle: Bool {
    guard let activity = lastActivityEvent,
      let type = activity["type"] as? String,
      type == "automotive" || type == "cycling"
    else {
      return false
    }
    return (activity["confidence"] as? Int ?? 0) >= configuration.movingConfidenceThreshold
  }

  private func hasLowStationaryDisplacementEvidence() -> Bool {
    stationaryCandidateLocation != nil
      && stationaryCandidateHasFollowUpFix
      && stationaryCandidateMaximumDisplacement
        < configuration.stationaryProbeDisplacementMeters
  }

  private func resetStationaryCandidate() {
    stationaryCandidateLocation = nil
    stationaryCandidateMaximumDisplacement = 0
    stationaryCandidateHasFollowUpFix = false
  }

  private func locationMap(_ location: CLLocation, providerFixKey: String) -> [String: Any] {
    let nativeReceivedAt = Date()
    let nativeReceivedAtMs = epochMilliseconds(nativeReceivedAt)
    let providerTimestampMs = epochMilliseconds(location.timestamp)
    var event: [String: Any] = [
      "eventId": providerFixEventId(providerFixKey),
      "lat": location.coordinate.latitude,
      "lon": location.coordinate.longitude,
      "accuracy": location.horizontalAccuracy,
      "timestamp": providerTimestampMs,
      "nativeReceivedAt": nativeReceivedAtMs,
      "providerTimeDeltaMsAtReceipt": nativeReceivedAtMs - providerTimestampMs,
      "monotonicReceivedNanos": Int64(ProcessInfo.processInfo.systemUptime * 1_000_000_000),
      "monotonicDomainId": monotonicDomainId,
      "trackingProfile": profile.rawValue,
      "samplingProfile": profile == .stationary ? "stationary" : "moving",
      "batteryMode": profile == .stationary ? "stationary" : "moving",
      "motionState": profile == .stationary ? "stationary" : "moving",
      "provider": "core_location",
      "nativeLifecycle": lifecycle.rawValue,
    ]
    if let captureGenerationId = captureGeneration.id {
      event["captureGenerationId"] = captureGenerationId
    }
    if let nativeSessionStartedAt = captureGeneration.startedAt {
      event["nativeSessionStartedAt"] = epochMilliseconds(nativeSessionStartedAt)
    }
    if let steps = stepCounter.steps(for: captureGeneration.id) {
      event["stepCount"] = steps
    }
    if let stepCoverage = currentStepCoverage() {
      event["stepCoverage"] = stepCoverage.map
    }
    // Core Location marks unknown values with negative sentinels; send only
    // valid ones (`normalized_location_validity`). A negative vertical
    // accuracy means the altitude itself is invalid.
    if location.verticalAccuracy >= 0 {
      event["altitude"] = location.altitude
      event["verticalAccuracy"] = location.verticalAccuracy
    }
    if location.course >= 0 {
      event["heading"] = location.course
    }
    if location.speed >= 0 {
      event["speed"] = location.speed
    }
    if #available(iOS 13.4, *) {
      if location.courseAccuracy >= 0 {
        event["headingAccuracy"] = location.courseAccuracy
      }
      if location.speedAccuracy >= 0 {
        event["speedAccuracy"] = location.speedAccuracy
      }
    }
    if let trackId {
      event["trackId"] = trackId
    }
    if let activity = lastActivityEvent {
      event["activityType"] = activity["type"]
      event["activityConfidence"] = activity["confidence"]
      event["activityTimestamp"] = activity["timestamp"]
      event["activityEpisodeStartedAt"] = activity["episodeStartedAt"]
      event["activitySource"] = activity["source"]
      event["activityRawType"] = activity["rawType"]
      // Age the reading at this fix, not at its own delivery.
      if let observedAt = activity["timestamp"] as? Int64 {
        let ageMs = max(0, epochMilliseconds(Date()) - observedAt)
        event["activityAgeMs"] = ageMs
        event["activityEvidenceState"] =
          Double(ageMs) <= configuration.activityFreshnessThresholdMs ? "fresh" : "stale"
      } else {
        event["activityAgeMs"] = activity["ageMs"]
        event["activityEvidenceState"] = activity["evidenceState"]
      }
      event["activityProbabilities"] = activity["probabilities"]
    }
    if let lastMotionEvidence {
      event["motionEvidence"] = lastMotionEvidence
    }

    if #available(iOS 15.0, *) {
      let source = location.sourceInformation
      let mocked = source?.isSimulatedBySoftware ?? false
      event["isMocked"] = mocked
      event["mockDetectionAvailable"] = source != nil
      event["mockStatus"] =
        source == nil
        ? "unavailable"
        : (mocked ? "detected" : "not_detected")
      if mocked {
        event["mockEvidence"] = "ios_simulated_by_software"
      }
      if let source {
        event["isProducedByAccessory"] = source.isProducedByAccessory
      }
    } else {
      event["isMocked"] = false
      event["mockDetectionAvailable"] = false
      event["mockStatus"] = "unavailable"
    }
    return event
  }

  private func activityMap(_ activity: CMMotionActivity) -> [String: Any] {
    let type: String
    if activity.automotive {
      type = "automotive"
    } else if activity.cycling {
      type = "cycling"
    } else if activity.running {
      type = "running"
    } else if activity.walking {
      type = "walking"
    } else if activity.stationary {
      type = "stationary"
    } else {
      type = "unknown"
    }

    // `startDate` is when Core Motion's current activity episode began, which
    // can be hours ago during a long stop. The reading itself is current when
    // it is delivered, so freshness is measured from receipt; the episode
    // start is kept separately for diagnostics.
    let timestamp = epochMilliseconds(Date())
    let ageMs: Int64 = 0
    let evidenceState = "fresh"
    let normalizedConfidence = motionConfidence(activity.confidence)
    var probabilities: [String: Int] = [:]
    if activity.stationary { probabilities["stationary"] = normalizedConfidence }
    if activity.walking { probabilities["walking"] = normalizedConfidence }
    if activity.running { probabilities["running"] = normalizedConfidence }
    if activity.cycling { probabilities["cycling"] = normalizedConfidence }
    if activity.automotive { probabilities["automotive"] = normalizedConfidence }
    if activity.unknown { probabilities["unknown"] = normalizedConfidence }

    var event: [String: Any] = [
      "type": type,
      "rawType": type,
      "confidence": normalizedConfidence,
      "timestamp": timestamp,
      "episodeStartedAt": epochMilliseconds(activity.startDate),
      "source": "ios_core_motion_activity",
      "evidenceState": evidenceState,
      "ageMs": ageMs,
      "probabilities": probabilities,
      "stationary": activity.stationary,
      "walking": activity.walking,
      "running": activity.running,
      "cycling": activity.cycling,
      "automotive": activity.automotive,
      "unknown": activity.unknown,
    ]
    if let trackId {
      event["trackId"] = trackId
    }
    return event
  }

  private func motionConfidence(_ confidence: CMMotionActivityConfidence) -> Int {
    switch confidence {
    case .low: return 33
    case .medium: return 67
    case .high: return 100
    @unknown default: return 0
    }
  }

  private func emitStatus(message: String? = nil) {
    let status = stateMap(message: message)
    notifyObservers { $0.backgroundLocationService(self, didChangeStatus: status) }
  }

  private func currentAuthorizationStatus() -> CLAuthorizationStatus {
    locationManager.authorization
  }

  private func hasPreciseLocationAuthorization() -> Bool {
    locationManager.isPrecise
  }

  private var isMockDetectionAvailable: Bool {
    if #available(iOS 15.0, *) {
      return true
    }
    return false
  }

  private func publicLocationPermission(_ status: CLAuthorizationStatus) -> String {
    switch status {
    case .authorizedAlways: return "always"
    case .authorizedWhenInUse: return "whileInUse"
    case .restricted: return "restricted"
    case .denied: return "denied"
    case .notDetermined: return "unknown"
    @unknown default: return "unknown"
    }
  }

  private func locationAuthorizationStatus(_ status: CLAuthorizationStatus) -> String {
    switch status {
    case .notDetermined: return "notDetermined"
    case .restricted: return "restricted"
    case .denied: return "denied"
    case .authorizedAlways: return "always"
    case .authorizedWhenInUse: return "whileInUse"
    @unknown default: return "unknown"
    }
  }

  private func motionAuthorizationStatus(_ status: CMAuthorizationStatus) -> String {
    switch status {
    case .notDetermined: return "notDetermined"
    case .restricted: return "restricted"
    case .denied: return "denied"
    case .authorized: return "authorized"
    @unknown default: return "unknown"
    }
  }

  private func requireUsageDescription(_ key: String) throws {
    guard hasUsageDescription(key) else {
      throw BackgroundLocationServiceError.missingUsageDescription(key)
    }
  }

  private func hasUsageDescription(_ key: String) -> Bool {
    guard let value = Bundle.main.object(forInfoDictionaryKey: key) as? String else {
      return false
    }
    return !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
  }

  private func permissionMessage(
    authorization: CLAuthorizationStatus,
    serviceEnabled: Bool,
    preciseLocation: Bool,
    canRequestBackground: Bool
  ) -> String? {
    if !serviceEnabled {
      return "Location Services are disabled. Enable them in Settings."
    }
    if authorization == .denied || authorization == .restricted {
      return "Location access is unavailable. Review the app's location permission in Settings."
    }
    if authorization == .notDetermined {
      return "Location permission has not been requested."
    }
    if authorization == .authorizedWhenInUse {
      if canRequestBackground {
        return "Always location access is required. Explain background tracking, then request permission again."
      }
      return hasUsageDescription("NSLocationAlwaysAndWhenInUseUsageDescription")
        ? "Always location access is required. iOS asks for it only once; choose Always under Location in the app's settings."
        : "Add NSLocationAlwaysAndWhenInUseUsageDescription before requesting Always access."
    }
    if !preciseLocation {
      return "Precise Location must be enabled for route tracking."
    }
    return nil
  }

  private func hasLocationBackgroundMode() -> Bool {
    guard let modes = Bundle.main.object(forInfoDictionaryKey: "UIBackgroundModes") as? [String]
    else {
      return false
    }
    return modes.contains("location")
  }

  /// Forgets the days the support report lists (`clearRecordingDays`).
  func forgetRecordingDays() {
    meter.clear()
  }

  /// A notice that was pushed back late. The app may be suspended again
  /// before anything else is saved.
  private func count(_ lateness: RecordingNotifier.Lateness) {
    guard persistedStateRestored else { return }
    meter.noticePushedBack(due: lateness == .noticeDue)
    meter.save()
  }

  private func persistState() {
    // Until the persisted state is read, writing would replace it.
    guard persistedStateRestored else { return }
    meter.note(
      recording: lifecycle == .tracking && captureBlocker == nil,
      stopProfile: profile == .stationary)
    meter.save()
    userDefaults.set(true, forKey: PersistenceKey.stateMarker)
    userDefaults.set(lifecycle.rawValue, forKey: PersistenceKey.lifecycle)
    userDefaults.set(trackId, forKey: PersistenceKey.trackId)
    userDefaults.set(configuration.dictionary, forKey: PersistenceKey.configuration)
    userDefaults.set(captureGeneration.id, forKey: PersistenceKey.captureGenerationId)
    userDefaults.set(
      captureGeneration.startedAt?.timeIntervalSince1970,
      forKey: PersistenceKey.nativeSessionStartedAt
    )
    userDefaults.set(captureBlocker, forKey: PersistenceKey.captureBlocker)
    userDefaults.set(
      captureBlockedSince?.timeIntervalSince1970,
      forKey: PersistenceKey.captureBlockedSince
    )
    userDefaults.set(blockerBeforeNextFix, forKey: PersistenceKey.blockerBeforeNextFix)
    persistContinuityHealth()
    recordingMarker.set(
      goesOnAfterRelaunch && (lifecycle == .tracking || lifecycle == .starting))
    // Native capture may start immediately after this write. Make the
    // generation/lifecycle evidence durable before asking Core Location for
    // callbacks so process recovery cannot confuse two provider sessions.
    userDefaults.synchronize()
  }

  /// Persists continuity health for recovery after process death.
  ///
  /// Every provider callback refreshes `lastProviderCallbackAt`; writing five
  /// keys per callback was the main per-fix I/O, so callbacks persist at most
  /// every 15 s. Profile transitions and probe outcomes persist immediately.
  private func persistContinuityHealth(throttled: Bool = false) {
    guard persistedStateRestored else { return }
    let now = Date()
    // iOS gives no shutdown signal, so near an empty battery every callback
    // is persisted.
    if throttled, !isBatteryNearlyEmpty, let last = lastContinuityHealthPersistedAt,
      now.timeIntervalSince(last) < Self.continuityHealthPersistInterval
    {
      return
    }
    lastContinuityHealthPersistedAt = now
    meter.save()
    userDefaults.set(
      lastProviderCallbackAt?.timeIntervalSince1970,
      forKey: PersistenceKey.lastProviderCallbackAt
    )
    userDefaults.set(
      lastProfileTransitionAt?.timeIntervalSince1970,
      forKey: PersistenceKey.lastProfileTransitionAt
    )
    userDefaults.set(
      lastProfileTransitionReason,
      forKey: PersistenceKey.lastProfileTransitionReason
    )
    userDefaults.set(
      lastProbeRequestedAt?.timeIntervalSince1970,
      forKey: PersistenceKey.lastProbeRequestedAt
    )
    userDefaults.set(
      lastProbeCompletedAt?.timeIntervalSince1970,
      forKey: PersistenceKey.lastProbeCompletedAt
    )
    userDefaults.set(lastProbeOutcome, forKey: PersistenceKey.lastProbeOutcome)
    // The live count stands in for a final one if the process ends and the
    // pedometer can't answer afterwards.
    userDefaults.set(
      stepCounter.record(for: captureGeneration.id)?.propertyList,
      forKey: PersistenceKey.stepCheckpoint
    )
  }

  private func restorePersistedState() {
    if let savedConfiguration = userDefaults.dictionary(forKey: PersistenceKey.configuration) {
      configuration = TrackingConfiguration(dictionary: savedConfiguration)
    }
    trackId = userDefaults.string(forKey: PersistenceKey.trackId)
    captureGeneration.restore(
      id: userDefaults.string(forKey: PersistenceKey.captureGenerationId),
      startedAt: persistedDate(forKey: PersistenceKey.nativeSessionStartedAt)
    )
    lastProviderCallbackAt = persistedDate(forKey: PersistenceKey.lastProviderCallbackAt)
    lastProfileTransitionAt = persistedDate(forKey: PersistenceKey.lastProfileTransitionAt)
    lastProfileTransitionReason = userDefaults.string(
      forKey: PersistenceKey.lastProfileTransitionReason
    )
    lastProbeRequestedAt = persistedDate(forKey: PersistenceKey.lastProbeRequestedAt)
    lastProbeCompletedAt = persistedDate(forKey: PersistenceKey.lastProbeCompletedAt)
    lastProbeOutcome = userDefaults.string(forKey: PersistenceKey.lastProbeOutcome)
    stepFinal = StepCountRecord(
      propertyList: userDefaults.dictionary(forKey: PersistenceKey.stepFinal)
    )
    endedStepGenerationId = stepFinal?.captureGenerationId
    blockerBeforeNextFix = userDefaults.string(forKey: PersistenceKey.blockerBeforeNextFix)

    guard let savedValue = userDefaults.string(forKey: PersistenceKey.lifecycle),
      let savedLifecycle = TrackingLifecycle(rawValue: savedValue)
    else {
      return
    }
    if savedLifecycle != .idle { noteClosedStepGeneration() }
    switch savedLifecycle {
    case .paused:
      lifecycle = .paused
      profile = .paused
    case .starting, .tracking:
      terminationRecoveryGapStartedAt = Date()
      if goesOnAfterRelaunch {
        lifecycle = .starting
        profile = .moving
        pendingTerminationRecovery = true
        captureBlocker = userDefaults.string(forKey: PersistenceKey.captureBlocker)
        captureBlockedSince = persistedDate(forKey: PersistenceKey.captureBlockedSince)
      } else {
        lifecycle = .interrupted
        profile = .paused
        userDefaults.set(
          TrackingLifecycle.interrupted.rawValue,
          forKey: PersistenceKey.lifecycle
        )
      }
    case .stopping, .interrupted, .failed:
      lifecycle = .interrupted
      profile = .paused
      userDefaults.set(TrackingLifecycle.interrupted.rawValue, forKey: PersistenceKey.lifecycle)
    case .idle:
      lifecycle = .idle
      profile = .idle
    }
  }

  /// Notes the restored generation when the previous process left it
  /// without a final step count, to ask the pedometer for its span up to
  /// its last provider callback.
  private func noteClosedStepGeneration() {
    guard let generationId = captureGeneration.id,
      let startedAt = captureGeneration.startedAt,
      stepFinal?.captureGenerationId != generationId
    else {
      return
    }
    let checkpoint = StepCountRecord(
      propertyList: userDefaults.dictionary(forKey: PersistenceKey.stepCheckpoint)
    ).flatMap { $0.captureGenerationId == generationId ? $0 : nil }
    let checkpointEnd = checkpoint?.coverage.countedThrough.map {
      Date(timeIntervalSince1970: Double($0) / 1_000)
    }
    closedStepGeneration = ClosedStepGeneration(
      generationId: generationId,
      trackId: trackId,
      startedAt: startedAt,
      endedAt: [startedAt, lastProviderCallbackAt, checkpointEnd].compactMap { $0 }.max()
        ?? startedAt,
      checkpoint: checkpoint
    )
  }

  private func clearPersistedSession() {
    userDefaults.removeObject(forKey: PersistenceKey.lifecycle)
    userDefaults.removeObject(forKey: PersistenceKey.trackId)
    userDefaults.removeObject(forKey: PersistenceKey.configuration)
    userDefaults.removeObject(forKey: PersistenceKey.captureGenerationId)
    userDefaults.removeObject(forKey: PersistenceKey.nativeSessionStartedAt)
    userDefaults.removeObject(forKey: PersistenceKey.lastProviderCallbackAt)
    userDefaults.removeObject(forKey: PersistenceKey.lastProfileTransitionAt)
    userDefaults.removeObject(forKey: PersistenceKey.lastProfileTransitionReason)
    userDefaults.removeObject(forKey: PersistenceKey.lastProbeRequestedAt)
    userDefaults.removeObject(forKey: PersistenceKey.lastProbeCompletedAt)
    userDefaults.removeObject(forKey: PersistenceKey.lastProbeOutcome)
    // The final step count outlives the session until a newer generation ends.
    userDefaults.removeObject(forKey: PersistenceKey.stepCheckpoint)
    userDefaults.removeObject(forKey: PersistenceKey.captureBlocker)
    userDefaults.removeObject(forKey: PersistenceKey.captureBlockedSince)
    userDefaults.removeObject(forKey: PersistenceKey.blockerBeforeNextFix)
    recordingMarker.set(false)
    captureBlocker = nil
    captureBlockedSince = nil
    blockerBeforeNextFix = nil
    captureGeneration.clear()
    lastProviderCallbackAt = nil
    lastProfileTransitionAt = nil
    lastProbeRequestedAt = nil
    lastProbeCompletedAt = nil
    lastProbeOutcome = nil
    probeTimeoutWorkItem?.cancel()
    probeTimeoutWorkItem = nil
    recentProviderFixKeys.removeAll(keepingCapacity: false)
    recentProviderFixKeyOrder.removeAll(keepingCapacity: false)
    pendingTerminationRecovery = false
    relaunchFixBuffer.removeAll()
    recoveredFromTermination = false
    terminationRecoveryGapStartedAt = nil
    userDefaults.synchronize()
  }

  private func persistedDate(forKey key: String) -> Date? {
    guard userDefaults.object(forKey: key) != nil else { return nil }
    return Date(timeIntervalSince1970: userDefaults.double(forKey: key))
  }

  private func epochMilliseconds(_ date: Date) -> Int64 {
    Int64((date.timeIntervalSince1970 * 1_000).rounded())
  }

  // MARK: - CLLocationManagerDelegate

  func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
    receive(locations)
  }

  /// Core Location marks a position it doesn't have with a negative accuracy.
  private static func hasPosition(_ location: CLLocation) -> Bool {
    let place = location.coordinate
    return location.horizontalAccuracy >= 0
      && place.latitude.isFinite && place.longitude.isFinite
      && CLLocationCoordinate2DIsValid(place)
      && location.timestamp.timeIntervalSince1970.isFinite
  }

  private func receive(_ locations: [CLLocation]) {
    let locations = locations.filter(Self.hasPosition)
    // Location updates only stop while a route waits, so iOS delivering one
    // again means that something changed.
    if captureBlocker != nil { reviewAccess(reason: "location_delivered") }
    restoreStateIfPending()
    guard lifecycle == .tracking, captureBlocker == nil else {
      if !persistedStateRestored || (pendingTerminationRecovery && lifecycle == .starting) {
        relaunchFixBuffer.append(contentsOf: locations)
        if relaunchFixBuffer.count > Self.maximumRelaunchFixes {
          relaunchFixBuffer.removeFirst(relaunchFixBuffer.count - Self.maximumRelaunchFixes)
        }
      }
      return
    }
    let now = clock()
    lastProviderCallbackAt = now
    persistContinuityHealth(throttled: true)
    notifier.recordingRuns(atStop: profile == .stationary)
    // Motion & Fitness granted while capturing starts the count.
    if !stepCounter.isCounting(captureGeneration.id),
      now.timeIntervalSince(lastStepCounterAttemptAt) >= Self.stepCounterRetryInterval
    {
      startStepCounter(at: now)
    }
    // Only a fix captured after the request proves the probe; a cached or
    // queued older fix does not.
    if let requestedAt = lastProbeRequestedAt,
      locations.contains(where: { $0.timestamp >= requestedAt })
    {
      completeStationaryExitProbe(outcome: "succeeded")
    }
    let inVehicle = isInVehicleOrOnBicycle
    if let previous = lastEmittedLocation,
      FixCaptureTime.clockMovedBack(previousFixAt: previous.timestamp, now: now)
    {
      // Compared with fixes of the old clock, every new one would be out of
      // order until the clock caught up.
      lastEmittedLocation = nil
      lastReliableLocation = nil
      turnSampler = newTurnSampler(for: profile)
      resetStationaryPolicy()
    }
    var events: [(event: [String: Any], generation: Int64)] = []
    for location in locations {
      if !replayingRelaunchFixes,
        FixCaptureTime.predatesCapture(
          fixAt: location.timestamp,
          captureStartedAt: captureGeneration.startedAt,
          now: now
        )
      {
        continue
      }
      let generation = sessionGeneration
      let fixKey = providerFixKey(location)
      guard rememberProviderFix(fixKey) else { continue }
      // The fix is stamped with the profile in effect when it was captured;
      // a switch its own evaluation causes goes with the next journaled fix.
      let inputsMark = decisionInputs.mark(trackingProfile: profile.rawValue)
      stepCounter.noteFix(
        speed: location.speed >= 0 ? location.speed : nil,
        speedAccuracy: location.speedAccuracy >= 0 ? location.speedAccuracy : nil,
        inVehicle: inVehicle
      )
      if ensureStationaryPolicy() {
        handleStationaryPolicyFix(location)
      } else {
        recordStationaryCandidateEvidence(location)
        if shouldExitStationary(for: location) {
          transition(to: .moving, reason: Self.profileReasonLegacyPolicy)
        }
      }
      let inBurst = probeBurstEndsAt.map { now < $0 } ?? false
      if inBurst, location.horizontalAccuracy > 0,
        location.horizontalAccuracy <= configuration.maximumAcceptedAccuracyMeters
      {
        probeBurstConvergedFixes += 1
      }
      guard inBurst || shouldEmit(location) else { continue }
      lastEmittedLocation = location
      turnSampler?.record(Self.turnFix(location))
      var event = locationMap(location, providerFixKey: fixKey)
      event["captureOrigin"] =
        replayingRelaunchFixes ? "relaunchBuffer" : (inBurst ? "probeBurst" : "providerStream")
      // The capture-time stamp replaces the current profile's.
      event.merge(decisionInputs.take(inputsMark)) { _, captured in captured }
      event["captureBlockedBy"] = blockerBeforeNextFix
      blockerBeforeNextFix = nil
      // Dart must read the same fix now and from the journal.
      events.append((NativeLocationJournal.withoutInvalidNumbers(event), generation))
    }
    if let endsAt = probeBurstEndsAt,
      now >= endsAt || probeBurstConvergedFixes >= Self.probeBurstConvergedFixTarget
    {
      endProbeBurst()
    }
    guard !events.isEmpty else { return }
    // One journal transaction per callback instead of one per fix.
    locationJournalQueue.appendAll(events.map(\.event)) { [weak self] batch in
      guard let self else { return }
      let results: [Result<Int, Error>]
      switch batch {
      case .success(let perEvent):
        results = perEvent
      case .failure(let error):
        results = Array(repeating: .failure(error), count: events.count)
      }
      for (index, result) in results.enumerated() {
        let (event, generation) = events[index]
        switch result {
        case .success(let pendingCount):
          self.journalPendingCount = pendingCount
          self.journalFailureMessage = nil
          if event["captureBlockedBy"] != nil, self.blockerBeforeNextFix == nil {
            self.userDefaults.removeObject(forKey: PersistenceKey.blockerBeforeNextFix)
          }
          guard generation == self.sessionGeneration,
            self.lifecycle == .tracking || self.lifecycle == .starting
          else {
            continue
          }
          self.lastLocationEvent = event
          self.notifyObservers {
            $0.backgroundLocationService(self, didReceiveLocation: event)
          }
        case .failure(let error):
          // One fix that cannot be written says nothing about the next.
          let onlyThisFix = (error as? NativeLocationJournalError)?.isInvalidEvent == true
          guard !onlyThisFix, generation == self.sessionGeneration,
            self.lifecycle == .tracking || self.lifecycle == .starting
          else { continue }
          self.failCapture(error)
          return
        }
      }
    }
  }

  func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
    let coreLocationError = error as? CLError
    if coreLocationError?.code == .locationUnknown {
      completeStationaryExitProbe(outcome: "temporarily_unavailable")
      emitStatus(message: "location_temporarily_unavailable")
      return
    }

    completeStationaryExitProbe(outcome: "failed")

    // Only a route that records reacts. The authorization callback usually got
    // here first; a late denial changes nothing for a route that waits already,
    // or is paused or idle.
    if coreLocationError?.code == .denied, lifecycle == .tracking, captureBlocker == nil {
      waitForAccess(
        CaptureBlocker.current(locationManager) ?? CaptureBlocker.foregroundLocationRequired)
    }
    emitStatus(message: DiagnosticsMode.detail("Location updates failed", error))
  }

  func locationManagerDidPauseLocationUpdates(_ manager: CLLocationManager) {
    emitStatus(message: "location_updates_paused_by_ios")
  }

  func locationManagerDidResumeLocationUpdates(_ manager: CLLocationManager) {
    emitStatus(message: "location_updates_resumed_by_ios")
  }

  func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
    locationAuthorizationReported()
    reviewAccess(reason: "authorization_changed")
  }

  func locationManager(
    _ manager: CLLocationManager,
    didChangeAuthorization status: CLAuthorizationStatus
  ) {
    if #available(iOS 14.0, *) {
      return
    }
    locationAuthorizationReported()
    reviewAccess(reason: "authorization_changed")
  }
}
