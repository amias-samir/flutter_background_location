import Flutter
import Foundation
import UIKit

// Keep this public registration entry point available to both native package managers.
public final class FlutterBackgroundLocationPlugin: NSObject, FlutterPlugin {
  static let methodChannelName = "flutter_background_location/methods"
  static let locationChannelName = "flutter_background_location/location"
  static let activityChannelName = "flutter_background_location/activity"
  static let statusChannelName = "flutter_background_location/status"

  // Core Location capture must outlive any Flutter engine or scene instance.
  // Recreating this object while a route is active stops CLLocationManager and
  // incorrectly turns a normal background transition into an interruption.
  private let service = BackgroundLocationService.shared
  private let methodChannel: FlutterMethodChannel
  private let locationStreamHandler = FlutterBackgroundEventStreamHandler()
  private let activityStreamHandler = FlutterBackgroundEventStreamHandler()
  private let statusStreamHandler = FlutterBackgroundEventStreamHandler()
  private let engineInstanceId = UUID().uuidString

  public static func register(with registrar: FlutterPluginRegistrar) {
    // Naming the launch observer keeps the linker from dropping it.
    _ = LaunchRecovery.isObserving
    prepareTerminationRecovery()
    let instance = FlutterBackgroundLocationPlugin(messenger: registrar.messenger())
    registrar.addMethodCallDelegate(instance, channel: instance.methodChannel)
  }

  /// Goes on with a route that was recording when the app ended. The plugin
  /// calls this itself when iOS starts the app again, so a host only needs it
  /// where `launchObserverActive` in the capabilities is false.
  public static func prepareTerminationRecovery() {
    let prepare = {
      BackgroundLocationService.shared.initialize { _ in }
    }
    if Thread.isMainThread {
      prepare()
    } else {
      DispatchQueue.main.async(execute: prepare)
    }
  }

  init(messenger: FlutterBinaryMessenger) {
    methodChannel = FlutterMethodChannel(
      name: Self.methodChannelName,
      binaryMessenger: messenger
    )
    super.init()

    service.addObserver(self)
    statusStreamHandler.initialEventProvider = { [weak service] in
      service?.stateMap()
    }
    FlutterEventChannel(
      name: Self.locationChannelName,
      binaryMessenger: messenger
    ).setStreamHandler(locationStreamHandler)
    FlutterEventChannel(
      name: Self.activityChannelName,
      binaryMessenger: messenger
    ).setStreamHandler(activityStreamHandler)
    FlutterEventChannel(
      name: Self.statusChannelName,
      binaryMessenger: messenger
    ).setStreamHandler(statusStreamHandler)
  }

  deinit {
    service.removeObserver(self)
    let engineId = engineInstanceId
    if Thread.isMainThread {
      NativeCommandCoordinator.shared.release(engineId: engineId, engineLeaseToken: nil)
    } else {
      DispatchQueue.main.async {
        NativeCommandCoordinator.shared.release(engineId: engineId, engineLeaseToken: nil)
      }
    }
  }

  public func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    if !Thread.isMainThread {
      DispatchQueue.main.async { [weak self] in
        guard let self else {
          result(
            FlutterError(
              code: "plugin_unavailable",
              message: "The iOS tracking plugin is no longer available.",
              details: nil
            ))
          return
        }
        self.handle(call, result: result)
      }
      return
    }

    let arguments = call.arguments as? [String: Any] ?? [:]
    do {
      switch call.method {
      case "initialize":
        service.applyRecordingDetail(arguments["recordingDetail"])
        service.initialize { [weak self] outcome in
          self?.finish(result, outcome)
        }
      case "requestPermissions":
        try service.requestPermissions(PermissionRequest(arguments: arguments)) { permission in
          result(permission)
        }
      case "getPermissionStatus":
        service.permissionStatus { permission in result(permission) }
      case "getCapabilities":
        result(service.capabilitiesMap())
      case "getProtocolInfo":
        result(protocolInfo())
      case "acquireCommandLease":
        acquireCommandLease(arguments: arguments, result: result)
      case "releaseCommandLease":
        NativeCommandCoordinator.shared.release(
          engineId: engineInstanceId,
          engineLeaseToken: arguments["engineLeaseToken"] as? String
        )
        result(true)
      case "startTrackingV2":
        executeLeasedCommand(arguments: arguments, result: result) { leasedResult in
          guard let trackId = arguments["trackId"] as? String else {
            leasedResult(FlutterError(
              code: "invalid_track_id",
              message: "startTracking requires a non-empty trackId.",
              details: nil
            ))
            return
          }
          self.service.start(
            trackId: trackId,
            configuration: self.trackingConfiguration(from: arguments)
          ) { [weak self] outcome in self?.finish(leasedResult, outcome) }
        }
      case "pauseTrackingV2":
        executeLeasedCommand(arguments: arguments, result: result) { leasedResult in
          self.service.pause { [weak self] outcome in self?.finish(leasedResult, outcome) }
        }
      case "resumeTrackingV2":
        executeLeasedCommand(arguments: arguments, result: result) { leasedResult in
          let suppliedConfiguration = self.hasConfiguration(in: arguments)
            ? self.trackingConfiguration(from: arguments) : nil
          self.service.resume(
            trackId: arguments["trackId"] as? String,
            configuration: suppliedConfiguration
          ) { [weak self] outcome in self?.finish(leasedResult, outcome) }
        }
      case "stopTrackingV2":
        executeLeasedCommand(arguments: arguments, result: result) { leasedResult in
          self.service.stop(
            expectedTrackId: arguments["trackId"] as? String,
            reason: arguments["reason"] as? String
          ) { [weak self] outcome in self?.finish(leasedResult, outcome) }
        }
      case "updateConfigV2":
        executeLeasedCommand(arguments: arguments, result: result) { leasedResult in
          leasedResult(self.service.update(configuration: self.trackingConfiguration(from: arguments)))
        }
      case "startTracking":
        try guardLegacyCommand(result: result) {
          guard let trackId = arguments["trackId"] as? String else {
            throw BackgroundLocationServiceError.invalidTrackId
          }
          service.start(
            trackId: trackId,
            configuration: trackingConfiguration(from: arguments)
          ) { [weak self] outcome in
            self?.finish(result, outcome)
          }
        }
      case "pauseTracking":
        guardLegacyCommand(result: result) {
        service.pause { [weak self] outcome in
          self?.finish(result, outcome)
        }
        }
      case "resumeTracking":
        guardLegacyCommand(result: result) {
        let suppliedTrackId = arguments["trackId"] as? String
        let suppliedConfiguration =
          hasConfiguration(in: arguments)
          ? trackingConfiguration(from: arguments)
          : nil
        service.resume(
            trackId: suppliedTrackId,
            configuration: suppliedConfiguration
        ) { [weak self] outcome in
          self?.finish(result, outcome)
        }
        }
      case "stopTracking":
        guardLegacyCommand(result: result) {
        service.stop(
            expectedTrackId: arguments["trackId"] as? String,
            reason: arguments["reason"] as? String
        ) { [weak self] outcome in
          self?.finish(result, outcome)
        }
        }
      case "isTracking":
        let state = service.stateMap()
        result(state["isTracking"] as? Bool ?? false)
      case "getState":
        service.flushStepCount { [service] in result(service.stateMap()) }
      case "getStepCounterDiagnostics":
        result(service.stepCounterDiagnostics())
      case "getLastLocation":
        result(service.lastLocationMap())
      case "getPendingLocations":
        service.pendingLocations { [weak self] outcome in
          self?.finish(result, outcome)
        }
      case "getPendingLocationsPage":
        service.pendingLocationPage(
          cursor: arguments["cursor"] as? String,
          maxRecords: arguments["maxRecords"] as? Int ?? 100,
          maxEncodedBytes: arguments["maxEncodedBytes"] as? Int ?? 256 * 1_024
        ) { [weak self] outcome in
          self?.finish(result, outcome)
        }
      case "getJournaledFixCounts":
        guard let trackId = arguments["trackId"] as? String, !trackId.isEmpty else {
          throw BackgroundLocationServiceError.invalidTrackId
        }
        service.journaledFixCounts(trackId: trackId) { [weak self] outcome in
          self?.finish(result, outcome)
        }
      case "getNativeJournalDiagnostic":
        service.nativeJournalDiagnostic(
          performMaintenance: arguments["performMaintenance"] as? Bool ?? false
        ) { diagnostic in
          result(diagnostic)
        }
      case "acknowledgeLocations":
        guard let eventIds = arguments["eventIds"] as? [String] else {
          throw BackgroundLocationServiceError.invalidArguments(
            "acknowledgeLocations requires an eventIds string list."
          )
        }
        service.acknowledgeLocations(eventIds: eventIds) { [weak self] outcome in
          self?.finish(result, outcome)
        }
      case "prepareRouteDatabase":
        guard let path = arguments["path"] as? String, !path.isEmpty else {
          result(arguments["path"])
          return
        }
        let include = (arguments["includeInBackup"] as? Bool) ?? false
        let detailed = (arguments["detailed"] as? Bool) ?? false
        // Moving the file can take a moment, so not on the main thread.
        RouteDatabaseFile.queue.async {
          let status = RouteDatabaseFile.prepare(path: path, includeInBackup: include)
          DispatchQueue.main.async { result(detailed ? status.map : status.path) }
        }
      case "checkRouteDatabase":
        guard let path = arguments["path"] as? String, !path.isEmpty else {
          throw BackgroundLocationServiceError.invalidArguments("A database path is required.")
        }
        // Reads the whole file, which may be large; nothing waits for it.
        DispatchQueue.global(qos: .utility).async {
          let damaged = RouteDatabaseFile.findsDamage(URL(fileURLWithPath: path))
          DispatchQueue.main.async { result(damaged) }
        }
      case "setAsideRouteDatabase":
        guard let path = arguments["path"] as? String, !path.isEmpty else {
          throw BackgroundLocationServiceError.invalidArguments("A database path is required.")
        }
        RouteDatabaseFile.queue.async {
          let free = RouteDatabaseFile.setAside(path: path)
          DispatchQueue.main.async { result(free) }
        }
      case "getStorageReport":
        let folder = (arguments["exportDirectoryName"] as? String) ?? "flutter_background_location"
        RouteDatabaseFile.queue.async {
          let report: [String: Any] = [
            "freeBytes": DeviceReport.freeStorage() ?? NSNull(),
            "exportBytes": ExportFolder.size(directoryName: folder) ?? NSNull(),
          ]
          DispatchQueue.main.async { result(report) }
        }
      case "applyRouteDatabaseBackup":
        guard let path = arguments["path"] as? String, !path.isEmpty else {
          throw BackgroundLocationServiceError.invalidArguments("A database path is required.")
        }
        let include = (arguments["includeInBackup"] as? Bool) ?? false
        RouteDatabaseFile.queue.async {
          let outcome = Result { try RouteDatabaseFile.applyBackup(path: path, include: include) }
          DispatchQueue.main.async { self.finish(result, outcome.map { true }) }
        }
      case "prepareExportFolder":
        guard let path = arguments["path"] as? String, !path.isEmpty else {
          throw BackgroundLocationServiceError.invalidArguments("An export folder is required.")
        }
        let include = (arguments["includeInBackup"] as? Bool) ?? false
        RouteDatabaseFile.queue.async {
          let outcome = Result { try ExportFolder.prepare(path: path, includeInBackup: include) }
          DispatchQueue.main.async { self.finish(result, outcome.map { true }) }
        }
      case "clearNativeTrackData":
        guard let trackId = arguments["trackId"] as? String, !trackId.isEmpty else {
          throw BackgroundLocationServiceError.invalidTrackId
        }
        service.deletePendingLocations(trackId: trackId) { [weak self] outcome in
          self?.finish(result, outcome)
        }
      case "updateConfig":
        guardLegacyCommand(result: result) {
          result(service.update(configuration: trackingConfiguration(from: arguments)))
        }
      // iOS has no public link to the Location Services switch. The app's own
      // page leads to the location permission and is one step away from it.
      case "openAppSettings", "openLocationSettings":
        openAppSettings(result: result)
      case "getDeviceReport":
        result(DeviceReport.map())
      case "clearRecordingDays":
        service.forgetRecordingDays()
        result(nil)
      default:
        result(FlutterMethodNotImplemented)
      }
    } catch let error as BackgroundLocationServiceError {
      result(
        FlutterError(
          code: error.code,
          message: error.localizedDescription,
          details: redactedCommandState()
        ))
    } catch {
      result(
        FlutterError(
          code: "ios_error",
          message: Self.safeErrorMessage("The iOS tracking call failed.", error),
          details: nil
        ))
    }
  }

  private func acquireCommandLease(arguments: [String: Any], result: @escaping FlutterResult) {
    guard let trackId = arguments["trackId"] as? String, !trackId.isEmpty,
      let sessionToken = arguments["sessionControlToken"] as? String, !sessionToken.isEmpty
    else {
      result(FlutterError(
        code: "native_command_lease_invalid",
        message: "A track ID and session-control token are required.",
        details: nil
      ))
      return
    }
    do {
      let lease = try NativeCommandCoordinator.shared.acquire(
        service: service,
        engineId: engineInstanceId,
        trackId: trackId,
        sessionControlToken: sessionToken
      )
      result([
        "engineLeaseToken": lease.engineLeaseToken,
        "commandRevision": service.nativeCommandRevision,
      ])
    } catch let rejection as NativeCommandCoordinator.Rejection {
      result(commandError(rejection))
    } catch {
      result(FlutterError(
        code: "native_state_persistence_failed",
        message: Self.safeErrorMessage("Could not persist the native command lease.", error),
        details: redactedCommandState()
      ))
    }
  }

  private func guardLegacyCommand(result: @escaping FlutterResult, operation: () throws -> Void) rethrows {
    if NativeCommandCoordinator.shared.hasLease {
      result(FlutterError(
        code: "native_command_lease_conflict",
        message: "A negotiated command lease owns native lifecycle changes.",
        details: redactedCommandState()
      ))
      return
    }
    try operation()
  }

  private func executeLeasedCommand(
    arguments: [String: Any],
    result: @escaping FlutterResult,
    operation: (@escaping FlutterResult) -> Void
  ) {
    let permit: NativeCommandCoordinator.Permit
    do {
      permit = try NativeCommandCoordinator.shared.begin(
        service: service,
        engineId: engineInstanceId,
        arguments: arguments
      )
    } catch let rejection as NativeCommandCoordinator.Rejection {
      result(commandError(rejection))
      return
    } catch {
      result(FlutterError(
        code: "ios_error",
        message: Self.safeErrorMessage("Could not reserve the native command.", error),
        details: nil
      ))
      return
    }
    if permit.replayed {
      var state = service.stateMap()
      state["commandRevision"] = permit.revision
      result(state)
      return
    }
    operation { [weak self] value in
      guard let self else { return }
      if value is FlutterError {
        NativeCommandCoordinator.shared.fail(permit)
        result(value)
        return
      }
      do {
        let revision = try NativeCommandCoordinator.shared.complete(service: self.service, permit: permit)
        var response = value as? [String: Any] ?? ["value": value as Any]
        response["commandRevision"] = revision
        result(response)
      } catch let rejection as NativeCommandCoordinator.Rejection {
        result(self.commandError(rejection))
      } catch {
        result(FlutterError(
          code: "native_state_persistence_failed",
          message: Self.safeErrorMessage("Could not persist the native command result.", error),
          details: self.redactedCommandState()
        ))
      }
    }
  }

  private func commandError(_ rejection: NativeCommandCoordinator.Rejection) -> FlutterError {
    FlutterError(code: rejection.code, message: rejection.message, details: redactedCommandState())
  }

  /// Developer-facing failure text that names the error domain and code but
  /// never echoes the platform description, which can carry paths or identifiers.
  static func safeErrorMessage(_ summary: String, _ error: Error) -> String {
    "\(summary) (\(redactedErrorSummary(error)))"
  }

  private func redactedCommandState() -> [String: Any] {
    let state = service.stateMap()
    return [
      "state": state["state"] as Any,
      "isTracking": state["isTracking"] as Any,
      "isPaused": state["isPaused"] as Any,
      "commandRevision": service.nativeCommandRevision,
    ]
  }

  private func trackingConfiguration(from arguments: [String: Any]) -> TrackingConfiguration {
    if let nested = arguments["config"] as? [String: Any] {
      return TrackingConfiguration(dictionary: nested)
    }
    // Accept flattened configuration maps for compatibility with early clients.
    return TrackingConfiguration(dictionary: arguments)
  }

  private func hasConfiguration(in arguments: [String: Any]) -> Bool {
    if arguments["config"] is [String: Any] {
      return true
    }
    return arguments.keys.contains { key in
      key.hasSuffix("Ms") || key.hasSuffix("Meters") || key == "desiredAccuracy"
        || key == "activityType" || key == "iosTerminationRecoveryMode"
    }
  }

  private func finish<T>(_ result: @escaping FlutterResult, _ outcome: Result<T, Error>) {
    switch outcome {
    case .success(let value):
      result(value)
    case .failure(let error as BackgroundLocationServiceError):
      result(
        FlutterError(
          code: error.code,
          message: error.localizedDescription,
          details: redactedCommandState()
        ))
    case .failure(let error):
      result(
        FlutterError(
          code: "ios_error",
          message: Self.safeErrorMessage("The iOS tracking call failed.", error),
          details: nil
        ))
    }
  }

  private func protocolInfo() -> [String: Any] {
    [
      "version": 2,
      "capabilityCodes": [
        "paused_stop_expected_track",
        "staged_permission_requests",
        "active_prerequisite_monitor",
        "ios_serial_journal_queue",
        "paged_journal",
        "byte_bounded_journal",
        "native_journal_diagnostics",
        "track_scoped_native_clear",
        "command_lease",
        "ios_significant_change_recovery",
        "normalized_location_validity",
        "journal_nested_json_payload",
        "ios_probe_burst",
        "stationary_policy_v2",
        "journaled_decision_inputs",
        "profile_stamp_at_capture",
        "fix_sampling_v2",
        // `samplingPolicyVersion` 3: stops that need less energy.
        "stop_sampling_v3",
        "step_counter_diagnostics",
        // `recordingDetail` with `initialize`: clean keeps no diagnostics.
        "recording_detail_mode",
        // `prepareRouteDatabase` and `applyRouteDatabaseBackup`.
        "route_backup_control",
        // `prepareRouteDatabase` answers `detailed` calls with a map.
        "route_database_status",
        // `checkRouteDatabase` and `setAsideRouteDatabase`; preparing it checks too.
        "route_database_check",
        // `getStorageReport`: what is free, and the size of the exports.
        "storage_report",
        "capture_blocker",
        "journaled_fix_counts",
        "notification_permission_request",
        "location_settings",
        "device_report",
        // `clearRecordingDays`: the support report's days go with a person.
        "recording_days_clear",
        // `prepareExportFolder`.
        "export_folder",
      ] + (StepCounter.isAvailable ? ["step_count", "step_count_coverage"] : []),
    ]
  }

  private func openAppSettings(result: @escaping FlutterResult) {
    guard let url = URL(string: UIApplication.openSettingsURLString),
      UIApplication.shared.canOpenURL(url)
    else {
      result(false)
      return
    }
    UIApplication.shared.open(url, options: [:]) { opened in
      result(opened)
    }
  }
}

extension FlutterBackgroundLocationPlugin: BackgroundLocationServiceDelegate {
  func backgroundLocationService(
    _ service: BackgroundLocationService,
    didReceiveLocation event: [String: Any]
  ) {
    locationStreamHandler.send(event)
  }

  func backgroundLocationService(
    _ service: BackgroundLocationService,
    didReceiveActivity event: [String: Any]
  ) {
    activityStreamHandler.send(event)
  }

  func backgroundLocationService(
    _ service: BackgroundLocationService,
    didChangeStatus status: [String: Any]
  ) {
    statusStreamHandler.send(status)
  }
}
