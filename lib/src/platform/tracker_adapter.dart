import '../domain/activity_snapshot.dart';
import '../domain/capability_report.dart';
import '../domain/location_sample.dart';
import '../domain/native_tracking_protocol.dart';
import '../domain/permission_state.dart';
import '../domain/route_recording_detail.dart';
import '../domain/step_coverage.dart';
import '../domain/tracker_status.dart';
import '../domain/tracking_config.dart';
import '../domain/tracking_readiness.dart';
import '../domain/tracking_settings.dart';

enum NativeUserActionType { pause, stop }

final class PendingNativeUserAction {
  const PendingNativeUserAction({
    required this.actionId,
    required this.trackId,
    required this.action,
    required this.reason,
    required this.timestamp,
  });

  final String actionId;
  final String trackId;
  final NativeUserActionType action;
  final String reason;
  final DateTime timestamp;

  factory PendingNativeUserAction.fromMap(Map<Object?, Object?> map) {
    final rawTimestamp = map['timestamp'];
    final action = NativeUserActionType.values.firstWhere(
      (candidate) => candidate.name == map['action']?.toString(),
      orElse: () => throw const FormatException(
        'Unknown pending native user action.',
      ),
    );
    return PendingNativeUserAction(
      actionId: map['actionId']! as String,
      trackId: map['trackId']! as String,
      action: action,
      reason: map['reason'] as String? ??
          (action == NativeUserActionType.pause
              ? 'notification_paused'
              : 'notification_stopped'),
      timestamp: rawTimestamp is num
          ? DateTime.fromMillisecondsSinceEpoch(
              rawTimestamp.toInt(),
              isUtc: true,
            )
          : DateTime.parse(rawTimestamp! as String).toUtc(),
    );
  }
}

/// Optional adapter capability for native notification lifecycle actions.
abstract interface class NativeUserActionAdapter {
  Future<PendingNativeUserAction?> pendingUserAction();
  Future<void> acknowledgePendingUserAction(String actionId);
}

/// Optional adapter capability for native method-channel negotiation.
abstract interface class NativeProtocolAdapter {
  Future<NativeTrackingProtocol> protocolInfo();
}

/// Optional adapter capability for opening settings and diagnostics screens.
abstract interface class TrackerSettingsAdapter {
  Future<TrackingSettingsResult> openSettings(
    TrackingSettingsDestination destination,
  );

  Future<BatteryOptimizationState> batteryOptimizationState();
}

/// Optional adapter capability for one-step, visible-gesture permission prompts.
abstract interface class StagedPermissionAdapter {
  Future<TrackingPermissionState> requestPermissionStep({
    required TrackingReadinessAction action,
    required int expectedReadinessRevision,
  });
}

/// A bounded page of durable native location events.
///
/// Native journals can grow while Flutter is detached. This page shape lets the
/// Dart client drain those journals without materializing every pending fix in
/// one platform-channel response.
final class NativePendingLocationPage {
  NativePendingLocationPage({
    required Iterable<LocationSample> events,
    this.nextCursor,
    required this.hasMore,
    required this.encodedBytes,
    required this.remainingCount,
  }) : events = List<LocationSample>.unmodifiable(events);

  /// Events in durable insertion order.
  final List<LocationSample> events;

  /// Opaque cursor for the next page.
  final String? nextCursor;

  /// Whether another page is available after [nextCursor].
  final bool hasMore;

  /// Approximate encoded payload bytes included in this page.
  final int encodedBytes;

  /// Number of events remaining after this page, when the native side can
  /// compute it cheaply.
  final int remainingCount;
}

/// Optional adapter capability for bounded native journal draining.
abstract interface class PagedNativeLocationAdapter {
  Future<NativePendingLocationPage> pendingLocationPage({
    String? cursor,
    int maxRecords = 100,
    int maxEncodedBytes = 256 * 1024,
  });
}

/// Optional adapter capability for redacted native journal diagnostics.
abstract interface class NativeJournalDiagnosticsAdapter {
  Future<Map<String, Object?>> nativeJournalDiagnostic({
    bool performMaintenance = false,
  });
}

/// Optional adapter capability for the native step counter's count-free
/// diagnostics ring (capability `step_counter_diagnostics`), oldest first;
/// empty when the native side keeps none.
abstract interface class StepCounterDiagnosticsAdapter {
  Future<List<StepCounterDiagnostic>> stepCounterDiagnostics();
}

/// Optional adapter capability (`recording_detail_mode`): the detail the
/// native side records, sent with the next `initialize` and kept by it for
/// starts before Dart runs. In [RouteRecordingDetail.clean] it keeps no
/// step-counter diagnostics and replaces raw platform error text with fixed
/// messages; capture is the same in every mode.
abstract interface class NativeRecordingDetailAdapter {
  void applyRecordingDetail(RouteRecordingDetail detail);
}

/// Optional adapter capability (`route_backup_control`): keeps the route
/// database in or out of the phone's backup.
abstract interface class RouteBackupAdapter {
  /// Where to open the database whose usual place is [path].
  ///
  /// Android keeps it in the no-backup folder and moves an existing one there
  /// once; whatever goes wrong, the answer is the place the routes are in.
  Future<String> prepareRouteDatabase({
    required String path,
    required bool includeInBackup,
  });

  /// Marks the files of the open database at [path]. SQLite creates some of
  /// them at every open, so this follows each one.
  Future<void> applyRouteDatabaseBackup({
    required String path,
    required bool includeInBackup,
  });
}

/// Where the phone keeps the route database, and whether that is where the
/// host's backup choice wants it.
final class RouteDatabasePlacement {
  const RouteDatabasePlacement({
    required this.path,
    this.backupProtected = true,
    this.reason,
    this.routesLost = false,
  });

  /// Where to open the database.
  final String path;

  /// Whether the file lies, or is marked, as the backup choice asks.
  final bool backupProtected;

  /// Stable code for why it is not [backupProtected]: `open_elsewhere`,
  /// `log_not_settled`, `rename_failed`, `protected_data_unavailable` or
  /// `mark_failed`.
  final String? reason;

  /// Whether the database that was here is gone and nothing of it could be
  /// kept: Android deleted it at a damaged page, and the copy the phone tried
  /// to write out failed or the app ended first. True until the app has
  /// opened the new one.
  final bool routesLost;
}

/// Optional adapter capability (`route_database_status`): what
/// [RouteBackupAdapter.prepareRouteDatabase] does, and whether it worked.
abstract interface class RouteDatabaseStatusAdapter {
  Future<RouteDatabasePlacement> placeRouteDatabase({
    required String path,
    required bool includeInBackup,
  });
}

/// Optional adapter capability (`route_database_check`): finding damage in the
/// route database before a read stumbles over it.
///
/// `prepareRouteDatabase` checks the database once a day before it is opened,
/// whatever its size. A check that takes longer than the app waits is given
/// up and done again while the app runs.
abstract interface class RouteDatabaseCheckAdapter {
  /// Whether SQLite finds damage in the open database at [path]. It reads the
  /// whole file on a connection of its own, unless that was done within the
  /// last day; the answer is false then.
  Future<bool> isRouteDatabaseDamaged(String path);

  /// Moves the closed, damaged database at [path] aside, as
  /// `prepareRouteDatabase` does; returns whether the place is free.
  Future<bool> setAsideRouteDatabase(String path);

  /// Says that the app closes the database at [path] next
  /// (`route_database_closing`).
  ///
  /// Android's own error handler deletes a database at the first damaged
  /// page a read comes across. The phone keeps the file from
  /// `prepareRouteDatabase` on and writes out what is deleted while the app
  /// uses it, whatever a check finds. A file that goes after this call the
  /// app deleted itself, and it stays deleted unless SQLite finds damage.
  Future<void> routeDatabaseClosing(String path);
}

/// Optional adapter capability (`storage_report`): how many bytes the phone
/// has free, and how many the files in the export folder take up.
abstract interface class StorageReportAdapter {
  /// A part the phone does not know is null. Apple forbids sending the free
  /// space, or anything derived from it, off the phone.
  Future<({int? freeBytes, int? exportBytes})> storageReport({
    required String exportDirectoryName,
  });
}

/// Fixes native code journaled in one capture generation of a route.
final class JournaledFixCount {
  const JournaledFixCount({
    required this.captureGenerationId,
    required this.count,
  });

  final String captureGenerationId;

  /// Every fix ever written to the journal, acknowledged or not.
  final int count;
}

/// Optional adapter capability (`journaled_fix_counts`): how many fixes native
/// code recorded of a route, so that Dart can tell whether each one arrived.
abstract interface class JournaledFixCountAdapter {
  /// One count per capture generation of [trackId]. A missing generation is
  /// unknown, not zero: an older native build or a repaired journal.
  Future<List<JournaledFixCount>> journaledFixCounts(String trackId);
}

/// Optional adapter capability (`device_report`): the device, its system and
/// why the system last ended the app, for support reports. It holds no IDs,
/// coordinates or free text from the system.
abstract interface class DeviceReportAdapter {
  Future<Map<String, Object?>> deviceReport();
}

/// Optional adapter capability (`recording_days_clear`): forgets the days a
/// [DeviceReportAdapter] lists under `recordingDays`. They say when somebody
/// recorded, so they go when that person erases everything.
abstract interface class RecordingDaysAdapter {
  Future<void> clearRecordingDays();
}

/// Optional adapter capability: phones whose recording notification names its
/// Stop button by what it does, "End day" during a multi-day Trip and "Finish"
/// for any other route, unless the app named the button itself.
abstract interface class StopMeaningAdapter {
  /// Whether Stop in the notification of [trackId] ends a day of a Trip.
  ///
  /// Not a call to the phone: it goes along with the next start, resume or
  /// settings of that route.
  void noteStopMeaning(String trackId, {required bool endsDay});
}

/// Optional adapter capability (`processor_hold`): keeps the phone awake for
/// one upload while a route records. Android may let it sleep in between.
abstract interface class ProcessorHoldAdapter {
  /// What to give [releaseProcessor], or null when nothing needs to be held.
  /// The phone ends a hold by itself after 30 seconds.
  Future<int?> holdProcessor();

  Future<void> releaseProcessor(int hold);
}

/// Optional destructive native-journal capability used by confirmed erase.
abstract interface class TrackScopedNativeDataAdapter {
  Future<int> clearNativeTrackData(String trackId);
}

/// A process-local lease bound to one durable tracking session.
final class NativeCommandLease {
  const NativeCommandLease({
    required this.trackId,
    required this.sessionControlToken,
    required this.supported,
    this.engineLeaseToken,
    this.commandRevision = 0,
  });

  final String trackId;
  final String sessionControlToken;
  final bool supported;
  final String? engineLeaseToken;
  final int commandRevision;
}

/// Optional adapter capability that fences lifecycle commands across engines.
///
/// The tokens coordinate package instances only; they are not authorization
/// credentials and do not replace host-side user authentication.
abstract interface class CommandLeaseTrackerAdapter {
  Future<NativeCommandLease> acquireCommandLease({
    required String trackId,
    required String sessionControlToken,
  });

  Future<void> releaseCommandLease({required String trackId});
}

abstract interface class TrackerAdapter {
  Stream<LocationSample> get locationStream;
  Stream<ActivitySnapshot> get activityStream;
  Stream<TrackerStatus> get statusStream;

  Future<void> initialize();
  Future<TrackingCapabilityReport> capabilities();
  Future<TrackingPermissionState> permissions({bool request = false});
  Future<void> start({required String trackId, required TrackingConfig config});
  Future<void> pause({required String trackId});
  Future<void> resume(
      {required String trackId, required TrackingConfig config});
  Future<void> stop({required String trackId, required String reason});
  Future<void> updateConfig({
    required String trackId,
    required TrackingConfig config,
  });
  Future<bool> isRunning();
  Future<TrackerStatus> runtimeState();
  Future<LocationSample?> lastLocation();
  Future<List<LocationSample>> pendingLocations();
  Future<void> acknowledgeLocations(Iterable<String> eventIds);
  Future<bool> openAppSettings();
  Future<void> dispose();
}
