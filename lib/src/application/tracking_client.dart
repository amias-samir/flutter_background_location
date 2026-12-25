import 'dart:async';
import 'dart:collection';
import 'dart:io' show File;
import 'dart:math' as math;

import 'package:flutter/foundation.dart' show kDebugMode;
import 'package:flutter/widgets.dart';
import 'package:path/path.dart' as path_util;
import 'package:sqflite/sqflite.dart';
import 'package:uuid/uuid.dart';

import '../domain/activity_snapshot.dart';
import '../domain/capability_report.dart';
import '../domain/derived_geometry.dart';
import '../domain/export_models.dart';
import '../domain/fix_quality.dart';
import '../domain/location_sample.dart';
import '../domain/motion_policy.dart';
import '../domain/native_tracking_protocol.dart';
import '../domain/permission_state.dart';
import '../domain/route_geometry.dart';
import '../domain/route_recording_detail.dart';
import '../domain/step_coverage.dart';
import '../domain/stop_site.dart';
import '../domain/track.dart';
import '../domain/track_stop.dart';
import '../domain/track_point.dart';
import '../domain/track_query.dart';
import '../domain/trip.dart';
import '../domain/trip_query.dart';
import '../domain/track_geodesy.dart';
import '../domain/route_summary.dart';
import '../domain/tracker_status.dart';
import '../domain/tracking_config.dart';
import '../domain/tracking_configuration_epoch.dart';
import '../domain/tracking_continuity.dart';
import '../domain/tracking_error.dart';
import '../domain/tracking_health.dart';
import '../domain/tracking_privacy.dart';
import '../domain/tracking_readiness.dart';
import '../domain/tracking_quality.dart';
import '../domain/tracking_session_snapshot.dart';
import '../domain/tracking_settings.dart';
import '../domain/tracking_start.dart';
import '../export/track_export_service.dart';
import 'route_detail_service.dart';
import 'route_map_service.dart';
import '../domain/route_map.dart';
import '../storage/route_map_repository.dart';
import '../export/track_export_v2_service.dart';
import '../export/trip_export_service.dart';
import '../platform/native_tracker_adapter.dart';
import '../platform/tracker_adapter.dart';
import 'point_ingest.dart';
import '../storage/sqlite_track_repository.dart';
import '../storage/track_repository.dart';
import '../storage/trip_repository.dart';
import '../upload/track_uploader.dart';
import '../upload/tracking_batch_uploader.dart';
import 'continuity_gap_detector.dart';
import 'motion_gate.dart';
import 'route_decision_engine.dart';
import 'derived_geometry_service.dart';
import 'route_geometry_assembler.dart';
import 'tracking_privacy_service.dart';
import 'upload_threshold.dart';

/// Low-level route tracking contract implemented by [TrackingClient].
///
/// Most host apps should depend on the owner-scoped [TrackingController]
/// returned by [TrackingClient.open] instead. This interface exists for
/// compatibility and for integrations that need direct access to the classic
/// status, activity, point, lifecycle, storage, and export methods.
abstract interface class Tracking {
  Stream<TrackerStatus> get statusStream;
  Stream<ActivitySnapshot> get activityStream;
  Stream<TrackPoint> get pointStream;
  Stream<Track?> watchCurrentTrack();

  Future<void> initialize();
  Future<TrackingCapabilityReport> capabilities();
  Future<TrackingPermissionState> permissions({bool request = false});
  Future<String> startTrack({
    required String userId,
    required String organizationId,
    String? routeId,
    String? requestedTrackId,
    TrackingConfig? config,
  });
  Future<void> pauseTrack({
    String? trackId,
    String reason = 'user_paused',
    String? operationId,
  });
  Future<void> resumeTrack(String trackId);
  Future<void> completeTrack({
    String? trackId,
    String reason = 'user_completed',
    String? operationId,
  });
  Future<TrackExportResult> exportTrack({
    required String trackId,
    required TrackExportFormat format,
    TrackExportOptions options = const TrackExportOptions(),
    String? fileName,
  });
  Future<void> deleteTrack(String trackId);
  Future<TrackBundle> loadTrackBundle(String trackId);
}

/// Policy used when a controller is rebound to a different [TrackingOwner].
enum OwnerSwitchPolicy {
  /// Refuse the switch when the current owner still has resumable local state.
  rejectIfResumable,

  /// Pause and preserve the current owner's route before switching.
  pauseAndPreserveCurrent,
}

/// Result returned after a successful owner switch.
final class OwnerSwitchResult {
  const OwnerSwitchResult({required this.previous, required this.current});

  /// Owner that controlled the local tracking state before the switch.
  final TrackingOwner previous;

  /// Owner that controls the local tracking state after the switch.
  final TrackingOwner current;
}

/// Track plus status snapshot returned by pause and complete operations.
final class TrackLifecycleResult {
  const TrackLifecycleResult({required this.track, required this.status});

  /// Track affected by the lifecycle operation.
  final Track track;

  /// Status after the lifecycle operation completed.
  final TrackerStatus status;
}

/// Type of route-history mutation emitted by [TrackHistoryEvent].
enum TrackHistoryChangeKind {
  /// A route was inserted.
  created,

  /// A route's summary or lifecycle state changed.
  updated,

  /// A route was deleted.
  deleted,
}

/// Lightweight notification that route history should be refreshed.
final class TrackHistoryEvent {
  const TrackHistoryEvent({required this.kind, this.trackId});

  /// Kind of history mutation.
  final TrackHistoryChangeKind kind;

  /// Affected track ID when the mutation is tied to one route.
  final String? trackId;
}

/// Owner-bound facade for normal app integrations.
///
/// Create one controller for the signed-in owner with [TrackingClient.open],
/// listen to [sessionStream], and drive all lifecycle controls from
/// [TrackingSessionSnapshot.allowedActions]. The controller restores durable
/// local state during initialization, keeps route history scoped to
/// [currentOwner], and serializes lifecycle commands.
abstract interface class TrackingController implements Tracking {
  bool get isInitialized;
  TrackingOwner get currentOwner;
  TrackerStatus get currentStatus;
  ActivitySnapshot get currentActivity;
  TrackingSessionSnapshot get currentSession;
  Stream<TrackingSessionSnapshot> get sessionStream;
  Stream<TrackHistoryEvent> get trackHistoryEvents;
  bool get supportsPagedHistory;

  Future<TrackingReadiness> checkReadiness();
  Future<TrackingReadiness> requestNextPermission();
  Future<TrackingReadiness> acknowledgeReadinessEducation(String issueCode);
  Future<OwnerSwitchResult> switchOwner(
    TrackingOwner next, {
    OwnerSwitchPolicy policy = OwnerSwitchPolicy.rejectIfResumable,
  });
  Future<TrackStartResult> startNewTrack(TrackStartRequest request);
  Future<TrackStartResult> startOrRecoverTrack(TrackStartRequest request);
  Future<TrackStartResult> resumeCurrentTrack();
  Future<TrackLifecycleResult> pauseCurrentTrack({String reason});
  Future<TrackLifecycleResult> completeCurrentTrack({String reason});
  Future<TrackingSettingsResult> openSettings(
    TrackingSettingsDestination destination,
  );
  Future<OwnerConflictResolutionResult> resolveOwnerConflict(
    OwnerConflictResolutionRequest request,
  );
  Future<Track?> getTrack(String trackId);
  Future<TrackPage> listTrackPage(TrackQuery query);
  Future<void> dispose();
}

/// Additive multi-day Trip lifecycle API.
///
/// Use this through [TrackingTripController], returned by
/// [TrackingClient.openWithTrips], when one journey may span multiple days.
/// Each day is stored as an immutable Track leg while the user sees one stable
/// Trip that can be mapped, exported, continued, completed, or deleted.
abstract interface class MultiDayTripController {
  Future<TripStartResult> startTrip(TripStartRequest request);

  Future<TripLifecycleResult> endCurrentDay({
    String reason = 'day_completed',
    String? operationId,
  });

  Future<TripContinueResult> continueTrip(
    String tripId, {
    TrackingConfig? config,
    String? operationId,
    bool confirmCompletedTripContinuation = false,
  });

  Future<TripLifecycleResult> completeTrip(
    String tripId, {
    String reason = 'trip_completed',
    String? operationId,
  });

  Future<Trip?> getTrip(String tripId);
  Future<TripPage> listTripPage(TripQuery query);
  Future<TripBundle> loadTripBundle(String tripId);
  Future<RouteGeometryReport> assembleTripRouteGeometry(
    String tripId, {
    RouteGeometryContinuity? continuity,
  });
  Future<TripExportResult> exportTrip({
    required String tripId,
    required TrackExportFormat format,
    TrackExportOptions options = const TrackExportOptions(),
    String? fileName,
    MultiDayRoutePresentation? routePresentationOverride,
  });
  Future<void> deleteTrip(String tripId);
}

/// Combined Track and multi-day Trip controller.
///
/// This is the recommended controller for apps that expose End day / Continue
/// trip flows or need combined Trip export.
abstract interface class TrackingTripController
    implements TrackingController, MultiDayTripController {}

/// Coordinate-free quality diagnostics for recorded routes.
///
/// Summaries report accepted/rejected counts, visible gaps, lifecycle
/// boundaries, freshness, and uncertainty percentiles without returning raw
/// coordinates.
abstract interface class TrackingQualityController {
  Future<TrackingQualitySummary> trackQualitySummary(String trackId);
  Future<TrackingQualitySummary> tripQualitySummary(String tripId);
}

/// Default implementation and factory for route tracking controllers.
///
/// Prefer [open] or [openWithTrips] in application code. The public
/// constructor remains available for custom test wiring and advanced
/// integrations.
class TrackingClient implements Tracking, StepCounterDiagnosticsController {
  static Future<TrackingController> open({
    required TrackingOwner owner,
    TrackingConfiguration configuration = const TrackingConfiguration(),
    TrackerAdapter? trackerAdapter,
    TrackRepository? repository,
    ExportFileWriter? exportFileWriter,
    TrackUploader? uploader,
    DateTime Function()? clock,
  }) async {
    final client = TrackingClient(
      configuration: configuration,
      trackerAdapter: trackerAdapter,
      repository: repository,
      exportFileWriter: exportFileWriter,
      uploader: uploader,
      clock: clock,
      uploadOwner: owner,
    );
    try {
      await client.initialize();
      await client.checkReadiness();
      await client.healthSnapshot();
      await client._publishSessionSnapshot();
      return _OwnerBoundTrackingController(client, owner)..scheduleBackfill();
    } on Object {
      try {
        await client.dispose();
      } on Object {
        // Preserve the initialization failure; partial cleanup is best effort.
      }
      rethrow;
    }
  }

  /// Opens the same owner-bound tracking client with the additive multi-day
  /// Trip API exposed in its static type.
  static Future<TrackingTripController> openWithTrips({
    required TrackingOwner owner,
    TrackingConfiguration configuration = const TrackingConfiguration(),
    TrackerAdapter? trackerAdapter,
    TrackRepository? repository,
    ExportFileWriter? exportFileWriter,
    TrackUploader? uploader,
    DateTime Function()? clock,
  }) async =>
      (await open(
        owner: owner,
        configuration: configuration,
        trackerAdapter: trackerAdapter,
        repository: repository,
        exportFileWriter: exportFileWriter,
        uploader: uploader,
        clock: clock,
      )) as TrackingTripController;

  TrackingClient({
    this.configuration = const TrackingConfiguration(),
    TrackerAdapter? trackerAdapter,
    TrackRepository? repository,
    ExportFileWriter? exportFileWriter,
    TrackUploader? uploader,
    DateTime Function()? clock,
    TrackingOwner? uploadOwner,
  })  : _tracker = trackerAdapter ?? NativeTrackerAdapter(),
        _repository = repository,
        _exportFileWriter = exportFileWriter,
        _uploader = uploader,
        _uploadOwner = uploadOwner,
        _clock = clock ?? _utcNow,
        recordingDetail = resolveRecordingDetail(configuration.recordingDetail);

  /// The mode [requested] records in: [RouteRecordingDetail.automatic] is
  /// [RouteRecordingDetail.full] in debug builds ([debugBuild]) and
  /// [RouteRecordingDetail.clean] in profile and release builds.
  static RouteRecordingDetail resolveRecordingDetail(
    RouteRecordingDetail requested, {
    bool debugBuild = kDebugMode,
  }) =>
      switch (requested) {
        RouteRecordingDetail.clean => RouteRecordingDetail.clean,
        RouteRecordingDetail.full => RouteRecordingDetail.full,
        _ =>
          debugBuild ? RouteRecordingDetail.full : RouteRecordingDetail.clean,
      };

  final TrackingConfiguration configuration;

  /// Detail this client records, [configuration]'s
  /// [TrackingConfiguration.recordingDetail] resolved for this build:
  /// [RouteRecordingDetail.full] or [RouteRecordingDetail.clean]. Routes it
  /// starts are stamped with it.
  final RouteRecordingDetail recordingDetail;

  /// Whether diagnostics are recorded and offered: health events, native
  /// step-counter diagnostics, raw native error text and diagnostic export
  /// properties. True only in [RouteRecordingDetail.full]; apps can show
  /// their debug views on the same switch.
  bool get recordsDiagnostics => recordingDetail == RouteRecordingDetail.full;

  final TrackerAdapter _tracker;
  TrackRepository? _repository;

  /// Whether this client opened the package's own database.
  bool _ownsRepository = false;
  ExportFileWriter? _exportFileWriter;
  final TrackUploader? _uploader;
  TrackingOwner? _uploadOwner;
  final DateTime Function() _clock;

  final StreamController<TrackerStatus> _statusController =
      StreamController<TrackerStatus>.broadcast();
  final StreamController<ActivitySnapshot> _activityController =
      StreamController<ActivitySnapshot>.broadcast();
  final StreamController<TrackPoint> _pointController =
      StreamController<TrackPoint>.broadcast();
  final StreamController<TrackingSessionSnapshot> _sessionController =
      StreamController<TrackingSessionSnapshot>.broadcast();
  final StreamController<TrackingHealthSnapshot> _healthController =
      StreamController<TrackingHealthSnapshot>.broadcast();

  StreamSubscription<LocationSample>? _locationSubscription;
  StreamSubscription<ActivitySnapshot>? _activitySubscription;
  StreamSubscription<TrackerStatus>? _nativeStatusSubscription;
  StreamSubscription<Track?>? _currentTrackSubscription;

  /// The current track the repository last emitted (FLT-05). Session
  /// snapshots after a fix, an activity reading or a status use it instead
  /// of querying the current track again.
  (Track?,)? _knownCurrentTrack;
  TrackExportService? _exportService;
  TrackingBatchUploader? _batchUploader;
  TrackingCapabilityReport? _capabilityReport;

  /// Whether native fixes journal the profile switches since the previous
  /// fix (capability `journaled_decision_inputs`); their health events are
  /// then rebuilt from the fixes instead of from status.
  bool _journaledDecisionInputs = false;
  ActivitySnapshot _latestActivity = const ActivitySnapshot.unknown();
  MotionGate? _motionGate;

  // Stop hold (quality policies 2 and 3): activity readings waiting to be
  // merged into the fix timeline in evidence order, the current run of fixes
  // outside the hold radius, and the gate and route whose state was last
  // restored. Quality policy 3 adds the current stop, the confined run of
  // accepted fixes that can become a dwell, and the latest moving evidence.
  final List<ActivitySnapshot> _pendingStopReadings = <ActivitySnapshot>[];
  _StopOutsideRun? _stopOutsideRun;
  MotionGate? _stopStateGate;
  String? _stopStateTrackId;
  _ActiveStopSite? _stopSite;
  DateTime? _lastMovingEvidenceAt;
  bool _stopActivitySourceFailed = false;

  // Whether this route has had any activity reading, and the newest Core
  // Motion reading: iOS reports activity changes only, so its state lasts
  // until the next change. Android's periodic readings carry the ongoing
  // state, so its transitions count only while recent.
  bool _stopActivityEvidenceSeen = false;
  ActivitySnapshot? _latestChangeOnlyReading;

  // Without activity evidence, a stay is recognised only from the configured
  // confined accepted fixes, as before quiet fixes could be told apart.
  final DwellRun _dwellRun = DwellRun();
  String? _dwellRunSegmentId;

  // Evidence class of the fix being processed, from its stop context.
  _FixEvidence _currentFixEvidence = _FixEvidence.unknown;

  // A stop record a fail-open left open, closed with the next fix.
  bool _pendingStopRecordClose = false;

  // Quality policy 5: one decision engine for the route's current segment.
  RouteDecisionEngine? _decisionEngine;
  String? _decisionEngineTrackId;
  String? _decisionEngineSegmentId;
  String? _decisionEngineEpochId;
  DateTime? _decisionEngineSegmentStartedAt;

  // Native sampling profile last reported for a route, for health events.
  String? _nativeSamplingProfileTrackId;
  SamplingProfile? _nativeSamplingProfile;
  TrackerStatus _currentStatus = const TrackerStatus(
    lifecycle: TrackerLifecycle.idle,
  );
  Future<void> _pointTail = Future<void>.value();
  Future<void> _commandTail = Future<void>.value();
  Future<void>? _initializing;
  Future<void>? _nativeUserActionRecovery;
  Timer? _batchUploadTimer;
  Timer? _uploadRecoveryTimer;
  Timer? _firstFixTimer;
  Timer? _healthWatchdogTimer;
  String? _batchUploadTrackId;
  bool _initialized = false;
  bool _disposed = false;
  bool _acceptingLocations = false;
  int _readinessRevision = 0;
  int _sessionRevision = 0;
  final List<LocationSample> _initializationLocations = <LocationSample>[];
  final Set<String> _acknowledgedReadinessEducation = <String>{};
  TrackingReadiness? _latestReadiness;
  AppLifecycleListener? _appLifecycle;
  TrackingSessionSnapshot? _currentSession;
  TrackingHealthSnapshot? _currentHealth;
  TrackPoint? _latestPoint;

  /// Epoch whose recorded policy versions evaluate the active track's fixes.
  TrackingConfigurationEpoch? _policyEpoch;

  /// Committed native event IDs whose acknowledgement failed, oldest first.
  ///
  /// The fixes are already durable: the native journal keeps them until an
  /// acknowledgement lands, and replay deduplicates committed events. They
  /// are retried with the next commit instead of failing the route.
  final LinkedHashSet<String> _deferredAcknowledgements =
      LinkedHashSet<String>();
  static const _maximumDeferredAcknowledgements = 2000;

  /// Longest wait for a native acknowledgement. A platform call that never
  /// answers would otherwise hold `_pointTail`, and pause or complete with it;
  /// the IDs are retried with the next commit like any failed acknowledgement.
  static const _acknowledgementTimeout = Duration(seconds: 10);

  /// Activity readings buffered for the stop hold until the fixes they
  /// precede are evaluated. Live readings wait only while a backlog of older
  /// fixes is replayed; past this bound, about five hours of five-second
  /// readings, the oldest reading is applied immediately.
  static const _maximumPendingStopReadings = 4096;
  TrackingFixState _fixState = TrackingFixState.idle;
  DateTime? _lastNativeFixAt;
  DateTime? _lastJournaledAt;
  DateTime? _lastCommittedAt;
  DateTime? _lastAcceptedAt;

  static DateTime _utcNow() => DateTime.now().toUtc();

  TrackRepository get _store {
    final value = _repository;
    if (value == null) throw StateError('Call initialize() first.');
    return value;
  }

  TrackExportService get _exports {
    final value = _exportService;
    if (value == null) throw StateError('Call initialize() first.');
    return value;
  }

  TrackerStatus get currentStatus => _currentStatus;
  ActivitySnapshot get currentActivity => _latestActivity.evaluatedAt(
        _clock(),
        _motionGate?.config.activityFreshnessThreshold ??
            const Duration(seconds: 45),
      );
  TrackingSessionSnapshot? get currentSession => _currentSession;
  TrackingHealthSnapshot? get currentHealth => _currentHealth;
  bool get isInitialized => _initialized;

  Stream<TrackingHealthSnapshot> get healthStream =>
      Stream<TrackingHealthSnapshot>.multi(
        (controller) {
          final subscription = _healthController.stream.listen(
            controller.add,
            onError: controller.addError,
            onDone: controller.close,
          );
          final current = _currentHealth;
          if (current != null) controller.add(current);
          controller.onCancel = subscription.cancel;
        },
        isBroadcast: true,
      );

  @override
  Stream<TrackerStatus> get statusStream => Stream<TrackerStatus>.multi(
        (controller) {
          final subscription = _statusController.stream.listen(
            controller.add,
            onError: controller.addError,
            onDone: controller.close,
          );
          controller.add(_currentStatus);
          controller.onCancel = () {
            unawaited(subscription.cancel());
          };
        },
        isBroadcast: true,
      );

  @override
  Stream<ActivitySnapshot> get activityStream => _activityController.stream;

  @override
  Stream<TrackPoint> get pointStream => _pointController.stream;

  Stream<TrackingSessionSnapshot> get sessionStream =>
      Stream<TrackingSessionSnapshot>.multi(
        (controller) {
          final subscription = _sessionController.stream.listen(
            controller.add,
            onError: controller.addError,
            onDone: controller.close,
          );
          final snapshot = _currentSession;
          if (snapshot != null) controller.add(snapshot);
          controller.onCancel = () {
            unawaited(subscription.cancel());
          };
        },
        isBroadcast: true,
      );

  @override
  Stream<Track?> watchCurrentTrack() => _store.currentTrackStream;

  @override
  Future<void> initialize() {
    configuration.validate();
    if (_initialized) return Future<void>.value();
    return _initializing ??= _initialize();
  }

  Future<void> _initialize() async {
    _ensureNotDisposed();
    WidgetsFlutterBinding.ensureInitialized();
    if (_repository == null) {
      _ownsRepository = true;
      _repository = SqliteTrackRepository(path: await _routeDatabasePath());
    }
    final store = _store;
    if (store is RecordingDetailRepository) {
      (store as RecordingDetailRepository)
        ..newRouteRecordingDetail = recordingDetail
        ..recordsDiagnosticHealthEvents = recordsDiagnostics;
    }
    await _store.initialize();
    await _applyRouteBackup(store);
    // The repository emits the current track after every change, so the
    // snapshot can use it instead of querying it again.
    _currentTrackSubscription = _store.currentTrackStream.listen((track) {
      // The package repository emits after every change it makes, so its
      // latest value is what a query would return; a host repository may
      // emit less often and is queried as before.
      if (_store is SqliteTrackRepository) _knownCurrentTrack = (track,);
      unawaited(_publishSessionSnapshot(knownTrack: (track,)));
    });
    _exportFileWriter ??= PublicDownloadsExportWriter(
      directoryName: configuration.exportDirectoryName,
    );
    _exportService = TrackExportService(
      repository: _store,
      fileWriter: _exportFileWriter!,
    );
    _batchUploader = _createBatchUploader();
    _appLifecycle = AppLifecycleListener(onResume: _refreshReadiness);

    _locationSubscription = _tracker.locationStream.listen(
      _enqueueLocation,
      onError: (Object error, StackTrace stackTrace) {
        _emitStatus(
          TrackerStatus(
            lifecycle: TrackerLifecycle.failed,
            trackId: _currentStatus.trackId,
            message: 'Location stream failed (${error.runtimeType}).',
          ),
        );
      },
    );
    _activitySubscription = _tracker.activityStream.listen(
      _handleActivity,
      onError: (Object error, StackTrace stackTrace) {
        _stopActivitySourceFailed = true;
        unawaited(
          _safeHealthEvent(
            trackId: _currentStatus.trackId,
            type: 'activity_stream_failed',
            details: <String, Object?>{'error': error.toString()},
          ),
        );
      },
    );
    _nativeStatusSubscription = _tracker.statusStream.listen(
      _handleNativeStatus,
      onError: (Object error, StackTrace stackTrace) {
        _emitStatus(
          TrackerStatus(
            lifecycle: TrackerLifecycle.failed,
            trackId: _currentStatus.trackId,
            message: 'Native tracker failed (${error.runtimeType}).',
          ),
        );
      },
    );

    final nativeTracker = _tracker as Object;
    if (nativeTracker is NativeRecordingDetailAdapter) {
      nativeTracker.applyRecordingDetail(recordingDetail);
    }
    await _tracker.initialize();
    _capabilityReport = await _tracker.capabilities();
    final tracker = _tracker as Object;
    if (tracker is NativeProtocolAdapter) {
      try {
        _journaledDecisionInputs = (await tracker.protocolInfo()).supports(
          NativeTrackingCapabilities.journaledDecisionInputs,
        );
      } on Object {
        _journaledDecisionInputs = false;
      }
    }
    await _recoverPendingNativeUserAction();
    await _recoverPendingLifecycleCommand();
    await _recoverPendingConfigurationUpdates();
    await _recoverPendingTripOperations();
    await _reconcile();
    await _drainPendingNativeLocations();
    await _drainPendingNativeLocations();
    _initialized = true;
    _acceptingLocations = _currentStatus.lifecycle == TrackerLifecycle.tracking;
    await _publishSessionSnapshot();
    _startUploadRecoveryLoop();
    unawaited(_triggerAllUploads());
  }

  /// Where the route database is, after moving it out of the phone's backup
  /// or back in when the host's choice differs from where it lies.
  Future<String> _routeDatabasePath() async {
    final path =
        path_util.join(await getDatabasesPath(), configuration.databaseName);
    final tracker = _tracker as Object;
    if (tracker is! RouteBackupAdapter) return path;
    try {
      return await tracker.prepareRouteDatabase(
        path: path,
        includeInBackup: configuration.includeRoutesInBackup,
      );
    } on Object {
      return path;
    }
  }

  /// Whether native code set a damaged route database aside in the last 30
  /// days; the copy lies beside the new one.
  Future<bool> _replacedDamagedDatabase() async {
    final store = _store;
    return store is SqliteTrackRepository &&
        await File('${store.path}.damaged').exists();
  }

  Future<void> _applyRouteBackup(TrackRepository store) async {
    final tracker = _tracker as Object;
    // A repository the host made is the host's to back up.
    if (!_ownsRepository ||
        store is! SqliteTrackRepository ||
        tracker is! RouteBackupAdapter) {
      return;
    }
    try {
      await tracker.applyRouteDatabaseBackup(
        path: store.path,
        includeInBackup: configuration.includeRoutesInBackup,
      );
    } on Object catch (error) {
      // Recording matters more; the next open tries again.
      await _safeHealthEvent(
        type: 'route_backup_choice_not_applied',
        details: <String, Object?>{'errorType': error.runtimeType.toString()},
      );
    }
  }

  TrackingBatchUploader? _createBatchUploader() {
    final uploader = _uploader;
    if (uploader == null) return null;
    return TrackingBatchUploader(
      repository: _store,
      uploader: uploader,
      maximumPointCount: configuration.maximumUploadBatchPointCount,
      maximumEncodedBytes: configuration.maximumUploadBatchBytes,
      leaseDuration: configuration.uploadLeaseDuration,
      initialBackoff: configuration.uploadInitialBackoff,
      maximumBackoff: configuration.uploadMaximumBackoff,
      clock: _clock,
      owner: _uploadOwner,
    );
  }

  /// Uploads [owner]'s routes from now on. The previous owner's unsent work
  /// stays in the outbox until that owner returns; a request already on its
  /// way finishes, but no further one starts.
  void _bindOwner(TrackingOwner owner) {
    _uploadOwner = owner;
    final previous = _batchUploader;
    if (previous == null) return;
    unawaited(previous.dispose());
    _batchUploader = _createBatchUploader();
    _startUploadRecoveryLoop();
    unawaited(_triggerAllUploads());
  }

  Future<void> _reconcile() async {
    final active = await _store.findActiveTrack();
    final paused = await _store.findLatestPausedTrack();
    final nativeRunning = await _tracker.isRunning();
    if (active == null && nativeRunning) {
      final state = await _tracker.runtimeState();
      final orphanId = state.trackId;
      if (orphanId != null) {
        final orphan = await _store.getTrack(orphanId);
        if (orphan != null && _canAdopt(orphan)) {
          await _adoptRunningTrack(orphan);
          return;
        }
        await _tracker.stop(trackId: orphanId, reason: 'orphan_native_session');
      }
      _emitStatus(
        const TrackerStatus(
          lifecycle: TrackerLifecycle.interrupted,
          message: 'Stopped an orphan native tracking session.',
        ),
      );
      return;
    }
    if (active != null && nativeRunning) {
      final nativeState = await _tracker.runtimeState();
      final nativeTrackId = nativeState.trackId;
      if (nativeTrackId != null && nativeTrackId != active.id) {
        await _tracker.stop(
          trackId: nativeTrackId,
          reason: 'native_database_track_mismatch',
        );
        await _waitUntilNativeStopped();
        await _store.interruptTrack(
          active.id,
          reason: 'native_database_track_mismatch',
        );
        _emitStatus(
          TrackerStatus(
            lifecycle: TrackerLifecycle.interrupted,
            trackId: active.id,
            message: 'Native and stored track identifiers did not match.',
          ),
        );
        return;
      }
      if (active.status == TrackStatus.starting) {
        await _store.markTrackActive(active.id);
      }
      _motionGate = MotionGate(active.config);
      _scheduleBatchUploads(active.id, active.config);
      _emitStatus(
        TrackerStatus(
          lifecycle: TrackerLifecycle.tracking,
          trackId: active.id,
          lastPointAt: active.lastPointAt,
        ),
      );
      return;
    }
    if (active != null && !nativeRunning) {
      // Persist fixes captured before the native runner stopped while the old
      // segment is still active. Closing it first would either lose those
      // durable events or incorrectly attach them to a later resumed segment.
      if (active.status == TrackStatus.starting) {
        await _store.markTrackActive(active.id);
      }
      await _drainPendingNativeLocations(trackId: active.id);
      await _recordFinalSteps(active.id);
      await _store.interruptTrack(
        active.id,
        reason: 'active_track_without_native_runner',
      );
      _emitStatus(
        TrackerStatus(
          lifecycle: TrackerLifecycle.interrupted,
          trackId: active.id,
          lastPointAt: active.lastPointAt,
          message: 'Tracking was interrupted and requires an explicit resume.',
        ),
      );
      return;
    }
    if (paused != null) {
      _emitStatus(
        TrackerStatus(
          lifecycle: paused.status == TrackStatus.paused
              ? TrackerLifecycle.paused
              : TrackerLifecycle.interrupted,
          trackId: paused.id,
          lastPointAt: paused.lastPointAt,
        ),
      );
    } else {
      _emitStatus(const TrackerStatus(lifecycle: TrackerLifecycle.idle));
    }
  }

  /// Whether a route the phone is recording by itself, for example after the
  /// system restarted the service once Dart had closed the route, is this
  /// client's own interrupted route. Another owner's route is stopped
  /// instead; it stays resumable for that owner.
  bool _canAdopt(Track track) {
    final owner = _uploadOwner;
    return track.status == TrackStatus.interrupted &&
        (owner == null || owner.owns(track));
  }

  /// Continues [track] in a new segment, as a resume does, without touching
  /// the native capture that is already running for it.
  Future<void> _adoptRunningTrack(Track track) async {
    final prepared = await _store.prepareResume(track.id);
    await _store.markTrackActive(track.id);
    _motionGate = MotionGate(prepared.config);
    _scheduleBatchUploads(track.id, prepared.config);
    await _safeHealthEvent(
      trackId: track.id,
      type: 'native_session_adopted',
      details: const <String, Object?>{},
    );
    _emitStatus(
      TrackerStatus(
        lifecycle: TrackerLifecycle.tracking,
        trackId: track.id,
        lastPointAt: track.lastPointAt,
      ),
    );
  }

  @override
  Future<TrackingCapabilityReport> capabilities() async {
    await initialize();
    return _capabilityReport ?? await _tracker.capabilities();
  }

  @override
  Future<TrackingPermissionState> permissions({bool request = false}) async {
    await initialize();
    return _tracker.permissions(request: request);
  }

  Future<TrackingReadiness> checkReadiness() async {
    await initialize();
    final permission = await _tracker.permissions();
    final capability = _capabilityReport ?? await _tracker.capabilities();
    final readiness = _readinessFrom(permission, capability);
    unawaited(_publishSessionSnapshot());
    return readiness;
  }

  /// The user may come back from system settings: nothing tells the app what
  /// changed there.
  void _refreshReadiness() {
    if (!_initialized || _disposed) return;
    unawaited(checkReadiness().then<void>((_) {}, onError: (Object _) {}));
  }

  Future<TrackingReadiness> acknowledgeReadinessEducation(
    String issueCode,
  ) async {
    final readiness = await checkReadiness();
    final issueMatches = readiness.issues.any(
      (issue) =>
          issue.code == issueCode &&
          issue.action == TrackingReadinessAction.explainBackgroundLocation,
    );
    if (!issueMatches) {
      throw TrackingNotReadyException(
        code: 'education_issue_stale',
        message: 'The readiness education issue is no longer current.',
      );
    }
    _acknowledgedReadinessEducation.add(issueCode);
    return checkReadiness();
  }

  Future<TrackingReadiness> requestNextPermission() async {
    final readiness = await checkReadiness();
    final action = readiness.nextAction;
    if (!_isPermissionRequestAction(action)) return readiness;
    if (_tracker is! StagedPermissionAdapter) {
      throw const TrackingNativeException(
        code: 'capability_unsupported',
        message: 'This tracker adapter does not support staged permissions.',
      );
    }
    try {
      final stagedAdapter = _tracker as StagedPermissionAdapter;
      final permission = await stagedAdapter.requestPermissionStep(
        action: action,
        expectedReadinessRevision: readiness.revision,
      );
      final capability = _capabilityReport ?? await _tracker.capabilities();
      final updated = _readinessFrom(permission, capability);
      unawaited(_publishSessionSnapshot());
      return updated;
    } on TrackingPermissionStepException {
      rethrow;
    } on TrackingException {
      rethrow;
    } catch (error) {
      throw TrackingPermissionStepException(
        code: 'permission_request_failed',
        message: 'The native permission request failed.',
        permissionMayHaveChanged: true,
        cause: error,
      );
    }
  }

  TrackingReadiness _readinessFrom(
    TrackingPermissionState permission,
    TrackingCapabilityReport capability,
  ) {
    final issues = <TrackingReadinessIssue>[];
    void add(
      String code,
      TrackingReadinessAction action, {
      required bool blocking,
      String? message,
    }) {
      issues.add(
        TrackingReadinessIssue(
          code: code,
          action: action,
          blocking: blocking,
          message: message,
        ),
      );
    }

    if (!capability.backgroundTracking) {
      add(
        'background_tracking_unsupported',
        TrackingReadinessAction.unsupported,
        blocking: true,
      );
    } else if (!permission.locationServiceEnabled) {
      add(
        'location_services_disabled',
        TrackingReadinessAction.enableLocationServices,
        blocking: true,
        message: permission.message,
      );
    } else if (permission.location == LocationPermissionLevel.deniedForever ||
        (permission.requiresSettings &&
            permission.location == LocationPermissionLevel.denied)) {
      add(
        'location_permission_requires_settings',
        TrackingReadinessAction.openAppSettings,
        blocking: true,
        message: permission.message,
      );
    } else if (permission.location == LocationPermissionLevel.denied ||
        permission.location == LocationPermissionLevel.unknown) {
      add(
        'foreground_location_required',
        TrackingReadinessAction.requestForegroundLocation,
        blocking: true,
        message: permission.message,
      );
    } else if (permission.location == LocationPermissionLevel.whileInUse) {
      const educationCode = 'background_location_explanation_required';
      if (!_acknowledgedReadinessEducation.contains(educationCode)) {
        add(
          educationCode,
          TrackingReadinessAction.explainBackgroundLocation,
          blocking: true,
          message: permission.message,
        );
      } else if (permission.canRequestBackground) {
        add(
          'background_location_required',
          TrackingReadinessAction.requestBackgroundLocation,
          blocking: true,
          message: permission.message,
        );
      } else {
        add(
          'background_location_requires_settings',
          TrackingReadinessAction.openAppSettings,
          blocking: true,
          message: permission.message,
        );
      }
    } else if (!permission.preciseLocation) {
      add(
        'precise_location_required',
        TrackingReadinessAction.enablePreciseLocation,
        blocking: true,
        message: permission.message,
      );
    } else if (!permission.notificationGranted) {
      add(
        permission.notificationRequiresSettings
            ? 'notification_permission_requires_settings'
            : 'notification_permission_required',
        permission.notificationRequiresSettings
            ? TrackingReadinessAction.openAppSettings
            : TrackingReadinessAction.requestNotification,
        blocking: true,
        message: permission.message,
      );
    }

    if (capability.activityRecognition &&
        !permission.activityRecognitionGranted) {
      add(
        permission.activityRequiresSettings
            ? 'activity_recognition_requires_settings'
            : 'activity_recognition_recommended',
        permission.activityRequiresSettings
            ? TrackingReadinessAction.openAppSettings
            : TrackingReadinessAction.requestActivityRecognition,
        blocking: false,
      );
    }

    TrackingReadinessAction nextAction = TrackingReadinessAction.none;
    for (final issue in issues) {
      if (issue.blocking) {
        nextAction = issue.action;
        break;
      }
    }
    if (nextAction == TrackingReadinessAction.none && issues.isNotEmpty) {
      nextAction = issues.first.action;
    }

    final readiness = TrackingReadiness(
      revision: ++_readinessRevision,
      permissions: permission,
      capabilities: capability,
      issues: issues,
      nextAction: nextAction,
    );
    _latestReadiness = readiness;
    return readiness;
  }

  static bool _isPermissionRequestAction(TrackingReadinessAction action) =>
      action == TrackingReadinessAction.requestForegroundLocation ||
      action == TrackingReadinessAction.requestBackgroundLocation ||
      action == TrackingReadinessAction.requestNotification ||
      action == TrackingReadinessAction.requestActivityRecognition;

  Future<TrackStartResult> startNewTrack(TrackStartRequest request) async {
    await initialize();
    final selectedConfig =
        request.config ?? configuration.defaultTrackingConfig;
    selectedConfig.validate(context: 'TrackingConfig');
    return _serializeCommand(() async {
      final readiness = await _requireReadinessForNativeStart();
      final active = await _store.findActiveTrack();
      if (active != null) {
        _throwStartConflict(active, request.owner);
      }
      final paused = await _ownerStore.findLatestPausedTrackForOwner(
        request.owner,
      );
      if (paused != null) {
        _throwStartConflict(paused, request.owner);
      }
      return _createAndStartTrack(
        request: request,
        config: selectedConfig,
        readiness: readiness,
      );
    });
  }

  Future<TrackStartResult> startOrRecoverTrack(
      TrackStartRequest request) async {
    await initialize();
    final selectedConfig =
        request.config ?? configuration.defaultTrackingConfig;
    selectedConfig.validate(context: 'TrackingConfig');
    return _serializeCommand(() async {
      final readiness = await _requireReadinessForNativeStart();
      final active = await _store.findActiveTrack();
      if (active != null) {
        _ensureOwner(active, request.owner);
        await _activateExistingActiveTrack(active);
        return TrackStartResult(
          track: (await _store.getTrack(active.id)) ?? active,
          disposition: TrackStartDisposition.reusedActive,
          readiness: readiness,
        );
      }

      final paused = await _ownerStore.findLatestPausedTrackForOwner(
        request.owner,
      );
      if (paused != null) {
        _ensureOwner(paused, request.owner);
        final disposition = paused.status == TrackStatus.interrupted
            ? TrackStartDisposition.resumedInterrupted
            : TrackStartDisposition.resumedPaused;
        await _resumeTrack(
          paused.id,
          precheckedReadiness: readiness,
        );
        return TrackStartResult(
          track: (await _store.getTrack(paused.id)) ?? paused,
          disposition: disposition,
          readiness: readiness,
        );
      }

      return _createAndStartTrack(
        request: request,
        config: selectedConfig,
        readiness: readiness,
      );
    });
  }

  Future<TrackStartResult> resumeCurrentTrack({
    required TrackingOwner owner,
  }) async {
    await initialize();
    return _serializeCommand(() async {
      final readiness = await _requireReadinessForNativeStart();
      final active = await _store.findActiveTrack();
      if (active != null) {
        _ensureOwner(active, owner);
        await _activateExistingActiveTrack(active);
        return TrackStartResult(
          track: (await _store.getTrack(active.id)) ?? active,
          disposition: TrackStartDisposition.reusedActive,
          readiness: readiness,
        );
      }
      final paused = await _ownerStore.findLatestPausedTrackForOwner(owner);
      if (paused == null) {
        throw const TrackingConflictException(
          code: 'no_resumable_track',
          message: 'There is no paused or interrupted track to resume.',
        );
      }
      _ensureOwner(paused, owner);
      final disposition = paused.status == TrackStatus.interrupted
          ? TrackStartDisposition.resumedInterrupted
          : TrackStartDisposition.resumedPaused;
      await _resumeTrack(
        paused.id,
        precheckedReadiness: readiness,
      );
      return TrackStartResult(
        track: (await _store.getTrack(paused.id)) ?? paused,
        disposition: disposition,
        readiness: readiness,
      );
    });
  }

  @override
  Future<String> startTrack({
    required String userId,
    required String organizationId,
    String? routeId,
    String? requestedTrackId,
    TrackingConfig? config,
  }) async {
    await initialize();
    final selectedConfig = config ?? configuration.defaultTrackingConfig;
    selectedConfig.validate(context: 'TrackingConfig');
    final permission = await _requestTrackingPermission();
    return _serializeCommand(() async {
      final active = await _store.findActiveTrack();
      if (active != null) {
        final nativeRunning = await _tracker.isRunning();
        final nativeTrackId =
            nativeRunning ? (await _tracker.runtimeState()).trackId : null;
        if (!nativeRunning ||
            nativeTrackId == null ||
            nativeTrackId == active.id) {
          if (active.status == TrackStatus.starting) {
            await _store.markTrackActive(active.id);
          }
          if (!nativeRunning) {
            await _bindNativeCommandLease(active.id);
            await _tracker.start(trackId: active.id, config: active.config);
          }
          _motionGate = MotionGate(active.config);
          _acceptingLocations = true;
          _beginFixAcquisition(active);
          _scheduleBatchUploads(active.id, active.config);
          _emitStatus(
            TrackerStatus(
              lifecycle: TrackerLifecycle.tracking,
              trackId: active.id,
              lastPointAt: active.lastPointAt,
            ),
          );
          return active.id;
        }
        throw StateError(
          'Native tracking belongs to $nativeTrackId, not ${active.id}.',
        );
      }
      final paused = await _store.findLatestPausedTrack();
      if (paused != null) {
        await _resumeTrack(paused.id, permission: permission);
        return paused.id;
      }
      final result = await _createAndStartTrack(
        request: TrackStartRequest(
          owner: TrackingOwner(
            userId: userId,
            organizationId: organizationId,
          ),
          routeId: routeId,
          requestedTrackId: requestedTrackId,
          config: selectedConfig,
        ),
        config: selectedConfig,
        readiness: _readinessFrom(
          permission,
          _capabilityReport ?? await _tracker.capabilities(),
        ),
      );
      return result.trackId;
    });
  }

  Future<void> _applyRecordRetention({
    required TrackingOwner owner,
    required String retainedTrackId,
  }) async {
    if (configuration.recordRetentionPolicy !=
        TrackRecordRetentionPolicy.keepLatestOnly) {
      return;
    }
    await _ownerStore.deleteTracksExceptForOwner(
      owner,
      <String>{retainedTrackId},
    );
  }

  @override
  Future<void> pauseTrack({
    String? trackId,
    String reason = 'user_paused',
    String? operationId,
  }) async {
    await initialize();
    await _serializeCommand(() async {
      final track = await _resolveTrack(trackId);
      if (track.status == TrackStatus.paused) return;
      if (operationId != null &&
          await _store.wasOperationApplied(
            track.id,
            operationId: operationId,
            type: TrackOperationType.pause,
          )) {
        return;
      }
      if (track.status != TrackStatus.active) {
        throw StateError('Cannot pause track in ${track.status.name}.');
      }
      if (await _tracker.isRunning()) {
        final nativeTrackId = (await _tracker.runtimeState()).trackId;
        if (nativeTrackId != null && nativeTrackId != track.id) {
          throw StateError(
            'Native tracking belongs to $nativeTrackId, not ${track.id}.',
          );
        }
      }
      final command = await _store.beginLifecycleCommand(
        trackId: track.id,
        type: TrackCommandType.pause,
        reason: reason,
        operationId: operationId,
      );
      _acceptingLocations = false;
      try {
        await _bindNativeCommandLease(track.id);
        await _recordFinalSteps(track.id);
        await _tracker.pause(trackId: track.id);
        await _waitUntilNativeStopped();
      } catch (_) {
        _acceptingLocations = true;
        rethrow;
      }
      await _pointTail;
      await _drainPendingNativeLocations(trackId: track.id);
      await _recordFinalSteps(track.id);
      await _store.pauseTrack(
        track.id,
        reason: command.reason,
        operationId: command.operationId,
      );
      await _store.clearPendingLifecycleCommand(command.id);
      _clearFixAcquisition();
      _cancelBatchUploads(track.id);
      _emitStatus(
        TrackerStatus(
          lifecycle: TrackerLifecycle.paused,
          trackId: track.id,
          lastPointAt: (await _store.getTrack(track.id))?.lastPointAt,
        ),
      );
      unawaited(_triggerUpload(track.id));
    });
  }

  @override
  Future<void> resumeTrack(String trackId) async {
    await initialize();
    final permission = await _requestTrackingPermission(orThrow: false);
    await _serializeCommand(
      () => _resumeTrack(trackId, permission: permission),
    );
  }

  /// Asks for what is missing before a command runs, never inside one: the
  /// system prompt can stay open for as long as the user likes, and a pause
  /// or stop must not wait behind it.
  Future<TrackingPermissionState> _requestTrackingPermission({
    bool orThrow = true,
  }) async {
    final permission = await _tracker.permissions(request: true);
    if (orThrow && !permission.canTrackInBackground) {
      throw TrackingPermissionException(permission);
    }
    return permission;
  }

  Future<void> _resumeTrack(
    String trackId, {
    TrackingPermissionState? permission,
    TrackingReadiness? precheckedReadiness,
  }) async {
    final existing = await _store.getTrack(trackId);
    if (existing == null) throw StateError('Unknown track: $trackId');
    existing.config.validate(context: 'Track.config');
    if (existing.status == TrackStatus.active ||
        existing.status == TrackStatus.starting) {
      final nativeRunning = await _tracker.isRunning();
      final nativeTrackId =
          nativeRunning ? (await _tracker.runtimeState()).trackId : null;
      if (nativeRunning &&
          (nativeTrackId == null || nativeTrackId == trackId)) {
        return;
      }
      if (nativeRunning && nativeTrackId != trackId) {
        throw StateError(
          'Native tracking belongs to $nativeTrackId, not $trackId.',
        );
      }
      await _drainPendingNativeLocations(trackId: trackId);
      await _store.interruptTrack(
        trackId,
        reason: 'resume_found_inactive_native_runner',
      );
    }
    if (permission != null) {
      if (!permission.canTrackInBackground) {
        throw TrackingPermissionException(permission);
      }
    } else {
      final readiness =
          precheckedReadiness ?? await _requireReadinessForNativeStart();
      if (!readiness.canStart) {
        throw TrackingNotReadyException(
          code: 'not_ready',
          message: 'Tracking readiness requirements are not satisfied.',
        );
      }
    }
    final prepared = await _store.prepareResume(trackId);
    if (prepared.status == TrackStatus.active) return;
    _motionGate = MotionGate(prepared.config);
    _emitStatus(
      TrackerStatus(
        lifecycle: TrackerLifecycle.starting,
        trackId: trackId,
      ),
    );
    try {
      await _store.markTrackActive(trackId);
      _acceptingLocations = true;
      await _bindNativeCommandLease(trackId);
      if (await _tracker.isRunning()) {
        await _tracker.resume(trackId: trackId, config: prepared.config);
      } else {
        await _tracker.start(trackId: trackId, config: prepared.config);
      }
      _emitStatus(
        TrackerStatus(
          lifecycle: TrackerLifecycle.tracking,
          trackId: trackId,
        ),
      );
      _beginFixAcquisition(prepared);
      _scheduleBatchUploads(trackId, prepared.config);
    } catch (error) {
      _acceptingLocations = false;
      await _store.interruptTrack(
        trackId,
        reason: 'tracker_resume_failed',
      );
      _emitStatus(
        TrackerStatus(
          lifecycle: TrackerLifecycle.failed,
          trackId: trackId,
          message: error.toString(),
        ),
      );
      rethrow;
    }
  }

  Future<TrackingReadiness> _requireReadinessForNativeStart() async {
    final readiness = await checkReadiness();
    if (readiness.canStart) return readiness;
    throw TrackingNotReadyException(
      code: 'not_ready',
      message: 'Tracking readiness requirements are not satisfied.',
      recoveryAction:
          readiness.nextAction == TrackingReadinessAction.openAppSettings ||
                  readiness.nextAction ==
                      TrackingReadinessAction.enableLocationServices ||
                  readiness.nextAction ==
                      TrackingReadinessAction.enablePreciseLocation
              ? TrackingRecoveryActions.openSettings
              : TrackingRecoveryActions.refresh,
    );
  }

  Future<TrackStartResult> _createAndStartTrack({
    required TrackStartRequest request,
    required TrackingConfig config,
    required TrackingReadiness readiness,
  }) async {
    final trackId = await _store.createTrack(
      userId: request.owner.userId,
      organizationId: request.owner.organizationId,
      routeId: request.routeId == null
          ? null
          : createRouteId(request.routeId!, _clock()),
      config: config,
      requestedTrackId: request.requestedTrackId,
    );
    await _applyRecordRetention(
      owner: request.owner,
      retainedTrackId: trackId,
    );
    _motionGate = MotionGate(config);
    _emitStatus(
      TrackerStatus(
        lifecycle: TrackerLifecycle.starting,
        trackId: trackId,
      ),
    );
    try {
      // Mark active before native capture starts so an immediate first fix is
      // never rejected merely because the database is still "starting".
      await _store.markTrackActive(trackId);
      _acceptingLocations = true;
      await _bindNativeCommandLease(trackId);
      await _tracker.start(trackId: trackId, config: config);
      _emitStatus(
        TrackerStatus(
          lifecycle: TrackerLifecycle.tracking,
          trackId: trackId,
        ),
      );
      _beginFixAcquisition((await _store.getTrack(trackId))!);
      _scheduleBatchUploads(trackId, config);
      return TrackStartResult(
        track: (await _store.getTrack(trackId))!,
        disposition: TrackStartDisposition.created,
        readiness: readiness,
      );
    } catch (error) {
      _acceptingLocations = false;
      await _store.interruptTrack(
        trackId,
        reason: 'tracker_start_failed',
      );
      _emitStatus(
        TrackerStatus(
          lifecycle: TrackerLifecycle.failed,
          trackId: trackId,
          message: error.toString(),
        ),
      );
      rethrow;
    }
  }

  Future<void> _activateExistingActiveTrack(Track active) async {
    final nativeRunning = await _tracker.isRunning();
    final nativeTrackId =
        nativeRunning ? (await _tracker.runtimeState()).trackId : null;
    if (nativeRunning && nativeTrackId != null && nativeTrackId != active.id) {
      throw TrackingConflictException(
        code: 'active_track_conflict',
        message: 'Native tracking is already active for another route.',
        trackId: active.id,
      );
    }
    if (active.status == TrackStatus.starting) {
      await _store.markTrackActive(active.id);
    }
    if (!nativeRunning) {
      await _bindNativeCommandLease(active.id);
      await _tracker.start(trackId: active.id, config: active.config);
    }
    _motionGate = MotionGate(active.config);
    _acceptingLocations = true;
    _beginFixAcquisition(active);
    _scheduleBatchUploads(active.id, active.config);
    _emitStatus(
      TrackerStatus(
        lifecycle: TrackerLifecycle.tracking,
        trackId: active.id,
        lastPointAt: active.lastPointAt,
      ),
    );
  }

  OwnerScopedTrackRepository get _ownerStore {
    final store = _store;
    if (store is OwnerScopedTrackRepository) {
      return store as OwnerScopedTrackRepository;
    }
    throw const TrackingStorageException(
      code: 'capability_unsupported',
      message: 'This repository does not support owner-scoped route access.',
    );
  }

  void _ensureOwner(Track track, TrackingOwner owner) {
    if (owner.owns(track)) return;
    throw const TrackingOwnershipException(
      code: 'owner_scope_conflict',
      message: 'A route from another owner must be resolved before continuing.',
    );
  }

  Future<void> _bindNativeCommandLease(String trackId) async {
    final adapter = _tracker;
    if (adapter is! CommandLeaseTrackerAdapter) return;
    final leaseAdapter = adapter as CommandLeaseTrackerAdapter;
    final track = await _store.getTrack(trackId);
    final token = track?.sessionControlToken;
    if (token == null || token.isEmpty) {
      // Custom/legacy repositories may not persist the additive token yet.
      // Preserve their legacy behavior instead of inventing a non-durable one.
      return;
    }
    await _releaseLeftoverNativeSession(leaseAdapter, nextTrackId: trackId);
    await leaseAdapter.acquireCommandLease(
      trackId: trackId,
      sessionControlToken: token,
    );
    _leasedTrackId = trackId;
  }

  /// The route this client last bound the native command lease to.
  String? _leasedTrackId;

  /// Frees the phone from a route it still holds but no longer records, so
  /// [nextTrackId] can bind.
  ///
  /// The phone keeps a paused route's session and lease, for example after an
  /// account switch, and may keep one whose stop never finished. The database
  /// owns those routes: a paused or interrupted one stays resumable, because
  /// resuming starts a new native session. A route the phone is capturing, or
  /// the database still calls active, is never touched; binding then reports
  /// the conflict.
  Future<void> _releaseLeftoverNativeSession(
    CommandLeaseTrackerAdapter adapter, {
    required String nextTrackId,
  }) async {
    if (await _tracker.isRunning()) return;
    final leased = _leasedTrackId;
    if (leased != null && leased != nextTrackId) {
      await _releaseNativeCommandLease(leased);
    }
    final heldTrackId = (await _tracker.runtimeState()).trackId;
    if (heldTrackId == null || heldTrackId == nextTrackId) return;
    final held = await _store.getTrack(heldTrackId);
    if (held == null) {
      // The database never had this route or has lost it. That is every
      // phone restored from a backup, which brings the native session back
      // but not the routes. There is nothing to keep, and no token to bind.
      await _tracker.stop(
        trackId: heldTrackId,
        reason: 'native_session_released',
      );
      await _waitUntilNativeStopped();
      return;
    }
    final token = held.sessionControlToken;
    if (token == null || token.isEmpty) return;
    if (held.status == TrackStatus.active ||
        held.status == TrackStatus.starting ||
        held.status == TrackStatus.stopping) {
      return;
    }
    await adapter.acquireCommandLease(
      trackId: heldTrackId,
      sessionControlToken: token,
    );
    try {
      if (!held.isTerminal) await _recordFinalSteps(heldTrackId);
      await _tracker.stop(
        trackId: heldTrackId,
        reason: 'native_session_released',
      );
      await _waitUntilNativeStopped();
    } finally {
      await adapter.releaseCommandLease(trackId: heldTrackId);
    }
  }

  Future<void> _releaseNativeCommandLease(String trackId) async {
    if (_leasedTrackId == trackId) _leasedTrackId = null;
    final adapter = _tracker;
    if (adapter is CommandLeaseTrackerAdapter) {
      await (adapter as CommandLeaseTrackerAdapter)
          .releaseCommandLease(trackId: trackId);
    }
  }

  Future<void> _recoverPendingConfigurationUpdates() async {
    final store = _store;
    if (store is! MutableConfigurationEpochRepository) return;
    final epochStore = store as MutableConfigurationEpochRepository;
    for (var operation in await epochStore.pendingConfigurationUpdates()) {
      final track = await _store.getTrack(operation.trackId);
      if (track == null || track.isTerminal) {
        await epochStore.cancelConfigurationUpdate(operation.id);
        continue;
      }
      if (operation.stage == TrackingConfigurationUpdateStage.pending) {
        await epochStore.cancelConfigurationUpdate(operation.id);
        continue;
      }
      await _bindNativeCommandLease(track.id);
      if (operation.stage == TrackingConfigurationUpdateStage.producerFenced) {
        await _tracker.updateConfig(
          trackId: track.id,
          config: operation.proposedConfig,
        );
        await epochStore.markConfigurationUpdateStage(
          operationId: operation.id,
          stage: TrackingConfigurationUpdateStage.nativeApplied,
        );
        operation = TrackingConfigurationUpdateOperation(
          id: operation.id,
          trackId: operation.trackId,
          epochNumber: operation.epochNumber,
          proposedConfig: operation.proposedConfig,
          previousConfig: operation.previousConfig,
          stage: TrackingConfigurationUpdateStage.nativeApplied,
          createdAt: operation.createdAt,
        );
      }
      if (operation.stage == TrackingConfigurationUpdateStage.nativeApplied) {
        await epochStore.activateConfigurationUpdate(
          operationId: operation.id,
        );
        _policyEpoch = null;
        if (track.status == TrackStatus.active) {
          await _tracker.resume(
            trackId: track.id,
            config: operation.proposedConfig,
          );
        }
      }
    }
  }

  Future<TrackingConfigurationUpdateResult> updateTrackingConfig({
    required TrackingOwner owner,
    required TrackingConfig config,
  }) async {
    await initialize();
    config.validate(context: 'Runtime TrackingConfig');
    return _serializeCommand(() async {
      final store = _store;
      if (store is! MutableConfigurationEpochRepository) {
        throw const TrackingStorageException(
          code: 'capability_unsupported',
          message: 'This repository cannot persist configuration epochs.',
        );
      }
      final track = await _ownerStore.findActiveTrackForOwner(owner);
      if (track == null) {
        throw const TrackingConflictException(
          code: 'no_active_track',
          message: 'Runtime configuration requires an active route.',
        );
      }
      final epochStore = store as MutableConfigurationEpochRepository;
      final operation = await epochStore.beginConfigurationUpdate(
        owner: owner,
        trackId: track.id,
        config: config,
      );
      var stage = operation.stage;
      _acceptingLocations = false;
      try {
        await _pointTail;
        await _drainPendingNativeLocations(trackId: track.id);
        await _bindNativeCommandLease(track.id);
        if (stage == TrackingConfigurationUpdateStage.pending) {
          await _recordFinalSteps(track.id);
          await _tracker.pause(trackId: track.id);
          await _waitUntilNativeStopped();
          await epochStore.markConfigurationUpdateStage(
            operationId: operation.id,
            stage: TrackingConfigurationUpdateStage.producerFenced,
          );
          stage = TrackingConfigurationUpdateStage.producerFenced;
        }
        await _drainPendingNativeLocations(trackId: track.id);
        await _recordFinalSteps(track.id);
        if (stage == TrackingConfigurationUpdateStage.producerFenced) {
          await _tracker.updateConfig(trackId: track.id, config: config);
          await epochStore.markConfigurationUpdateStage(
            operationId: operation.id,
            stage: TrackingConfigurationUpdateStage.nativeApplied,
          );
          stage = TrackingConfigurationUpdateStage.nativeApplied;
        }
        final epoch = await epochStore.activateConfigurationUpdate(
          operationId: operation.id,
        );
        _policyEpoch = null;
        await _tracker.resume(trackId: track.id, config: config);
        _motionGate = MotionGate(config);
        _acceptingLocations = true;
        _beginFixAcquisition((await _store.getTrack(track.id))!);
        _scheduleBatchUploads(track.id, config);
        _emitStatus(TrackerStatus(
          lifecycle: TrackerLifecycle.tracking,
          trackId: track.id,
          lastPointAt: track.lastPointAt,
          message: 'configuration_updated',
        ));
        return TrackingConfigurationUpdateResult(
          trackId: track.id,
          epoch: epoch,
          resumedCapture: true,
        );
      } on Object {
        if (stage != TrackingConfigurationUpdateStage.nativeApplied) {
          await epochStore.cancelConfigurationUpdate(operation.id);
          try {
            await _tracker.resume(trackId: track.id, config: track.config);
            _acceptingLocations = true;
          } on Object {
            await _store.interruptTrack(
              track.id,
              reason: 'configuration_update_recovery_failed',
            );
          }
        }
        rethrow;
      }
    });
  }

  Never _throwStartConflict(Track track, TrackingOwner owner) {
    if (!owner.owns(track)) {
      throw const TrackingOwnershipException(
        code: 'owner_scope_conflict',
        message:
            'A route from another owner must be resolved before starting a new route.',
      );
    }
    throw TrackingConflictException(
      code: 'active_track_conflict',
      message: 'A same-owner active or resumable route already exists.',
      trackId: track.id,
    );
  }

  @override
  Future<void> completeTrack({
    String? trackId,
    String reason = 'user_completed',
    String? operationId,
  }) async {
    await initialize();
    await _serializeCommand(() async {
      final track = await _resolveTrack(trackId);
      if (track.status == TrackStatus.completed) return;
      if (operationId != null &&
          await _store.wasOperationApplied(
            track.id,
            operationId: operationId,
            type: TrackOperationType.complete,
          )) {
        return;
      }
      final nativeRunning = await _tracker.isRunning();
      final nativeState = await _tracker.runtimeState();
      final nativeTrackId = nativeState.trackId;
      final nativeBelongsToTarget = nativeTrackId == track.id ||
          (nativeRunning &&
              nativeTrackId == null &&
              _currentStatus.trackId == track.id);
      if (nativeRunning && !nativeBelongsToTarget) {
        if (track.status == TrackStatus.active ||
            track.status == TrackStatus.starting ||
            track.status == TrackStatus.stopping) {
          throw StateError(
            'Native tracking belongs to $nativeTrackId, not ${track.id}.',
          );
        }
        final command = await _store.beginLifecycleCommand(
          trackId: track.id,
          type: TrackCommandType.complete,
          reason: reason,
          operationId: operationId,
        );
        // Completing an older paused track must not stop or silence the active
        // native session for a different track.
        await _store.completeTrack(
          track.id,
          reason: command.reason,
          operationId: command.operationId,
        );
        await _store.clearPendingLifecycleCommand(command.id);
        final batchUploader = _batchUploader;
        if (batchUploader != null) {
          await batchUploader.enqueueCompletion(track.id);
          unawaited(_finishUpload(track.id, batchUploader));
        }
        return;
      }
      final command = await _store.beginLifecycleCommand(
        trackId: track.id,
        type: TrackCommandType.complete,
        reason: reason,
        operationId: operationId,
      );
      _emitStatus(
        TrackerStatus(
          lifecycle: TrackerLifecycle.stopping,
          trackId: track.id,
        ),
      );
      _acceptingLocations = false;
      if (nativeRunning || nativeTrackId == track.id) {
        try {
          await _bindNativeCommandLease(track.id);
          await _recordFinalSteps(track.id);
          await _tracker.stop(trackId: track.id, reason: command.reason);
          await _waitUntilNativeStopped();
        } catch (_) {
          _acceptingLocations = true;
          rethrow;
        }
      }
      await _pointTail;
      await _drainPendingNativeLocations(trackId: track.id);
      await _recordFinalSteps(track.id);
      await _store.completeTrack(
        track.id,
        reason: command.reason,
        operationId: command.operationId,
      );
      await _store.clearPendingLifecycleCommand(command.id);
      _scheduleReview(track.id);
      await _releaseNativeCommandLease(track.id);
      _clearFixAcquisition();
      _cancelBatchUploads(track.id);
      final remainingActive = await _store.findActiveTrack();
      if (remainingActive == null) {
        _emitStatus(const TrackerStatus(lifecycle: TrackerLifecycle.idle));
      }
      final batchUploader = _batchUploader;
      if (batchUploader != null) {
        await batchUploader.enqueueCompletion(track.id);
        unawaited(_finishUpload(track.id, batchUploader));
      }
    });
  }

  Future<void> _finishUpload(
    String trackId,
    TrackingBatchUploader batchUploader,
  ) async {
    try {
      await batchUploader.tryDrain(trackId);
    } catch (error) {
      await _safeHealthEvent(
        trackId: trackId,
        type: 'upload_failed',
        details: <String, Object?>{'error': error.toString()},
      );
    }
  }

  Future<void> _recoverPendingLifecycleCommand() async {
    final command = await _store.findPendingLifecycleCommand();
    if (command == null) return;
    var track = await _store.getTrack(command.trackId);
    if (track == null ||
        track.isTerminal ||
        (command.type == TrackCommandType.pause &&
            track.status == TrackStatus.paused)) {
      await _store.clearPendingLifecycleCommand(command.id);
      return;
    }

    final nativeRunning = await _tracker.isRunning();
    final nativeTrackId =
        nativeRunning ? (await _tracker.runtimeState()).trackId : null;
    if (nativeRunning &&
        nativeTrackId != null &&
        nativeTrackId != command.trackId) {
      await _safeHealthEvent(
        trackId: command.trackId,
        type: 'pending_command_track_mismatch',
        details: <String, Object?>{
          'command': command.type.name,
          'nativeTrackId': nativeTrackId,
        },
      );
      return;
    }

    if (track.status == TrackStatus.starting) {
      await _store.markTrackActive(track.id);
      track = (await _store.getTrack(track.id))!;
    }
    if (track.status == TrackStatus.interrupted &&
        command.type == TrackCommandType.pause) {
      await _store.clearPendingLifecycleCommand(command.id);
      return;
    }

    _acceptingLocations = false;
    if (nativeRunning) {
      await _bindNativeCommandLease(command.trackId);
      await _recordFinalSteps(command.trackId);
      if (command.type == TrackCommandType.pause) {
        await _tracker.pause(trackId: command.trackId);
      } else {
        await _tracker.stop(
          trackId: command.trackId,
          reason: command.reason,
        );
      }
      await _waitUntilNativeStopped();
    }
    await _pointTail;
    await _drainPendingNativeLocations(trackId: command.trackId);
    await _recordFinalSteps(command.trackId);
    if (command.type == TrackCommandType.pause) {
      await _store.pauseTrack(
        command.trackId,
        reason: command.reason,
        operationId: command.operationId,
      );
    } else {
      await _store.completeTrack(
        command.trackId,
        reason: command.reason,
        operationId: command.operationId,
      );
    }
    await _store.clearPendingLifecycleCommand(command.id);
    if (command.type == TrackCommandType.complete) {
      await _releaseNativeCommandLease(command.trackId);
    }
  }

  Future<void> _recoverPendingTripOperations() async {
    final repository = _store;
    if (repository is! TripRepository) return;
    final tripStore = repository as TripRepository;
    for (final operation in await tripStore.pendingTripOperations()) {
      try {
        final trackId = operation.legTrackId;
        if (trackId == null) {
          await tripStore.markTripOperationStage(
            operationRecordId: operation.id,
            stage: TripOperationStage.failed,
          );
          continue;
        }
        final track = await _store.getTrack(trackId);
        if (track == null) {
          await tripStore.markTripOperationStage(
            operationRecordId: operation.id,
            stage: TripOperationStage.failed,
          );
          continue;
        }
        final owner = TrackingOwner(
          userId: track.userId,
          organizationId: track.organizationId,
        );
        switch (operation.type) {
          case TripOperationType.start:
          case TripOperationType.continueTrip:
            await _recoverTripNativeStart(
              tripStore: tripStore,
              operation: operation,
              track: track,
            );
          case TripOperationType.endDay:
          case TripOperationType.complete:
            await _recoverTripFinalization(
              tripStore: tripStore,
              operation: operation,
              track: track,
              owner: owner,
            );
        }
      } on Object catch (error) {
        await _safeHealthEvent(
          trackId: operation.legTrackId,
          type: 'trip_operation_recovery_deferred',
          details: <String, Object?>{
            'tripId': operation.tripId,
            'operationType': operation.type.name,
            'operationStage': operation.stage.name,
            'errorType': error.runtimeType.toString(),
          },
        );
      }
    }
  }

  Future<void> _recoverTripNativeStart({
    required TripRepository tripStore,
    required TripOperationRecord operation,
    required Track track,
  }) async {
    if (track.status == TrackStatus.completed ||
        track.status == TrackStatus.failed) {
      await tripStore.markTripOperationStage(
        operationRecordId: operation.id,
        stage: TripOperationStage.failed,
      );
      return;
    }
    final nativeRunning = await _tracker.isRunning();
    final nativeState = await _tracker.runtimeState();
    if (nativeRunning &&
        nativeState.trackId != null &&
        nativeState.trackId != track.id) {
      throw TrackingTripException(
        code: 'active_trip_conflict',
        message: 'Native capture belongs to a different Trip.',
        tripId: operation.tripId,
      );
    }

    var refreshed = track;
    if (!nativeRunning) {
      final resume = refreshed.status == TrackStatus.paused ||
          refreshed.status == TrackStatus.interrupted;
      if (resume) {
        refreshed = await _store.prepareResume(refreshed.id);
      }
      if (refreshed.status == TrackStatus.starting || resume) {
        await _store.markTrackActive(refreshed.id);
        refreshed = (await _store.getTrack(refreshed.id))!;
      }
      await _bindNativeCommandLease(refreshed.id);
      if (resume) {
        await _tracker.resume(
          trackId: refreshed.id,
          config: refreshed.config,
        );
      } else {
        await _tracker.start(
          trackId: refreshed.id,
          config: refreshed.config,
        );
      }
    } else if (refreshed.status == TrackStatus.starting) {
      await _store.markTrackActive(refreshed.id);
      refreshed = (await _store.getTrack(refreshed.id))!;
    }

    _motionGate = MotionGate(refreshed.config);
    _acceptingLocations = true;
    _beginFixAcquisition(refreshed);
    _scheduleBatchUploads(refreshed.id, refreshed.config);
    await tripStore.markTripOperationStage(
      operationRecordId: operation.id,
      stage: TripOperationStage.completed,
    );
    _emitStatus(
      TrackerStatus(
        lifecycle: TrackerLifecycle.tracking,
        trackId: refreshed.id,
        lastPointAt: refreshed.lastPointAt,
      ),
    );
  }

  Future<void> _recoverTripFinalization({
    required TripRepository tripStore,
    required TripOperationRecord operation,
    required Track track,
    required TrackingOwner owner,
  }) async {
    final nativeRunning = await _tracker.isRunning();
    final nativeState = await _tracker.runtimeState();
    if (nativeRunning &&
        nativeState.trackId != null &&
        nativeState.trackId != track.id) {
      throw TrackingTripException(
        code: 'active_trip_conflict',
        message: 'Native capture belongs to a different Trip.',
        tripId: operation.tripId,
      );
    }
    _acceptingLocations = false;
    if (nativeRunning || nativeState.trackId == track.id) {
      await _bindNativeCommandLease(track.id);
      await _recordFinalSteps(track.id);
      await _tracker.stop(
        trackId: track.id,
        reason: operation.reason ?? 'trip_operation_recovery',
      );
      await _waitUntilNativeStopped();
    }
    await tripStore.markTripOperationStage(
      operationRecordId: operation.id,
      stage: TripOperationStage.nativeStopped,
    );
    await _pointTail;
    await _drainPendingNativeLocations(trackId: track.id);
    await _recordFinalSteps(track.id);
    final reason = operation.reason ??
        (operation.type == TripOperationType.complete
            ? 'trip_completed_recovered'
            : 'day_completed_recovered');
    if (operation.type == TripOperationType.complete) {
      await tripStore.completeTripAfterLegCompletion(
        owner: owner,
        tripId: operation.tripId,
        trackId: track.id,
        reason: reason,
        operationId: operation.operationId,
      );
      final outbox = _store;
      if (outbox is TripUploadOutboxRepository) {
        await (outbox as TripUploadOutboxRepository).enqueueTripCompletion(
          owner: owner,
          tripId: operation.tripId,
        );
      }
    } else {
      await tripStore.suspendTripAfterLegCompletion(
        owner: owner,
        tripId: operation.tripId,
        trackId: track.id,
        reason: reason,
        operationId: operation.operationId,
      );
    }
    await _releaseNativeCommandLease(track.id);
    _clearFixAcquisition();
    _cancelBatchUploads(track.id);
    final batchUploader = _batchUploader;
    if (batchUploader != null) {
      await batchUploader.enqueueCompletion(track.id);
      unawaited(_finishUpload(track.id, batchUploader));
    }
  }

  Future<void> _recoverPendingNativeUserAction() async {
    final existing = _nativeUserActionRecovery;
    if (existing != null) return existing;
    final tracker = _tracker as Object;
    if (tracker is! NativeUserActionAdapter) return;
    final adapter = tracker;

    late final Future<void> recovery;
    recovery = _serializeCommand(() async {
      final action = await adapter.pendingUserAction();
      if (action == null) return;
      var track = await _store.getTrack(action.trackId);
      if (track == null || _isObsolete(action, track)) {
        // The route was deleted, aborted or interrupted since the tap. The
        // phone has stopped capturing already, so nothing is left to apply;
        // failing here would fail every later open too.
        await adapter.acknowledgePendingUserAction(action.actionId);
        await _safeHealthEvent(
          trackId: track?.id,
          type: 'native_user_action_obsolete',
          details: <String, Object?>{'action': action.action.name},
        );
        return;
      }
      if (track.status == TrackStatus.starting) {
        await _store.markTrackActive(track.id);
        track = (await _store.getTrack(track.id))!;
      }

      if (action.action == NativeUserActionType.pause) {
        if (track.status != TrackStatus.paused) {
          _acceptingLocations = false;
          await _pointTail;
          await _drainPendingNativeLocations(trackId: track.id);
          await _recordFinalSteps(track.id);
          await _store.pauseTrack(
            track.id,
            reason: action.reason,
            operationId: 'native:${action.actionId}',
          );
        }
        _cancelBatchUploads(track.id);
        _emitStatus(
          TrackerStatus(
            lifecycle: TrackerLifecycle.paused,
            trackId: track.id,
            lastPointAt: (await _store.getTrack(track.id))?.lastPointAt,
          ),
        );
        unawaited(_triggerUpload(track.id));
      } else {
        if (track.status != TrackStatus.completed) {
          _acceptingLocations = false;
          await _pointTail;
          if (track.status == TrackStatus.active) {
            await _drainPendingNativeLocations(trackId: track.id);
            await _recordFinalSteps(track.id);
          }
          await _completeFromNotification(track, action);
        }
        // The notification stopped native capture without a command of ours,
        // so the lease that started the route is still held.
        await _releaseNativeCommandLease(track.id);
        _cancelBatchUploads(track.id);
        final batchUploader = _batchUploader;
        if (batchUploader != null) {
          await batchUploader.enqueueCompletion(track.id);
          unawaited(_finishUpload(track.id, batchUploader));
        }
        final remainingActive = await _store.findActiveTrack();
        if (remainingActive == null) {
          _emitStatus(const TrackerStatus(lifecycle: TrackerLifecycle.idle));
        }
      }
      await adapter.acknowledgePendingUserAction(action.actionId);
      _onNativeUserAction?.call(track, action.action);
    });
    _nativeUserActionRecovery = recovery;
    try {
      await recovery;
    } finally {
      if (identical(_nativeUserActionRecovery, recovery)) {
        _nativeUserActionRecovery = null;
      }
    }
  }

  /// Tells the opened controller that the notification changed a route.
  void Function(Track track, NativeUserActionType action)? _onNativeUserAction;

  /// Stop in the notification completes a route, but only ends the day of a
  /// Trip: the Trip stays open for the next one.
  Future<void> _completeFromNotification(
    Track track,
    PendingNativeUserAction action,
  ) async {
    final operationId = 'native:${action.actionId}';
    final store = _store;
    final tripId = store is TripDayRepository
        ? await (store as TripDayRepository).tripOfDay(track.id)
        : null;
    if (tripId == null || store is! TripRepository) {
      await store.completeTrack(
        track.id,
        reason: action.reason,
        operationId: operationId,
      );
      return;
    }
    await (store as TripRepository).suspendTripAfterLegCompletion(
      owner: TrackingOwner(
        userId: track.userId,
        organizationId: track.organizationId,
      ),
      tripId: tripId,
      trackId: track.id,
      reason: action.reason,
      operationId: operationId,
    );
  }

  /// Whether [action] can no longer change [track]. Completing a completed
  /// route again, or pausing a paused one, still finishes what the first
  /// attempt left undone.
  static bool _isObsolete(PendingNativeUserAction action, Track track) =>
      switch (action.action) {
        NativeUserActionType.stop => track.status == TrackStatus.failed,
        NativeUserActionType.pause => track.status != TrackStatus.starting &&
            track.status != TrackStatus.active &&
            track.status != TrackStatus.paused,
      };

  void _schedulePendingNativeUserActionRecovery() {
    unawaited(
      _recoverPendingNativeUserAction().catchError((Object error) async {
        await _safeHealthEvent(
          trackId: _currentStatus.trackId,
          type: 'native_user_action_recovery_failed',
          details: <String, Object?>{'error': error.toString()},
        );
      }),
    );
  }

  Future<Track> _resolveTrack(String? trackId) async {
    if (trackId != null) {
      final track = await _store.getTrack(trackId);
      if (track == null) throw StateError('Unknown track: $trackId');
      return track;
    }
    final track =
        await _store.findActiveTrack() ?? await _store.findLatestPausedTrack();
    if (track == null) throw StateError('There is no current track.');
    return track;
  }

  void _enqueueLocation(LocationSample sample) {
    _lastNativeFixAt = sample.nativeReceivedAt ?? _clock();
    _lastJournaledAt = sample.nativeReceivedAt;
    if (!_acceptingLocations) {
      if (!_initialized) _initializationLocations.add(sample);
      return;
    }
    _queueLocation(sample);
  }

  /// Completes once the fixes queued so far are stored (or failed); used by
  /// background passes to yield the database to live recording.
  Future<void> _pointsSettled() => _pointTail;

  void _queueLocation(LocationSample sample) {
    // FLT-07: fixes wait in an inbox drained by one task on the point tail.
    // A fix arriving while the tail is idle is stored alone, as before;
    // fixes that queue up behind it (a journal page, a delivery burst) are
    // stored together in one transaction when they can be.
    _pointInbox.add(sample);
    if (_pointPumpScheduled) return;
    _pointPumpScheduled = true;
    _pointTail = _pointTail.then((_) => _pumpPoints());
  }

  final List<LocationSample> _pointInbox = <LocationSample>[];
  var _pointPumpScheduled = false;

  /// The decision status of the fix just stored inside a batch, read by the
  /// next fix's continuity classification before the batch has emitted it.
  TrackerStatus? _batchStatus;

  Future<void> _pumpPoints() async {
    try {
      while (_pointInbox.isNotEmpty) {
        try {
          await _pumpNextBatch();
        } on Object catch (error) {
          // Never leave the point tail failed: every later fix, pause and
          // completion waits on it. A fix that was not stored is still in
          // the native journal; decisions restart from the stored tail.
          _decisionEngine = null;
          _policyEpoch = null;
          unawaited(
            _safeHealthEvent(
              trackId: _currentStatus.trackId,
              type: 'location_batch_failed',
              details: <String, Object?>{
                'errorType': error.runtimeType.toString(),
              },
            ),
          );
        }
      }
    } finally {
      _pointPumpScheduled = false;
    }
  }

  Future<void> _pumpNextBatch() async {
    final limit = pointBatchLimitOverride ??
        (_drainAcknowledgements != null ? _drainBatchLimit : _liveBatchLimit);
    final batch = _takeBatch(limit);
    if (batch.length >= 2 && _batchEligible(batch)) {
      final stored = await _ingestBatch(batch);
      if (stored < 0) {
        // Rolled back: the same fixes again, one by one, first in line.
        for (final sample in batch) {
          await _processLocationGuarded(sample);
        }
      } else if (stored < batch.length) {
        _pointInbox.insertAll(0, batch.sublist(stored));
        await _processLocationGuarded(_pointInbox.removeAt(0));
      }
    } else {
      _pointInbox.insertAll(0, batch.sublist(1));
      await _processLocationGuarded(batch.first);
    }
  }

  static const _drainBatchLimit = 100;
  static const _liveBatchLimit = 25;

  /// The longest prefix of the inbox for one route, at most [limit] fixes.
  List<LocationSample> _takeBatch(int limit) {
    final trackId = _pointInbox.first.trackId;
    var count = 1;
    while (count < _pointInbox.length &&
        count < limit &&
        trackId != null &&
        _pointInbox[count].trackId == trackId) {
      count += 1;
    }
    final batch = _pointInbox.sublist(0, count);
    _pointInbox.removeRange(0, count);
    return batch;
  }

  /// Batches only what the per-fix path would decide with the decision
  /// engine (quality policy 5 or later) in the package's own repository,
  /// for one route, once its epoch is known; anything else goes fix by fix.
  bool _batchEligible(List<LocationSample> batch) {
    if (_store is! SqliteTrackRepository) return false;
    final trackId = batch.first.trackId;
    if (trackId == null) return false;
    final epoch = _policyEpoch;
    if (epoch == null || epoch.trackId != trackId) return false;
    return TrackingPolicyVersions.resolveQualityPolicy(
          epoch.qualityPolicyVersion,
        ) >=
        RouteDecisionEngine.policyVersion;
  }

  /// Stores [batch] in one transaction (FLT-02). Returns how many fixes were
  /// stored (fewer when a fix needs the per-fix path; the rest go back to
  /// the inbox), or -1 when the transaction rolled back.
  Future<int> _ingestBatch(List<LocationSample> batch) async {
    final repository = _store as SqliteTrackRepository;
    final pendingClose = _pendingStopRecordClose;
    final sourceFailed = _stopActivitySourceFailed;
    final effects = <_FixEffects>[];
    int? acceptedBefore;
    Track? lastTrack;
    final int stored;
    try {
      stored = await repository.ingestBatch((session) async {
        final store = _SessionPointStore(session);
        var count = 0;
        for (final sample in batch) {
          final track = await store.findActiveTrack();
          if (track == null ||
              track.status != TrackStatus.active ||
              track.id != sample.trackId ||
              track.currentSegmentId == null) {
            break;
          }
          final epoch = await _policyEpochFor(track.id, store);
          if (epoch == null ||
              TrackingPolicyVersions.resolveQualityPolicy(
                    epoch.qualityPolicyVersion,
                  ) <
                  RouteDecisionEngine.policyVersion) {
            break;
          }
          acceptedBefore ??= track.acceptedPointCount;
          lastTrack = track;
          final effect = await _decideAndStore(sample, track, store);
          _batchStatus = effect.status;
          effects.add(effect);
          count += 1;
        }
        return count;
      });
    } on Object {
      _batchStatus = null;
      _pendingStopRecordClose = pendingClose;
      _stopActivitySourceFailed = sourceFailed || _stopActivitySourceFailed;
      _decisionEngine = null;
      _policyEpoch = null;
      return -1;
    }
    _batchStatus = null;
    // Committed: the effects follow in order, acknowledged together.
    await _withDrainAcknowledgements(() async {
      for (final effect in effects) {
        await effect.apply(inBatch: true);
      }
    });
    final track = lastTrack;
    final before = acceptedBefore;
    if (track != null &&
        before != null &&
        _batchUploader != null &&
        effects.any((effect) => effect.accepted)) {
      final updated = await _store.getTrack(track.id);
      if (updated != null &&
          crossesUploadThreshold(
            acceptedBefore: before,
            acceptedAfter: updated.acceptedPointCount,
            batchPointCount: track.config.batchPointCount,
          )) {
        unawaited(_triggerUpload(track.id));
      }
    }
    return stored;
  }

  Future<void> _processLocationGuarded(LocationSample sample) =>
      _processLocation(sample).catchError((
        Object error,
        StackTrace stackTrace,
      ) {
        // The fix stays unacknowledged in the native journal and is replayed,
        // so the route is not failed. The decision engine may have advanced in
        // decide() before the store failed; drop it so the next fix rebuilds it
        // from the stored tail, exactly as a restart does.
        _decisionEngine = null;
        _policyEpoch = null;
        final current = _currentStatus;
        // Never echo the error text: database errors can carry bound values.
        _emitStatus(
          TrackerStatus(
            lifecycle: current.lifecycle,
            trackId: current.trackId,
            lastPointAt: current.lastPointAt,
            message: 'Could not persist a location fix '
                '(${error.runtimeType}); it stays in the native journal and '
                'will be retried.',
            motionState: current.motionState,
            samplingProfile: current.samplingProfile,
            motionEvidence: current.motionEvidence,
            profileTransitionReason: current.profileTransitionReason,
            stepCount: current.stepCount,
            captureGenerationId: current.captureGenerationId,
            stepCoverage: current.stepCoverage,
            stepFinal: current.stepFinal,
          ),
        );
        unawaited(
          _safeHealthEvent(
            trackId: current.trackId,
            type: 'location_persist_failed',
            details: <String, Object?>{
              'errorType': error.runtimeType.toString()
            },
          ),
        );
        return _countPersistFailure(sample, error);
      });

  /// Deterministic append failures per native event in this process.
  final Map<String, int> _persistFailures = <String, int>{};
  static const _quarantineAfterFailures = 3;
  static const _maximumTrackedPersistFailures = 256;

  /// A fix that fails the same way three times can never be stored. It
  /// would stay in the native journal for good, replayed on every drain, so
  /// it is quarantined: committed with its evidence to
  /// `quarantined_native_events`, then acknowledged (REL-14). Transient
  /// failures (busy, I/O, a full disk, a closed database, a state race)
  /// never count; a full disk stays a visible stop.
  Future<void> _countPersistFailure(LocationSample sample, Object error) async {
    final eventId = sample.eventId;
    final trackId = sample.trackId ?? _currentStatus.trackId;
    if (eventId == null || trackId == null) return;
    if (!_isDeterministicPersistFailure(error)) return;
    final failures = (_persistFailures.remove(eventId) ?? 0) + 1;
    if (failures < _quarantineAfterFailures) {
      _persistFailures[eventId] = failures;
      while (_persistFailures.length > _maximumTrackedPersistFailures) {
        _persistFailures.remove(_persistFailures.keys.first);
      }
      return;
    }
    final store = _store;
    if (store is! SqliteTrackRepository) return;
    try {
      final quarantined = await store.quarantineNativeEvent(
        trackId: trackId,
        eventId: eventId,
        errorType: error.runtimeType.toString(),
        failureCount: failures,
        payload: _quarantinePayload(sample),
      );
      if (!quarantined) return;
      await _acknowledgeCommitted(eventId, trackId: trackId);
      await _safeHealthEvent(
        trackId: trackId,
        type: 'native_event_quarantined',
        details: <String, Object?>{'errorType': error.runtimeType.toString()},
      );
    } on Object {
      // Not stored: the event stays in the native journal.
    }
  }

  static bool _isDeterministicPersistFailure(Object error) {
    if (error is ArgumentError || error is FormatException) return true;
    if (error is TypeError) return true;
    if (error is DatabaseException) {
      // CONSTRAINT, MISMATCH, TOOBIG and RANGE fail the same way every time;
      // BUSY, LOCKED, IOERR, FULL, READONLY and a closed database do not.
      final code = error.getResultCode();
      return code != null && const <int>{18, 19, 20, 25}.contains(code & 0xff);
    }
    return false;
  }

  /// The fix's own values for the quarantine row: what the native journal
  /// held, so dropping it there loses no raw evidence.
  static Map<String, Object?> _quarantinePayload(LocationSample sample) {
    // JSON has no NaN or infinity, and a value like that may be why the fix
    // could not be stored; keep it as text instead of losing the payload.
    Object? number(double? value) =>
        value == null || value.isFinite ? value : value.toString();
    return <String, Object?>{
      'eventId': sample.eventId,
      'trackId': sample.trackId,
      'latitude': number(sample.latitude),
      'longitude': number(sample.longitude),
      'altitude': number(sample.altitude),
      'horizontalAccuracy': number(sample.horizontalAccuracy),
      'verticalAccuracy': number(sample.verticalAccuracy),
      'speed': number(sample.speed),
      'speedAccuracy': number(sample.speedAccuracy),
      'heading': number(sample.heading),
      'headingAccuracy': number(sample.headingAccuracy),
      'timestamp': sample.capturedAt.millisecondsSinceEpoch,
      'nativeReceivedAt': sample.nativeReceivedAt?.millisecondsSinceEpoch,
      'provider': sample.provider,
      'isMocked': sample.isMocked,
      'captureGenerationId': sample.captureGenerationId,
      'stepCount': sample.stepCount,
    };
  }

  Future<void> _processLocation(LocationSample sample) async {
    final store = _RepositoryPointStore(_store);
    final track = await store.findActiveTrack();
    if (track == null || track.status != TrackStatus.active) {
      await _safeHealthEvent(
        type: 'location_without_active_track',
        details: const <String, Object?>{},
      );
      return;
    }
    final sourceTrackId = sample.trackId;
    if (sourceTrackId != null && sourceTrackId != track.id) {
      final settled = await _setAsideForeignLocation(
        sourceTrackId: sourceTrackId,
        sample: sample,
      );
      await _safeHealthEvent(
        trackId: track.id,
        type: 'location_track_mismatch',
        details: <String, Object?>{'setAside': settled},
      );
      final eventId = sample.eventId;
      if (eventId != null && settled) {
        await _acknowledgeCommitted(eventId, trackId: track.id);
      }
      return;
    }
    final effects = await _decideAndStore(sample, track, store);
    await effects.apply(inBatch: false);
  }

  /// Decides [sample] for [track] and stores it through [store], then
  /// returns what must follow its commit: health events, the
  /// acknowledgement, the point and status streams and the upload trigger
  /// (FLT-02). The state the next fix's decision depends on is updated here,
  /// so a batch can decide fix after fix inside one transaction.
  Future<_FixEffects> _decideAndStore(
    LocationSample sample,
    Track track,
    _PointStore store,
  ) async {
    final segmentId = track.currentSegmentId;
    if (segmentId == null) {
      throw StateError('Active track has no current segment.');
    }
    final previousRaw =
        store.recordsContinuity ? await store.findLastRawPoint(track.id) : null;
    // The newest point, when accepted and in this segment, is by definition
    // the newest accepted point of the segment (and of the track): no second
    // query while fixes are being accepted.
    final previousInSegment = previousRaw != null &&
            previousRaw.accepted &&
            previousRaw.segmentId == segmentId
        ? previousRaw
        : await store.findLastAcceptedPoint(
            track.id,
            segmentId: segmentId,
          );
    final previousAccepted =
        previousInSegment ?? await store.findLastAcceptedPoint(track.id);
    final policyEpoch = await _policyEpochFor(track.id, store);
    final recordsStops = store.recordsStops;
    final qualityPolicy = TrackingPolicyVersions.resolveQualityPolicy(
      policyEpoch?.qualityPolicyVersion ?? TrackingPolicyVersions.qualityPolicy,
    );
    final engine = qualityPolicy >= RouteDecisionEngine.policyVersion
        ? await _decisionEngineFor(
            track: track,
            segmentId: segmentId,
            policyEpoch: policyEpoch,
            store: store,
          )
        : null;
    // Quality policy 5 decides from the evidence the fix will store, so a
    // later decision from the stored row reaches the same answer.
    final capturedActivity = sample.capturedActivity ??
        _recentActivityFor(sample.capturedAt) ??
        const ActivitySnapshot.unknown();
    final decided = engine == null
        ? sample
        : RouteDecisionInputs.withActivity(sample, capturedActivity);
    StopContext? stopContext;
    DecisionStep? step;
    final FixQualityDecision decision;
    if (engine != null) {
      if (_stopActivitySourceFailed) {
        // Without activity evidence a stay fails open, as native capture does.
        _stopActivitySourceFailed = false;
        if (engine.activitySourceFailed(sample.capturedAt)) {
          _pendingStopRecordClose = true;
        }
      }
      step = engine.decide(
        decided,
        segmentId: segmentId,
        segmentStartedAt: _decisionEngineSegmentStartedAt,
        readings: decided.activityReadings,
        anchor: previousInSegment,
        syncAnchor: true,
      );
      decision = step.decision;
    } else {
      // A restart, a new gate or another route rebuilds the stop state, from
      // the open stop record when there is one.
      final openStop = recordsStops &&
              (!identical(_stopStateGate, _motionGate) ||
                  _stopStateTrackId != track.id)
          ? await store.findOpenTrackStop(track.id)
          : null;
      stopContext = _stopContextFor(
        track: track,
        policyEpoch: policyEpoch,
        sample: sample,
        anchor: previousInSegment,
        previousRaw: previousRaw,
        openStop: openStop,
      );
      decision = FixQualityPolicy(
        track.config,
        version: policyEpoch?.qualityPolicyVersion ??
            TrackingPolicyVersions.qualityPolicy,
      ).evaluate(
        sample: sample,
        previous: previousInSegment,
        now: _clock(),
        stop: stopContext,
      );
    }
    final continuityDecision = _classifyContinuity(
      track: track,
      sample: decided,
      quality: decision,
      previousAccepted: previousAccepted,
      previousRaw: previousRaw,
      currentSegmentId: segmentId,
      continuityPolicyVersion: policyEpoch?.continuityPolicyVersion ??
          TrackingPolicyVersions.continuityPolicy,
      policyEpoch: policyEpoch,
      stayExplainsGap: step?.stayExplainsGap,
      clockMovedBack: step?.clockMovedBack ?? false,
      impossibleJump: step?.impossibleJump ?? false,
    );
    final capturedMotionState =
        sample.capturedMotionState ?? _motionGate?.state ?? MotionState.unknown;
    final request = PointWriteRequest(
      trackId: track.id,
      sample: decided,
      activity: capturedActivity,
      motionState: capturedMotionState,
      accepted: decision.acceptedForGeometry,
      qualityFlags: decision.qualityFlags,
      rejectionReason: decision.rejectionReason,
      qualityPolicyVersion: decision.policyVersion,
    );
    final stopTransition = engine == null && decision.policyVersion >= 3
        ? _planStopTransition(
            context: stopContext,
            decision: decision,
            sample: sample,
            config: track.config,
            recordStops: recordsStops,
          )
        : null;
    var stopChange = engine == null
        ? stopTransition?.change
        : !recordsStops
            ? null
            : step!.stopChange;
    if (engine != null &&
        recordsStops &&
        stopChange == null &&
        _pendingStopRecordClose &&
        !engine.stayCurrent) {
      stopChange = const TrackStopClose(departure: false);
    }
    final appendResult = await store.append(
      request,
      continuityDecision,
      stopChange,
      segmentId,
    );
    final point = appendResult.point;
    if (stopChange is TrackStopClose && !stopChange.departure) {
      _pendingStopRecordClose = false;
    }
    if (engine != null) {
      engine.commit(step!, point, duplicate: appendResult.duplicate);
    } else {
      _updateStopState(
        context: stopContext,
        stored: point,
        anchor: previousInSegment,
        trackId: track.id,
        config: track.config,
        transition: stopTransition,
        duplicate: appendResult.duplicate,
      );
    }
    if (point.configurationEpochId != policyEpoch?.id) {
      // Another epoch covered this point; look it up again for the next fix.
      _policyEpoch = null;
    }
    final samplingProfile = switch (capturedMotionState) {
      MotionState.stationary => SamplingProfile.stationary,
      MotionState.moving => SamplingProfile.moving,
      MotionState.unknown =>
        _motionGate?.samplingProfile ?? SamplingProfile.moving,
    };
    final status = TrackerStatus(
      lifecycle: TrackerLifecycle.tracking,
      trackId: track.id,
      lastPointAt: point.capturedAt,
      motionState: capturedMotionState,
      samplingProfile: samplingProfile,
    );
    return _FixEffects(
      status: status,
      accepted: point.accepted && !appendResult.duplicate,
      apply: ({required bool inBatch}) async {
        final gap = appendResult.gap;
        if (gap != null) {
          await _safeHealthEvent(
            trackId: track.id,
            type: 'continuity_gap_recorded',
            details: <String, Object?>{
              'cause': gap.cause.name,
              'treatment': gap.treatment.name,
              'providerGapMs': gap.providerGap?.inMilliseconds,
              'rawReceiptGapMs': gap.rawReceiptGap?.inMilliseconds,
              'continuityPolicyVersion': gap.continuityPolicyVersion,
            },
          );
        }
        // Keyed, so the replay of a fix committed before a crash adds none twice.
        await _recordJournaledProfileTransitions(track.id, sample);
        _lastCommittedAt = _clock();
        _committedSinceUploadTick = true;
        final eventId = sample.eventId;
        if (eventId != null) {
          await _acknowledgeCommitted(eventId, trackId: track.id);
        }
        if (!_pointController.isClosed) _pointController.add(point);
        _latestPoint = point;
        if (point.accepted) {
          _firstFixTimer?.cancel();
          _firstFixTimer = null;
          _fixState = TrackingFixState.healthy;
          _lastAcceptedAt = point.capturedAt;
        }
        _emitStatus(
          TrackerStatus(
            lifecycle: status.lifecycle,
            trackId: status.trackId,
            lastPointAt: status.lastPointAt,
            motionState: status.motionState,
            samplingProfile: status.samplingProfile,
            motionEvidence: _currentStatus.motionEvidence,
          ),
        );
        if (!inBatch &&
            point.accepted &&
            !appendResult.duplicate &&
            _batchUploader != null) {
          final updated = await _store.getTrack(track.id);
          if (updated != null &&
              crossesUploadThreshold(
                acceptedBefore: updated.acceptedPointCount - 1,
                acceptedAfter: updated.acceptedPointCount,
                batchPointCount: track.config.batchPointCount,
              )) {
            unawaited(_triggerUpload(track.id));
          }
        }
      },
    );
  }

  /// Stop-hold state for [sample] under quality policies 2 and 3, or null
  /// when the route is evaluated without the hold.
  ///
  /// Activity readings are merged into the fix timeline in evidence order, so
  /// a replayed backlog is judged by the evidence of its own time rather than
  /// by readings that arrived while it waited.
  StopContext? _stopContextFor({
    required Track track,
    required TrackingConfigurationEpoch? policyEpoch,
    required LocationSample sample,
    required TrackPoint? anchor,
    required TrackPoint? previousRaw,
    required TrackStop? openStop,
  }) {
    final gate = _motionGate;
    final qualityPolicy = TrackingPolicyVersions.resolveQualityPolicy(
      policyEpoch?.qualityPolicyVersion ?? TrackingPolicyVersions.qualityPolicy,
    );
    if (gate == null ||
        gate.policyVersion < 2 ||
        qualityPolicy < 2 ||
        track.config.captureIntent != RouteCaptureIntent.adaptive) {
      _clearStopSite();
      return null;
    }
    if (!identical(_stopStateGate, gate) || _stopStateTrackId != track.id) {
      final previousTrackId = _stopStateTrackId;
      if (previousTrackId != null && previousTrackId != track.id) {
        // Readings buffered for another route say nothing about this one.
        _pendingStopReadings.clear();
        _lastMovingEvidenceAt = null;
        _stopActivityEvidenceSeen = false;
        _latestChangeOnlyReading = null;
      }
      _stopStateGate = gate;
      _stopStateTrackId = track.id;
      _clearStopSite();
      if (qualityPolicy >= 3) {
        _restoreStopSite(
          track: track,
          anchor: anchor,
          previousRaw: previousRaw,
          openStop: openStop,
        );
      } else {
        _restoreStopState(
          gate,
          track: track,
          anchor: anchor,
          previousRaw: previousRaw,
        );
      }
    }
    final capturedAt = sample.capturedAt;
    // The buffer is kept in evidence order (_insertPendingStopReading).
    var due = 0;
    while (due < _pendingStopReadings.length &&
        !_pendingStopReadings[due].recordedAt!.isAfter(capturedAt)) {
      final reading = _pendingStopReadings[due++];
      _applyStopReading(gate, reading, reading.recordedAt!);
    }
    if (due > 0) _pendingStopReadings.removeRange(0, due);
    final attached = sample.capturedActivity;
    if (attached != null && attached.recordedAt != null) {
      _applyStopReading(gate, attached, capturedAt);
    }
    gate.evaluate(capturedAt);
    if (qualityPolicy < 3) {
      final run = _stopOutsideRun?.trackId == track.id ? _stopOutsideRun : null;
      return StopContext(
        stillEpisodeActive: gate.stillEpisodeActive,
        outsideRunStartedAt: run?.startedAt,
        outsideRunFarthestMeters: run?.farthestMeters ?? 0,
      );
    }

    final segmentId = track.currentSegmentId;
    if (_stopActivitySourceFailed) {
      // Without activity evidence a stay fails open, as native capture does.
      _stopActivitySourceFailed = false;
      if (_stopSite case final site?) {
        if (site.recordOpen) _pendingStopRecordClose = true;
        _clearStopSite();
        gate.endStillEpisode(capturedAt);
      }
    }
    if (_stopSite case final site?
        when site.trackId != track.id || site.segmentId != segmentId) {
      _clearStopSite();
    }
    if (_dwellRunSegmentId != segmentId) {
      _dwellRun.reset();
      _dwellRunSegmentId = segmentId;
    }
    final movingAt = _lastMovingEvidenceAt;
    final evidence = _currentFixEvidence = _fixEvidence(sample, gate);
    if (_stopSite == null && anchor != null && segmentId != null) {
      if (gate.stillEpisodeActive || evidence == _FixEvidence.quiet) {
        // A stay begins where the movement ended: the later of the last
        // route point and the last moving evidence.
        var startedAt = anchor.capturedAt;
        final stillSince = gate.stillEpisodeStartedAt;
        final endOfMovement = gate.stillEpisodeActive ? stillSince : movingAt;
        if (endOfMovement != null && endOfMovement.isAfter(startedAt)) {
          startedAt = endOfMovement;
        }
        if (startedAt.isAfter(capturedAt)) startedAt = capturedAt;
        _stopSite = _ActiveStopSite(
          trackId: track.id,
          segmentId: segmentId,
          anchor: StopSiteAnchor(
            latitude: anchor.latitude,
            longitude: anchor.longitude,
            sigmaMeters: _stopSigmaOf(anchor, track.config),
          ),
          anchorFix: DwellFix(
            latitude: anchor.latitude,
            longitude: anchor.longitude,
            sigmaMeters: _stopSigmaOf(anchor, track.config),
            capturedAt: anchor.capturedAt,
          ),
          anchorPointId: anchor.id,
          startedAt: startedAt,
        );
        _stopOutsideRun = null;
      }
    }
    final site = _stopSite;
    if (site != null && gate.stillEpisodeActive) site.stillSeen = true;
    final run = _stopOutsideRun?.trackId == track.id ? _stopOutsideRun : null;
    return StopContext(
      stillEpisodeActive: gate.stillEpisodeActive,
      site: site?.anchor,
      outsideRunStartedAt: run?.startedAt,
      outsideRunFarthestMeters: run?.farthestMeters ?? 0,
      outsideRunCount: run?.count ?? 0,
      movingEvidenceCurrent: site != null &&
          movingAt != null &&
          movingAt.isAfter(site.startedAt) &&
          capturedAt.difference(movingAt) <=
              StopSitePolicy.movingEvidenceWindow,
      stopRecognized: site != null && site.isStop,
      recentMovingReading: evidence == _FixEvidence.moving,
    );
  }

  /// Decides, before [sample] is stored, whether its stay becomes a stop and
  /// which stop record change to write with it.
  _StopTransition? _planStopTransition({
    required StopContext? context,
    required FixQualityDecision decision,
    required LocationSample sample,
    required TrackingConfig config,
    required bool recordStops,
  }) {
    final site = _stopSite;
    if (site == null || context?.site == null) {
      return _pendingStopRecordClose && recordStops
          ? const _StopTransition(change: TrackStopClose(departure: false))
          : null;
    }
    if (decision.acceptedForGeometry) {
      // A departure, or a moving fix ending a pause.
      if (!recordStops) return const _StopTransition();
      return _StopTransition(
        change: site.recordOpen
            ? const TrackStopClose(departure: true)
            : _recordEndedStay(site, sample, config, decision.policyVersion),
      );
    }
    if (site.recordOpen) {
      return _StopTransition(
        change: recordStops ? const TrackStopExtend() : null,
      );
    }
    if (site.isStop && !recordStops) return null;
    final stay = sample.capturedAt.difference(site.startedAt);
    if (stay < config.minimumStopDuration) return null;
    if (site.promoted) {
      // Recognised from accepted fixes alone: open its record around the
      // centre it already holds.
      return _StopTransition(
        change: recordStops
            ? _openStop(site, site.anchor, decision.policyVersion)
            : null,
      );
    }
    final members = <DwellFix>[
      site.anchorFix,
      ...site.insideFixes,
      if (decision.rejectionReason == FixQualityIssue.stationaryHold)
        DwellFix(
          latitude: sample.latitude,
          longitude: sample.longitude,
          sigmaMeters: MotionPolicyV2.sigmaMeters(
            horizontalAccuracy: sample.horizontalAccuracy,
            hasSpeedAccuracy: sample.speedAccuracy != null,
            hasVerticalAccuracy: sample.verticalAccuracy != null,
            fallbackAccuracyMeters: config.maximumAcceptedAccuracyMeters,
          ),
          capturedAt: sample.capturedAt,
        ),
    ];
    if (!site.stillSeen && !_isDwell(members, stay, config)) return null;
    final centre = DwellRun.centreOf(members);
    return _StopTransition(
      promote: centre,
      change:
          recordStops ? _openStop(site, centre, decision.policyVersion) : null,
    );
  }

  /// The stop a pause ending at [departure] was, if any: one that, the time
  /// until [departure] included, lasted the dwell time without net progress.
  /// The provider may send no fixes while the device stays put, so a stay's
  /// length can be known only once it ends. Only a departure fix still at
  /// the place shows the device stayed through such a silence.
  static TrackStopRecord? _recordEndedStay(
    _ActiveStopSite site,
    LocationSample departure,
    TrackingConfig config,
    int policyVersion,
  ) {
    final lastHeldAt = site.lastHeldAt;
    if (lastHeldAt == null) return null;
    final stay = departure.capturedAt.difference(site.startedAt);
    if (stay < config.minimumStopDuration) return null;
    final members = <DwellFix>[site.anchorFix, ...site.insideFixes];
    if (!site.isStop && !_isDwell(members, stay, config)) return null;
    final centre = site.promoted ? site.anchor : DwellRun.centreOf(members);
    final distance = TrackGeodesy.sphericalHaversineMeters(
      centre.latitude,
      centre.longitude,
      departure.latitude,
      departure.longitude,
    );
    final radius = MotionPolicyV2.holdRadiusMeters(
      anchorSigmaMeters: centre.sigmaMeters,
      fixSigmaMeters: MotionPolicyV2.sigmaMeters(
        horizontalAccuracy: departure.horizontalAccuracy,
        hasSpeedAccuracy: departure.speedAccuracy != null,
        hasVerticalAccuracy: departure.verticalAccuracy != null,
        fallbackAccuracyMeters: config.maximumAcceptedAccuracyMeters,
      ),
    );
    if (distance > radius) return null;
    return TrackStopRecord(
      kind: site.stillSeen ? TrackStopKind.still : TrackStopKind.dwell,
      latitude: centre.latitude,
      longitude: centre.longitude,
      centreSigmaMeters: centre.sigmaMeters,
      radiusMeters: MotionPolicyV2.holdRadiusMeters(
        anchorSigmaMeters: centre.sigmaMeters,
        fixSigmaMeters: centre.sigmaMeters,
      ),
      startedAt: site.startedAt,
      lastSeenAt: lastHeldAt,
      evidenceCount: site.heldCount,
      qualityPolicyVersion: policyVersion,
      firstSequence: site.firstHeldSequence,
      lastSequence: site.lastHeldSequence,
      arrivalPointId: site.anchorPointId,
    );
  }

  static TrackStopOpen _openStop(
    _ActiveStopSite site,
    StopSiteAnchor centre,
    int policyVersion,
  ) =>
      TrackStopOpen(
        kind: site.stillSeen ? TrackStopKind.still : TrackStopKind.dwell,
        latitude: centre.latitude,
        longitude: centre.longitude,
        centreSigmaMeters: centre.sigmaMeters,
        radiusMeters: MotionPolicyV2.holdRadiusMeters(
          anchorSigmaMeters: centre.sigmaMeters,
          fixSigmaMeters: centre.sigmaMeters,
        ),
        startedAt: site.startedAt,
        qualityPolicyVersion: policyVersion,
        firstSequence: site.firstHeldSequence,
        arrivalPointId: site.anchorPointId,
        priorEvidenceCount: site.heldCount,
      );

  /// Whether [members], over a stay of [stay], made no net progress.
  static bool _isDwell(
      List<DwellFix> members, Duration stay, TrackingConfig config) {
    if (members.length < 2) return false;
    final span = members.last.capturedAt.difference(members.first.capturedAt);
    if (span >= config.minimumStopDuration) {
      return DwellRun.progressSpeedMetersPerSecond(members) <=
          StopSitePolicy.dwellMaximumTrendSpeedMetersPerSecond;
    }
    final net = TrackGeodesy.sphericalHaversineMeters(
      members.first.latitude,
      members.first.longitude,
      members.last.latitude,
      members.last.longitude,
    );
    return net / (stay.inMilliseconds / 1000) <=
        StopSitePolicy.dwellMaximumTrendSpeedMetersPerSecond;
  }

  /// Applies an activity reading to [gate] and remembers the newest moving
  /// evidence for quality policy 3.
  void _applyStopReading(
    MotionGate gate,
    ActivitySnapshot reading,
    DateTime at,
  ) {
    gate.add(reading, at);
    final recordedAt = reading.recordedAt;
    if (recordedAt == null) return;
    _stopActivityEvidenceSeen = true;
    if (reading.source == MotionPolicyV2.coreMotionSource) {
      final latest = _latestChangeOnlyReading?.recordedAt;
      if (latest == null || recordedAt.isAfter(latest)) {
        _latestChangeOnlyReading = reading;
      }
    }
    if (!StopSitePolicy.isMovingEvidence(
      reading,
      movingConfidenceThreshold: gate.config.movingConfidenceThreshold,
    )) {
      return;
    }
    final latest = _lastMovingEvidenceAt;
    if (latest == null || recordedAt.isAfter(latest)) {
      _lastMovingEvidenceAt = recordedAt;
    }
  }

  /// Whether [sample] moves, is quiet, or carries no evidence either way.
  ///
  /// A fix moves with a measured Doppler speed, a moving reading in the last
  /// [StopSitePolicy.quietWindow], or a current Core Motion moving state (iOS
  /// reports changes only). A precise near-zero Doppler speed makes it quiet
  /// whatever the readings. Otherwise it is quiet when activity evidence
  /// exists for the route or its Doppler speed is precise, and its evidence
  /// is unknown, as without Activity Recognition.
  _FixEvidence _fixEvidence(LocationSample sample, MotionGate gate) {
    final capturedAt = sample.capturedAt;
    if (StopSitePolicy.showsMovement(
      speed: sample.speed,
      speedAccuracy: sample.speedAccuracy,
    )) {
      return _FixEvidence.moving;
    }
    // A precise near-zero Doppler speed outranks a reading from seconds ago:
    // the device has just stopped.
    if (StopSitePolicy.dopplerShowsStillness(
      speed: sample.speed,
      speedAccuracy: sample.speedAccuracy,
    )) {
      return _FixEvidence.quiet;
    }
    final movingAt = _lastMovingEvidenceAt;
    if (movingAt != null &&
        capturedAt.difference(movingAt) <= StopSitePolicy.quietWindow) {
      return _FixEvidence.moving;
    }
    final changeOnly = _latestChangeOnlyReading;
    if (changeOnly != null &&
        StopSitePolicy.isMovingEvidence(
          changeOnly,
          movingConfidenceThreshold: gate.config.movingConfidenceThreshold,
        )) {
      return _FixEvidence.moving;
    }
    final speedAccuracy = sample.speedAccuracy;
    final preciseDoppler = sample.speed != null &&
        speedAccuracy != null &&
        speedAccuracy >= 0 &&
        speedAccuracy <= StopSitePolicy.movingDopplerMaximumSpeedAccuracy;
    return _stopActivityEvidenceSeen || preciseDoppler
        ? _FixEvidence.quiet
        : _FixEvidence.unknown;
  }

  void _clearStopSite() {
    _stopSite = null;
    _stopOutsideRun = null;
    _dwellRun.reset();
  }

  /// Without activity evidence, the configured duration of confined fixes with no
  /// net progress make a stop; its fixes until then stay in the route.
  void _trackFallbackDwell(
    TrackPoint stored,
    String trackId,
    TrackingConfig config,
  ) {
    if (_currentFixEvidence != _FixEvidence.unknown) {
      _dwellRun.reset();
      return;
    }
    _dwellRun.add(
      DwellFix(
        latitude: stored.latitude,
        longitude: stored.longitude,
        sigmaMeters: _stopSigmaOf(stored, config),
        capturedAt: stored.capturedAt,
      ),
    );
    final dwell = _dwellRun.dwellAnchor(
      minimumDuration: config.minimumStopDuration,
    );
    if (dwell == null) return;
    final first = _dwellRun.fixes.first;
    _dwellRun.reset();
    _stopSite = _ActiveStopSite(
      trackId: trackId,
      segmentId: stored.segmentId,
      anchor: dwell,
      anchorFix: DwellFix(
        latitude: dwell.latitude,
        longitude: dwell.longitude,
        sigmaMeters: dwell.sigmaMeters,
        capturedAt: first.capturedAt,
      ),
      anchorPointId: stored.id,
      startedAt: first.capturedAt,
    )..promoted = true;
    _stopOutsideRun = null;
  }

  /// Restores a quality-policy-3 stay that stored evidence proves was current,
  /// after a restart or a new [MotionGate].
  ///
  /// An open stop record restores the stop with its own centre. Otherwise a
  /// newest stored fix that was held restores a pause around [anchor], the
  /// last accepted point.
  void _restoreStopSite({
    required Track track,
    required TrackPoint? anchor,
    required TrackPoint? previousRaw,
    required TrackStop? openStop,
  }) {
    if (openStop != null && openStop.segmentId == track.currentSegmentId) {
      final centre = DwellFix(
        latitude: openStop.latitude,
        longitude: openStop.longitude,
        sigmaMeters: openStop.centreSigmaMeters,
        capturedAt: openStop.startedAt,
      );
      _stopSite = _ActiveStopSite(
        trackId: track.id,
        segmentId: openStop.segmentId,
        anchor: StopSiteAnchor(
          latitude: openStop.latitude,
          longitude: openStop.longitude,
          sigmaMeters: openStop.centreSigmaMeters,
        ),
        anchorFix: centre,
        anchorPointId: openStop.arrivalPointId,
        startedAt: openStop.startedAt,
      )
        ..stillSeen = openStop.kind == TrackStopKind.still
        ..promoted = true
        ..recordOpen = true
        ..firstHeldSequence = openStop.firstSequence
        ..lastHeldSequence = openStop.lastSequence
        ..lastHeldAt = openStop.lastSeenAt
        ..heldCount = openStop.evidenceCount;
      return;
    }
    final raw = previousRaw;
    if (raw == null ||
        anchor == null ||
        raw.accepted ||
        raw.segmentId != track.currentSegmentId ||
        raw.sequence <= anchor.sequence ||
        (!_isStopHoldReason(raw.rejectionReason) &&
            raw.qualityFlags & TrackPointQualityFlag.duringStop == 0)) {
      return;
    }
    _stopSite = _ActiveStopSite(
      trackId: track.id,
      segmentId: raw.segmentId,
      anchor: StopSiteAnchor(
        latitude: anchor.latitude,
        longitude: anchor.longitude,
        sigmaMeters: _stopSigmaOf(anchor, track.config),
      ),
      anchorFix: DwellFix(
        latitude: anchor.latitude,
        longitude: anchor.longitude,
        sigmaMeters: _stopSigmaOf(anchor, track.config),
        capturedAt: anchor.capturedAt,
      ),
      anchorPointId: anchor.id,
      startedAt: raw.capturedAt,
    )
      ..firstHeldSequence = raw.sequence
      ..lastHeldSequence = raw.sequence
      ..lastHeldAt = raw.capturedAt
      ..heldCount = 1;
    if (raw.rejectionReason == FixQualityIssue.stationaryOutlier) {
      _stopOutsideRun = _StopOutsideRun(
        trackId: track.id,
        startedAt: raw.capturedAt,
        farthestMeters: _metersBetween(anchor, raw),
      );
    }
  }

  static double _stopSigmaOf(TrackPoint point, TrackingConfig config) =>
      MotionPolicyV2.sigmaMeters(
        horizontalAccuracy: point.horizontalAccuracy,
        hasSpeedAccuracy: point.speedAccuracy != null,
        hasVerticalAccuracy: point.verticalAccuracy != null,
        fallbackAccuracyMeters: config.maximumAcceptedAccuracyMeters,
      );

  /// Restores a still episode that stored stop-hold evidence proves was
  /// current, after a restart or a new [MotionGate].
  void _restoreStopState(
    MotionGate gate, {
    required Track track,
    required TrackPoint? anchor,
    required TrackPoint? previousRaw,
  }) {
    final raw = previousRaw;
    if (raw == null ||
        anchor == null ||
        raw.accepted ||
        raw.segmentId != track.currentSegmentId ||
        raw.sequence <= anchor.sequence ||
        !_isStopHoldReason(raw.rejectionReason)) {
      return;
    }
    gate.restoreStillEpisode(raw.capturedAt);
    if (raw.rejectionReason == FixQualityIssue.stationaryOutlier) {
      _stopOutsideRun = _StopOutsideRun(
        trackId: track.id,
        startedAt: raw.capturedAt,
        farthestMeters: _metersBetween(anchor, raw),
      );
    }
  }

  /// Advances the stop-hold state after [stored] committed.
  void _updateStopState({
    required StopContext? context,
    required TrackPoint stored,
    required TrackPoint? anchor,
    required String trackId,
    required TrackingConfig config,
    required _StopTransition? transition,
    required bool duplicate,
  }) {
    if (context == null) return;
    if ((stored.qualityPolicyVersion ?? 0) >= 3) {
      // A replayed event was decided, and its stay updated, when it was
      // first stored.
      if (duplicate) return;
      _updateStopSite(
        context: context,
        stored: stored,
        trackId: trackId,
        config: config,
        transition: transition,
      );
      return;
    }
    if (!stored.accepted) {
      if (stored.rejectionReason == FixQualityIssue.stationaryOutlier &&
          anchor != null) {
        final run =
            _stopOutsideRun?.trackId == trackId ? _stopOutsideRun : null;
        _stopOutsideRun = _StopOutsideRun(
          trackId: trackId,
          startedAt: run?.startedAt ?? stored.capturedAt,
          farthestMeters: math.max(
            run?.farthestMeters ?? 0,
            _metersBetween(anchor, stored),
          ),
        );
      } else if (stored.rejectionReason == FixQualityIssue.stationaryHold) {
        _stopOutsideRun = null;
      }
      return;
    }
    _stopOutsideRun = null;
    // An accepted fix while the episode was current confirmed a departure.
    if (context.stillEpisodeActive && anchor != null) {
      _motionGate?.endStillEpisode(stored.capturedAt);
    }
  }

  /// Quality policy 3: ends the stay on an accepted fix, records held
  /// evidence, tracks the outside run, and promotes the stay to a stop as
  /// [transition] planned.
  void _updateStopSite({
    required StopContext context,
    required TrackPoint stored,
    required String trackId,
    required TrackingConfig config,
    required _StopTransition? transition,
  }) {
    final site = _stopSite;
    if (site == null || context.site == null) {
      if (stored.accepted) _trackFallbackDwell(stored, trackId, config);
      return;
    }
    if (stored.accepted) {
      // A departure, or a moving fix ending a pause.
      _clearStopSite();
      _motionGate?.endStillEpisode(stored.capturedAt);
      return;
    }
    site
      ..heldCount += 1
      ..firstHeldSequence ??= stored.sequence
      ..lastHeldSequence = stored.sequence
      ..lastHeldAt = stored.capturedAt;
    if (stored.rejectionReason == FixQualityIssue.stationaryHold) {
      site.addInsideFix(
        DwellFix(
          latitude: stored.latitude,
          longitude: stored.longitude,
          sigmaMeters: _stopSigmaOf(stored, config),
          capturedAt: stored.capturedAt,
        ),
      );
      _stopOutsideRun = null;
    } else if (stored.rejectionReason == FixQualityIssue.stationaryOutlier) {
      final run = _stopOutsideRun?.trackId == trackId ? _stopOutsideRun : null;
      _stopOutsideRun = _StopOutsideRun(
        trackId: trackId,
        startedAt: run?.startedAt ?? stored.capturedAt,
        farthestMeters: math.max(
          run?.farthestMeters ?? 0,
          TrackGeodesy.sphericalHaversineMeters(
            site.anchor.latitude,
            site.anchor.longitude,
            stored.latitude,
            stored.longitude,
          ),
        ),
        count: (run?.count ?? 0) + 1,
      );
    }
    final centre = transition?.promote;
    if (centre != null) {
      // The stay is a stop: hold around its robust centre from now on.
      site
        ..promoted = true
        ..anchor = centre;
      _stopOutsideRun = null;
    }
    if (transition?.change is TrackStopOpen) site.recordOpen = true;
  }

  static bool _isStopHoldReason(String? reason) =>
      reason == FixQualityIssue.stationaryHold ||
      reason == FixQualityIssue.stationaryOutlier;

  static double _metersBetween(TrackPoint from, TrackPoint to) =>
      TrackGeodesy.sphericalHaversineMeters(
        from.latitude,
        from.longitude,
        to.latitude,
        to.longitude,
      );

  /// The epoch that covers [trackId]'s next point, cached per track.
  ///
  /// Policy versions come from this epoch so a package upgrade never
  /// reinterprets a route that is already recording. Repositories without
  /// [ActiveConfigurationEpochRepository] are evaluated under the current
  /// versions.
  Future<TrackingConfigurationEpoch?> _policyEpochFor(
    String trackId, [
    _PointStore? store,
  ]) async {
    final cached = _policyEpoch;
    if (cached != null && cached.trackId == trackId) return cached;
    if (store != null) {
      if (!store.recordsEpochs) return null;
      return _policyEpoch = await store.activeConfigurationEpoch(trackId);
    }
    if (_store case final ActiveConfigurationEpochRepository epochs) {
      return _policyEpoch = await epochs.activeConfigurationEpoch(trackId);
    }
    return null;
  }

  TrackingContinuityDecision? _classifyContinuity({
    required Track track,
    required LocationSample sample,
    required FixQualityDecision quality,
    required TrackPoint? previousAccepted,
    required TrackPoint? previousRaw,
    required String currentSegmentId,
    required int continuityPolicyVersion,
    required TrackingConfigurationEpoch? policyEpoch,
    bool? stayExplainsGap,
    bool clockMovedBack = false,
    bool impossibleJump = false,
  }) =>
      ContinuityGapDetector.detect(
        config: track.config,
        trackId: track.id,
        sample: sample,
        quality: quality,
        previousAccepted: previousAccepted,
        previousRaw: previousRaw,
        currentSegmentId: currentSegmentId,
        continuityPolicyVersion: continuityPolicyVersion,
        policyEpoch: policyEpoch,
        fallbackLifecycle: (_batchStatus ?? _currentStatus).lifecycle,
        fallbackSamplingProfile:
            (_batchStatus ?? _currentStatus).samplingProfile,
        stayExplainsGap: stayExplainsGap,
        clockMovedBack: clockMovedBack,
        impossibleJump: impossibleJump,
      );

  /// Quality policy 5's decision engine for [track]'s segment [segmentId],
  /// rebuilt from the stored tail of the segment after a restart, a new
  /// segment or a configuration epoch.
  Future<RouteDecisionEngine> _decisionEngineFor({
    required Track track,
    required String segmentId,
    required TrackingConfigurationEpoch? policyEpoch,
    required _PointStore store,
  }) async {
    final current = _decisionEngine;
    if (current != null &&
        _decisionEngineTrackId == track.id &&
        _decisionEngineSegmentId == segmentId &&
        _decisionEngineEpochId == policyEpoch?.id) {
      return current;
    }
    final engine =
        RouteDecisionEngine(policyEpoch?.resolvedConfig ?? track.config);
    DateTime? segmentStartedAt;
    if (store.recordsDecisionTails) {
      final tail = await store.decisionTail(track.id, segmentId: segmentId);
      if (tail != null) {
        segmentStartedAt = tail.segmentStartedAt;
        if (tail.points.isNotEmpty) {
          engine.restore(
            tail: tail.points.map(RouteDecisionInputs.restoredFix).toList(),
            segmentId: segmentId,
            segmentStartedAt: tail.segmentStartedAt,
            openStop: store.recordsStops
                ? await store.findOpenTrackStop(track.id)
                : null,
          );
        }
      }
    }
    _decisionEngine = engine;
    _decisionEngineTrackId = track.id;
    _decisionEngineSegmentId = segmentId;
    _decisionEngineEpochId = policyEpoch?.id;
    _decisionEngineSegmentStartedAt = segmentStartedAt;
    return engine;
  }

  /// Keeps a fix that belongs to another route out of the current one, whose
  /// owner may be someone else. Its evidence is committed to
  /// `quarantined_native_events` under the route that captured it, and is
  /// deleted with that route. Returns whether the native journal may drop it.
  Future<bool> _setAsideForeignLocation({
    required String sourceTrackId,
    required LocationSample sample,
  }) async {
    // Nothing of an erased route may be kept.
    if (await _store.getTrack(sourceTrackId) == null) return true;
    final store = _store;
    final eventId = sample.eventId;
    if (store is! SqliteTrackRepository || eventId == null) return false;
    return store.quarantineNativeEvent(
      trackId: sourceTrackId,
      eventId: eventId,
      errorType: 'native_track_mismatch',
      failureCount: 1,
      payload: _quarantinePayload(sample),
    );
  }

  void _handleActivity(ActivitySnapshot activity) {
    _latestActivity = activity;
    final gate = _motionGate;
    if (gate != null && gate.policyVersion >= 2) {
      // Applied in evidence order when the fixes they precede are evaluated.
      if (activity.recordedAt != null) {
        _insertPendingStopReading(activity);
        if (_pendingStopReadings.length > _maximumPendingStopReadings) {
          final oldest = _pendingStopReadings.removeAt(0);
          _applyStopReading(gate, oldest, oldest.recordedAt!);
        }
      }
    } else {
      gate?.add(activity, activity.recordedAt ?? _clock());
    }
    if (!_activityController.isClosed) _activityController.add(activity);
    unawaited(_publishSessionSnapshot());
  }

  /// Keeps [_pendingStopReadings] ordered by evidence time as readings
  /// arrive, after any reading with the same time, so the buffer is never
  /// re-sorted. Under quality policy 5 nothing drains it, so it sits at its
  /// bound and a sort per reading was the dominant cost.
  void _insertPendingStopReading(ActivitySnapshot reading) {
    final recordedAt = reading.recordedAt!;
    final readings = _pendingStopReadings;
    var low = 0;
    var high = readings.length;
    while (low < high) {
      final middle = (low + high) >> 1;
      if (readings[middle].recordedAt!.isAfter(recordedAt)) {
        high = middle;
      } else {
        low = middle + 1;
      }
    }
    readings.insert(low, reading);
  }

  ActivitySnapshot? _recentActivityFor(DateTime capturedAt) {
    final recordedAt = _latestActivity.recordedAt;
    if (recordedAt == null) return null;
    final age = capturedAt.difference(recordedAt).abs();
    final threshold = _motionGate?.config.activityFreshnessThreshold ??
        const Duration(seconds: 45);
    return age <= threshold
        ? _latestActivity.evaluatedAt(capturedAt, threshold)
        : null;
  }

  /// Rebuilds the sampling-profile health events from the switches native
  /// code journaled with [sample], each keyed by its capture generation and
  /// arrival number, at the time the switch happened.
  Future<void> _recordJournaledProfileTransitions(
    String trackId,
    LocationSample sample,
  ) async {
    final transitions = sample.profileTransitions;
    final store = _store;
    if (!recordsDiagnostics ||
        transitions.isEmpty ||
        store is! KeyedHealthEventRepository) {
      return;
    }
    for (final transition in transitions) {
      try {
        await (store as KeyedHealthEventRepository).recordKeyedHealthEvent(
          key: 'profile:$trackId:${sample.captureGenerationId ?? ''}:'
              '${transition.sequence}',
          trackId: trackId,
          type: 'sampling_profile_changed',
          occurredAt: transition.at,
          details: <String, Object?>{
            'profile': transition.to.name,
            'from': transition.from.name,
            if (transition.reason != null) 'reason': transition.reason,
          },
        );
      } on Object {
        // Health logging must never break location capture.
      }
    }
  }

  /// Records a coordinate-free health event when native capture of a route
  /// switches between the moving and stationary profiles, so a field test can
  /// show how long a stop stayed stationary and why it left.
  void _recordSamplingProfileChange(TrackerStatus status) {
    final trackId = status.trackId;
    if (trackId == null ||
        status.lifecycle != TrackerLifecycle.tracking ||
        _journaledDecisionInputs) {
      return;
    }
    final previous = _nativeSamplingProfileTrackId == trackId
        ? _nativeSamplingProfile
        : null;
    _nativeSamplingProfileTrackId = trackId;
    _nativeSamplingProfile = status.samplingProfile;
    if (previous == null || previous == status.samplingProfile) return;
    unawaited(
      _safeHealthEvent(
        trackId: trackId,
        type: 'sampling_profile_changed',
        details: <String, Object?>{
          'profile': status.samplingProfile.name,
          if (status.profileTransitionReason != null)
            'reason': status.profileTransitionReason,
        },
      ),
    );
  }

  void _handleNativeStatus(TrackerStatus status) {
    if (status.lifecycle == TrackerLifecycle.paused ||
        status.lifecycle == TrackerLifecycle.idle) {
      _schedulePendingNativeUserActionRecovery();
    }
    if (status.trackId == null &&
        _currentStatus.lifecycle == TrackerLifecycle.tracking &&
        (status.lifecycle == TrackerLifecycle.idle ||
            status.lifecycle == TrackerLifecycle.paused)) {
      return;
    }
    final explicitlyCurrent =
        status.trackId != null && status.trackId == _currentStatus.trackId;
    final unscopedTransitionIsCurrent = status.trackId == null &&
        _currentStatus.lifecycle != TrackerLifecycle.tracking;
    if (status.lifecycle == TrackerLifecycle.failed ||
        status.lifecycle == TrackerLifecycle.interrupted ||
        ((status.lifecycle == TrackerLifecycle.paused ||
                status.lifecycle == TrackerLifecycle.idle) &&
            (explicitlyCurrent || unscopedTransitionIsCurrent))) {
      _acceptingLocations = false;
    }
    final trackId = status.trackId ?? _currentStatus.trackId;
    _recordSamplingProfileChange(status);
    _emitStatus(
      TrackerStatus(
        lifecycle: status.lifecycle,
        trackId: trackId,
        lastPointAt: status.lastPointAt ?? _currentStatus.lastPointAt,
        message: status.message,
        motionState: status.motionState,
        samplingProfile: status.samplingProfile,
        motionEvidence: status.motionEvidence ?? _currentStatus.motionEvidence,
        profileTransitionReason: status.profileTransitionReason,
        stepCoverage: status.stepCoverage,
      ),
    );
    final nativeTrackId = status.trackId;
    if (nativeTrackId != null &&
        (status.lifecycle == TrackerLifecycle.failed ||
            status.lifecycle == TrackerLifecycle.interrupted ||
            status.lifecycle == TrackerLifecycle.idle)) {
      unawaited(_persistNativeTerminalState(nativeTrackId, status));
    }
  }

  Future<void> _persistNativeTerminalState(
    String trackId,
    TrackerStatus nativeStatus,
  ) =>
      _serializeCommand(() async {
        final track = await _store.getTrack(trackId);
        if (track == null ||
            track.isTerminal ||
            track.status == TrackStatus.paused ||
            track.status == TrackStatus.interrupted) {
          return;
        }
        await _pointTail;
        await _drainPendingNativeLocations(trackId: trackId);
        await _store.interruptTrack(
          trackId,
          reason: 'native_${nativeStatus.lifecycle.name}',
        );
        _cancelBatchUploads(trackId);
        final persisted = await _store.getTrack(trackId);
        _emitStatus(
          TrackerStatus(
            lifecycle: nativeStatus.lifecycle == TrackerLifecycle.failed
                ? TrackerLifecycle.failed
                : TrackerLifecycle.interrupted,
            trackId: trackId,
            lastPointAt: persisted?.lastPointAt,
            message: nativeStatus.message,
            motionState: nativeStatus.motionState,
            samplingProfile: nativeStatus.samplingProfile,
            motionEvidence: nativeStatus.motionEvidence,
          ),
        );
      });

  void _emitStatus(TrackerStatus status) {
    _currentStatus = status;
    if (!_statusController.isClosed) _statusController.add(status);
    _sessionPublication = _publishSessionSnapshot();
  }

  /// The session snapshot the newest status is published with; never fails.
  Future<void> _sessionPublication = Future<void>.value();

  /// Publishes the session snapshot. [knownTrack] carries a current track
  /// the caller already has (possibly none); otherwise it is queried.
  Future<void> _publishSessionSnapshot({(Track?,)? knownTrack}) async {
    if (!_initialized || _disposed || _sessionController.isClosed) return;
    try {
      final readiness = _latestReadiness ??
          _readinessFrom(
            await _tracker.permissions(),
            _capabilityReport ?? await _tracker.capabilities(),
          );
      final known = knownTrack ?? _knownCurrentTrack;
      final currentTrack = known != null
          ? known.$1
          : await _store.findActiveTrack() ??
              await _store.findLatestPausedTrack();
      final snapshot = TrackingSessionSnapshot(
        revision: ++_sessionRevision,
        observedAt: _clock(),
        status: _currentStatus,
        currentTrack: currentTrack,
        activity: _latestActivity.evaluatedAt(
          _clock(),
          currentTrack?.config.activityFreshnessThreshold ??
              const Duration(seconds: 45),
        ),
        lastPoint: _latestPoint,
        fixState: _fixState,
        readiness: readiness,
        allowedActions: TrackingLifecycleActions.fromState(
          status: _currentStatus,
          currentTrack: currentTrack,
          readiness: readiness,
        ),
      );
      _currentSession = snapshot;
      _sessionController.add(snapshot);
    } on Object {
      // Snapshot publication is diagnostic/UI support and must not break an
      // in-flight lifecycle or location command.
    }
  }

  void _beginFixAcquisition(Track track) {
    _firstFixTimer?.cancel();
    if (track.acceptedPointCount > 0) {
      _fixState = TrackingFixState.healthy;
      _firstFixTimer = null;
      return;
    }
    _fixState = TrackingFixState.acquiringFix;
    _firstFixTimer = Timer(track.config.firstFixTimeout, () {
      if (_disposed || _currentStatus.trackId != track.id) return;
      if (_currentStatus.lifecycle != TrackerLifecycle.tracking &&
          _currentStatus.lifecycle != TrackerLifecycle.starting) {
        return;
      }
      _fixState = TrackingFixState.firstFixTimedOut;
      unawaited(
        _safeHealthEvent(
          trackId: track.id,
          type: 'first_fix_timeout',
          details: <String, Object?>{
            'timeoutMs': track.config.firstFixTimeout.inMilliseconds,
          },
        ),
      );
      unawaited(_publishSessionSnapshot());
    });
    _startHealthWatchdog(track.config);
    unawaited(_publishSessionSnapshot());
  }

  void _clearFixAcquisition() {
    _firstFixTimer?.cancel();
    _firstFixTimer = null;
    _fixState = TrackingFixState.idle;
    _healthWatchdogTimer?.cancel();
    _healthWatchdogTimer = null;
  }

  /// Arms a health deadline instead of a periodic snapshot.
  ///
  /// While fixes keep committing, the deadline only re-arms; the full health
  /// snapshot (several native calls) runs after a quiet interval, which is
  /// when staleness is worth reporting. Deadlines compare timestamps, because
  /// Dart timers can be delayed while the device sleeps.
  void _startHealthWatchdog(TrackingConfig config) {
    _healthWatchdogTimer?.cancel();
    final expected = config.movingInterval > config.stationaryInterval
        ? config.movingInterval
        : config.stationaryInterval;
    final interval = Duration(
      seconds: (expected.inSeconds * 2).clamp(30, 60),
    );
    final armedAt = _clock();
    // LBO-17: while native capture is stationary, fixes are expected to be
    // rare, so a quiet route is observed less often (doubling to four
    // minutes) instead of running several native calls every minute of a
    // long stop. Any commit, or leaving the stationary profile, restores the
    // normal interval.
    var observeEvery = interval;
    DateTime? lastObservedAt;
    void onDeadline() {
      _healthWatchdogTimer = null;
      final committed = _lastCommittedAt;
      final lastActivity =
          committed != null && committed.isAfter(armedAt) ? committed : armedAt;
      if (lastObservedAt != null && !lastActivity.isBefore(lastObservedAt!)) {
        observeEvery = interval;
      }
      final quiet = _clock().difference(lastActivity);
      if (quiet < interval) {
        observeEvery = interval;
        _healthWatchdogTimer = Timer(interval - quiet, onDeadline);
        return;
      }
      unawaited(_observeHealth().whenComplete(() {
        if (_disposed || _healthWatchdogTimer != null) return;
        lastObservedAt = _clock();
        final stationary =
            _currentStatus.samplingProfile == SamplingProfile.stationary;
        if (stationary) {
          final doubled = observeEvery * 2;
          observeEvery = doubled > _maximumStationaryHealthInterval
              ? _maximumStationaryHealthInterval
              : doubled;
        } else {
          observeEvery = interval;
        }
        _healthWatchdogTimer = Timer(observeEvery, onDeadline);
      }));
    }

    _healthWatchdogTimer = Timer(interval, onDeadline);
  }

  Future<void> _observeHealth() async {
    try {
      await healthSnapshot();
    } on Object {
      // Observe-only watchdog failures never alter lifecycle state.
    }
  }

  void _scheduleBatchUploads(String trackId, TrackingConfig config) {
    final uploader = _batchUploader;
    if (uploader == null || config.batchMaxAge <= Duration.zero) return;
    _batchUploadTimer?.cancel();
    _batchUploadTrackId = trackId;
    _committedSinceUploadTick = true;
    _batchUploadTimer = Timer.periodic(config.batchMaxAge, (_) {
      // LBO-17: nothing committed since the last tick means nothing new to
      // send; failed uploads are retried by the recovery loop instead.
      if (!_committedSinceUploadTick) return;
      _committedSinceUploadTick = false;
      unawaited(_triggerUpload(trackId));
    });
  }

  /// Whether a fix committed since the last periodic upload tick.
  var _committedSinceUploadTick = false;

  static const _maximumStationaryHealthInterval = Duration(minutes: 4);

  /// Retries leftover uploads while any exist.
  ///
  /// The delay doubles from [TrackingConfiguration.uploadRecoveryInterval]
  /// toward 15 minutes. An empty outbox stops the loop, so an idle client no
  /// longer wakes every 30 s; a failed upload or drain re-arms it. Per-track
  /// failures are also retried by the uploader's own backoff.
  void _startUploadRecoveryLoop([Duration? delay]) {
    if (_batchUploader == null || _disposed) return;
    final wait = delay ?? configuration.uploadRecoveryInterval;
    _uploadRecoveryTimer?.cancel();
    _uploadRecoveryTimer = Timer(wait, () async {
      _uploadRecoveryTimer = null;
      if (!await _triggerAllUploads()) return;
      final doubled = wait * 2;
      _startUploadRecoveryLoop(
        doubled > _maximumUploadRecoveryDelay
            ? _maximumUploadRecoveryDelay
            : doubled,
      );
    });
  }

  static const _maximumUploadRecoveryDelay = Duration(minutes: 15);

  Future<void> _triggerUpload(String trackId) async {
    final uploader = _batchUploader;
    if (uploader == null) return;
    try {
      await uploader.tryDrain(trackId);
    } catch (error) {
      await _safeHealthEvent(
        trackId: trackId,
        type: 'upload_failed',
        details: <String, Object?>{'error': error.toString()},
      );
      if (_uploadRecoveryTimer == null) _startUploadRecoveryLoop();
    }
  }

  /// Drains every pending upload; returns whether work remains possible.
  Future<bool> _triggerAllUploads() async {
    final uploader = _batchUploader;
    if (uploader == null) return false;
    try {
      return await uploader.tryDrainAll();
    } catch (error) {
      await _safeHealthEvent(
        type: 'upload_recovery_failed',
        details: <String, Object?>{'error': error.toString()},
      );
      return true;
    }
  }

  void _cancelBatchUploads(String trackId) {
    if (_batchUploadTrackId != trackId) return;
    _batchUploadTimer?.cancel();
    _batchUploadTimer = null;
    _batchUploadTrackId = null;
  }

  /// Acknowledges a committed native event, retrying earlier failures with it.
  ///
  /// Acknowledgement only frees native journal space; a failure never undoes
  /// the commit, so it is deferred rather than reported as a failed route.
  Future<void> _acknowledgeCommitted(
    String eventId, {
    required String trackId,
  }) async {
    final batch = _drainAcknowledgements;
    if (batch != null) {
      // Committed already; a journal drain acknowledges its page at once.
      batch.add(eventId);
      _drainAcknowledgementTrackId = trackId;
      return;
    }
    await _acknowledgeCommittedEvents(<String>[eventId], trackId: trackId);
  }

  /// Event IDs committed during a journal drain page, acknowledged together
  /// after the page (FLT-03): one native journal transaction per page instead
  /// of one per replayed fix. Null outside a drain.
  List<String>? _drainAcknowledgements;
  String? _drainAcknowledgementTrackId;

  /// Runs [drain] collecting the acknowledgements of the fixes it commits,
  /// then sends them in one call. Every collected event was committed
  /// before it was collected, so commit-before-ack holds.
  Future<void> _withDrainAcknowledgements(Future<void> Function() drain) async {
    if (_drainAcknowledgements != null) return drain();
    final collected = _drainAcknowledgements = <String>[];
    try {
      await drain();
    } finally {
      _drainAcknowledgements = null;
      final trackId = _drainAcknowledgementTrackId;
      _drainAcknowledgementTrackId = null;
      if (collected.isNotEmpty && trackId != null) {
        await _acknowledgeCommittedEvents(collected, trackId: trackId);
      }
    }
  }

  Future<void> _acknowledgeCommittedEvents(
    List<String> committed, {
    required String trackId,
  }) async {
    final eventIds = <String>[..._deferredAcknowledgements, ...committed];
    try {
      await _tracker
          .acknowledgeLocations(eventIds)
          .timeout(_acknowledgementTimeout);
    } on Object catch (error) {
      final firstFailure = _deferredAcknowledgements.isEmpty;
      _deferredAcknowledgements.addAll(committed);
      while (
          _deferredAcknowledgements.length > _maximumDeferredAcknowledgements) {
        // A dropped ID stays in the native journal; replay finds the event
        // already committed and acknowledges it then.
        _deferredAcknowledgements.remove(_deferredAcknowledgements.first);
      }
      if (firstFailure) {
        await _safeHealthEvent(
          trackId: trackId,
          type: 'native_acknowledgement_deferred',
          details: <String, Object?>{'errorType': error.runtimeType.toString()},
        );
      }
      return;
    }
    if (_deferredAcknowledgements.isNotEmpty) {
      final recovered = _deferredAcknowledgements.length;
      _deferredAcknowledgements.clear();
      await _safeHealthEvent(
        trackId: trackId,
        type: 'native_acknowledgement_recovered',
        details: <String, Object?>{'recoveredCount': recovered},
      );
    }
  }

  Future<void> _safeHealthEvent({
    String? trackId,
    required String type,
    Map<String, Object?>? details,
  }) async {
    // Diagnostics are recorded only in full detail.
    if (!recordsDiagnostics) return;
    try {
      await _store.recordHealthEvent(
        trackId: trackId,
        type: type,
        details: details,
      );
    } on Object {
      // Health logging must never break location capture.
    }
  }

  Future<void> _drainPendingNativeLocations({String? trackId}) async {
    final active = await _store.findActiveTrack();
    if (active == null || (trackId != null && active.id != trackId)) return;
    final tracker = _tracker as Object;
    if (tracker is PagedNativeLocationAdapter) {
      try {
        await _drainPagedNativeLocations(tracker);
        await _drainInitializationLocations();
        return;
      } on TrackingNativeException catch (error) {
        if (error.code != 'capability_unsupported') rethrow;
      }
    }

    final pending = <LocationSample>[...await _tracker.pendingLocations()];
    pending.addAll(_initializationLocations);
    _initializationLocations.clear();
    pending.sort((left, right) {
      final byTime = left.capturedAt.compareTo(right.capturedAt);
      if (byTime != 0) return byTime;
      return (left.eventId ?? '').compareTo(right.eventId ?? '');
    });
    final seenEventIds = <String>{};
    for (var start = 0; start < pending.length; start += _drainPageSize) {
      final end = math.min(start + _drainPageSize, pending.length);
      await _withDrainAcknowledgements(() async {
        for (final sample in pending.sublist(start, end)) {
          final eventId = sample.eventId;
          if (eventId != null && !seenEventIds.add(eventId)) continue;
          _queueLocation(sample);
        }
        await _pointTail;
      });
    }
  }

  /// Fixes replayed per acknowledgement when the journal is not paged.
  static const _drainPageSize = 100;

  Future<void> _drainPagedNativeLocations(
    PagedNativeLocationAdapter pagedTracker,
  ) async {
    final seenEventIds = <String>{};
    String? cursor;
    for (var pageIndex = 0; pageIndex < 1000; pageIndex += 1) {
      final page = await pagedTracker.pendingLocationPage(cursor: cursor);
      await _withDrainAcknowledgements(() async {
        for (final sample in page.events) {
          final eventId = sample.eventId;
          if (eventId != null && !seenEventIds.add(eventId)) continue;
          _queueLocation(sample);
        }
        await _pointTail;
      });
      if (!page.hasMore) return;
      final nextCursor = page.nextCursor;
      if (nextCursor == null || nextCursor == cursor) {
        throw const TrackingNativeException(
          code: 'native_journal_cursor_stalled',
          message: 'The native pending-location page cursor did not advance.',
        );
      }
      cursor = nextCursor;
    }
    throw const TrackingNativeException(
      code: 'native_journal_page_limit_exceeded',
      message: 'The native pending-location journal did not finish draining.',
    );
  }

  Future<void> _drainInitializationLocations() async {
    final pending = <LocationSample>[..._initializationLocations];
    _initializationLocations.clear();
    pending.sort((left, right) {
      final byTime = left.capturedAt.compareTo(right.capturedAt);
      if (byTime != 0) return byTime;
      return (left.eventId ?? '').compareTo(right.eventId ?? '');
    });
    for (final sample in pending) {
      _queueLocation(sample);
    }
    await _pointTail;
  }

  /// Records the step counts native status holds for [trackId], so the steps
  /// after the route's newest fix count: the final count of a generation
  /// that stopped (`stepFinal`, read after its last flush) and the running
  /// generation's count. Called before capture stops and again once it has
  /// stopped and drained. Each generation counts once, at its highest count,
  /// so repeating this adds nothing. Best effort: it never fails a lifecycle
  /// command.
  Future<void> _recordFinalSteps(String trackId) async {
    final store = _store;
    if (store is! RouteSummaryRepository) return;
    try {
      final status = await _tracker.runtimeState();
      final newest = store is ContinuityTrackRepository
          ? await (store as ContinuityTrackRepository).findLastRawPoint(trackId)
          : null;
      final summaries = store as RouteSummaryRepository;
      final belongs = status.trackId == trackId;
      final last = status.stepFinal;
      // A stopped native side may report no route; the final's generation
      // then has to be the route's newest.
      if (last != null &&
          (belongs ||
              status.trackId == null &&
                  newest?.captureGenerationId == last.captureGenerationId)) {
        await summaries.recordStepCount(
          trackId,
          captureGenerationId: last.captureGenerationId,
          stepCount: last.stepCount,
          coverage: last.coverage,
        );
      }
      final steps = status.stepCount;
      final generation =
          status.captureGenerationId ?? newest?.captureGenerationId;
      if (steps == null ||
          !belongs ||
          last != null && generation == last.captureGenerationId) {
        return;
      }
      await summaries.recordStepCount(
        trackId,
        captureGenerationId: generation,
        stepCount: steps,
        coverage: status.stepCoverage,
      );
    } on Object {
      // Steps are best effort; the route is recorded without them.
    }
  }

  /// The native step counter's count-free diagnostics, oldest first: when it
  /// registered, flushed, fell silent and was repaired, with no step counts
  /// or coordinates. Empty when the native side keeps none.
  @override
  Future<List<StepCounterDiagnostic>> stepCounterDiagnostics() async {
    await initialize();
    final tracker = _tracker as Object;
    if (!recordsDiagnostics || tracker is! StepCounterDiagnosticsAdapter) {
      return const <StepCounterDiagnostic>[];
    }
    try {
      return await tracker.stepCounterDiagnostics();
    } on Object {
      return const <StepCounterDiagnostic>[];
    }
  }

  /// Reviews [trackId] in the background once it has completed, when it
  /// was recorded under rules older than the review's; routes recorded under
  /// the current rules need none.
  void _scheduleReview(String trackId) {
    unawaited(
      RouteDetailService(_store)
          .ensureReviewed(trackId)
          .catchError((Object _) {}),
    );
  }

  Future<void> _waitUntilNativeStopped() async {
    for (var attempt = 0; attempt < 100; attempt += 1) {
      if (!await _tracker.isRunning()) return;
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    throw TimeoutException(
      'The native tracker did not stop within 5 seconds.',
      const Duration(seconds: 5),
    );
  }

  /// Runs [action], which aborts or erases [track], as a lifecycle command:
  /// the phone accepts it, no fix is stored behind it, and the session says
  /// what is left.
  Future<T> _endCaptureWith<T>(
    Track? track,
    Future<T> Function() action,
  ) =>
      _serializeCommand(() async {
        if (track == null || track.isTerminal) {
          await _pointTail;
          return action();
        }
        final accepting = _acceptingLocations;
        if (_currentStatus.trackId == track.id) _acceptingLocations = false;
        try {
          await _bindNativeCommandLease(track.id);
          final result = await action();
          _clearFixAcquisition();
          _cancelBatchUploads(track.id);
          if (await _store.findActiveTrack() == null) {
            _emitStatus(const TrackerStatus(lifecycle: TrackerLifecycle.idle));
          }
          return result;
        } on Object {
          final current = await _store.getTrack(track.id);
          if (current != null &&
              current.status == TrackStatus.active &&
              !await _tracker.isRunning()) {
            // The phone stopped before the action failed. Say so, instead of
            // showing a route that no longer records.
            await _store.interruptTrack(
              track.id,
              reason: 'privacy_action_incomplete',
            );
            _clearFixAcquisition();
            _emitStatus(TrackerStatus(
              lifecycle: TrackerLifecycle.interrupted,
              trackId: track.id,
              lastPointAt: current.lastPointAt,
            ));
          } else {
            _acceptingLocations = accepting;
          }
          rethrow;
        }
      });

  Future<T> _serializeCommand<T>(Future<T> Function() action) async {
    final previous = _commandTail;
    final completer = Completer<void>();
    _commandTail = completer.future;
    await previous.catchError((Object _) {});
    try {
      return await action();
    } finally {
      completer.complete();
      // The caller reads the session next, so it has to be current.
      await _sessionPublication;
    }
  }

  @override
  Future<TrackExportResult> exportTrack({
    required String trackId,
    required TrackExportFormat format,
    TrackExportOptions options = const TrackExportOptions(),
    String? fileName,
  }) =>
      _exportTrack(
        trackId: trackId,
        format: format,
        options: options,
        fileName: fileName,
      );

  Future<TrackExportResult> _exportTrack({
    required String trackId,
    required TrackExportFormat format,
    required TrackExportOptions options,
    String? fileName,
    TrackBundle? bundle,
  }) async {
    await initialize();
    await _pointTail;
    return _exports.exportTrack(
      trackId: trackId,
      format: format,
      options: _exportOptions(options),
      fileName: fileName,
      bundle: bundle,
    );
  }

  /// [options] as this client exports them: without rejected points and
  /// diagnostic properties unless it records diagnostics.
  TrackExportOptions _exportOptions(TrackExportOptions options) {
    if (recordsDiagnostics ||
        (!options.includeRejectedPoints &&
            !options.includeDiagnosticProperties)) {
      return options;
    }
    return TrackExportOptions(
      includePointProperties: options.includePointProperties,
      includeActivityMetadata: options.includeActivityMetadata,
      useUtcTimestamps: options.useUtcTimestamps,
      allowIncompleteTrackSnapshot: options.allowIncompleteTrackSnapshot,
      includeGeoJsonPointFeatures: options.includeGeoJsonPointFeatures,
      includeStops: options.includeStops,
      geometry: options.geometry,
      geometryContinuity: options.geometryContinuity,
    );
  }

  Future<Track?> getTrack(String trackId) async {
    await initialize();
    return _store.getTrack(trackId);
  }

  Future<TrackPage> listTrackPage(TrackQuery query) async {
    await initialize();
    final store = _store;
    if (store is PaginatedTrackRepository) {
      return (store as PaginatedTrackRepository).listTrackPage(query);
    }
    throw const TrackingNativeException(
      code: 'capability_unsupported',
      message: 'This track repository does not support paginated history.',
    );
  }

  Future<List<Track>> listTracks() async {
    await initialize();
    return _store.listTracks();
  }

  @override
  Future<void> deleteTrack(String trackId) async {
    await initialize();
    await _serializeCommand(() async {
      await _pointTail;
      await _store.deleteTrack(trackId);
      await _clearNativeTrackData(trackId);
    });
  }

  @override
  Future<TrackBundle> loadTrackBundle(String trackId) async {
    await initialize();
    return _store.loadTrackBundle(trackId);
  }

  /// Removes what the phone still keeps of a deleted route. Best effort: a
  /// fix left behind is dropped when the journal is next read.
  Future<void> _clearNativeTrackData(String trackId) async {
    final tracker = _tracker as Object;
    if (tracker is! TrackScopedNativeDataAdapter) return;
    try {
      await tracker.clearNativeTrackData(trackId);
    } on Object {
      // The route is already gone from the database.
    }
  }

  Future<LocationSample?> getLastNativeLocation() async {
    await initialize();
    return _tracker.lastLocation();
  }

  Future<bool> openAppSettings() async {
    await initialize();
    return _tracker.openAppSettings();
  }

  Future<TrackingSettingsResult> openSettings(
    TrackingSettingsDestination destination,
  ) async {
    await initialize();
    if (_tracker is TrackerSettingsAdapter) {
      final settingsAdapter = _tracker as TrackerSettingsAdapter;
      return settingsAdapter.openSettings(destination);
    }
    if (destination == TrackingSettingsDestination.application) {
      return TrackingSettingsResult(
        destination: destination,
        supported: true,
        opened: await _tracker.openAppSettings(),
      );
    }
    return TrackingSettingsResult(
      destination: destination,
      supported: false,
      opened: false,
      message: 'This tracker adapter does not expose settings actions.',
    );
  }

  Future<BatteryOptimizationState> batteryOptimizationState() async {
    await initialize();
    if (_tracker is TrackerSettingsAdapter) {
      final settingsAdapter = _tracker as TrackerSettingsAdapter;
      return settingsAdapter.batteryOptimizationState();
    }
    return const BatteryOptimizationState.unsupported();
  }

  Future<TrackingHealthSnapshot> healthSnapshot() async {
    await initialize();
    final protocol = _tracker is NativeProtocolAdapter
        ? await (_tracker as NativeProtocolAdapter).protocolInfo()
        : NativeTrackingProtocol.legacy();
    final observedAt = _clock();
    final status = await _tracker.runtimeState();
    final readiness = await checkReadiness();
    Map<String, Object?> nativeState = const <String, Object?>{};
    if (_tracker is NativeTrackingHealthAdapter) {
      nativeState =
          await (_tracker as NativeTrackingHealthAdapter).nativeHealthState();
    }
    Map<String, Object?> journal = const <String, Object?>{};
    if (_tracker is NativeJournalDiagnosticsAdapter) {
      journal = await (_tracker as NativeJournalDiagnosticsAdapter)
          .nativeJournalDiagnostic();
    }
    final rawStats = journal['stats'];
    final stats = rawStats is Map
        ? rawStats.map((key, value) => MapEntry(key.toString(), value))
        : const <String, Object?>{};
    final pendingEvents = (stats['pendingRows'] as num?)?.toInt() ??
        (nativeState['pendingLocationCount'] as num?)?.toInt();
    final pendingBytes = (stats['pendingPayloadBytes'] as num?)?.toInt();
    final providerState = providerStateForPermission(readiness.permissions);
    final issues = <TrackingHealthIssue>[
      for (final issue in readiness.issues)
        TrackingHealthIssue(
          code: issue.code,
          blocking: issue.blocking,
          message: issue.message,
        ),
      if (status.lifecycle == TrackerLifecycle.tracking &&
          _fixState == TrackingFixState.firstFixTimedOut)
        const TrackingHealthIssue(
          code: 'first_fix_timeout',
          blocking: false,
        ),
      if (status.lifecycle == TrackerLifecycle.tracking &&
          _lastNativeFixAt != null &&
          observedAt.difference(_lastNativeFixAt!) > const Duration(minutes: 3))
        const TrackingHealthIssue(code: 'native_fix_stale', blocking: false),
      if (journal['healthy'] == false &&
          journal['errorType'] != 'capability_unsupported')
        const TrackingHealthIssue(
          code: 'native_journal_unhealthy',
          blocking: true,
        ),
      if (journal['damagedJournalSetAsideAt'] != null)
        const TrackingHealthIssue(
          code: 'native_journal_repaired',
          blocking: false,
          message: 'A damaged native journal was replaced. Its readable fixes '
              'were kept; the damaged copy is deleted after 30 days.',
        ),
      if (_ownsRepository && await _replacedDamagedDatabase())
        const TrackingHealthIssue(
          code: 'route_database_replaced',
          blocking: false,
          message: 'The route database was damaged and a new one was started. '
              'The damaged file is kept on the phone for 30 days.',
        ),
      if (pendingEvents != null && pendingEvents >= 8000)
        const TrackingHealthIssue(
          code: 'native_queue_pressure',
          blocking: false,
        ),
    ];
    if (issues.any((issue) => issue.code == 'native_fix_stale')) {
      _fixState = TrackingFixState.stale;
    }
    final snapshot = TrackingHealthSnapshot(
      observedAt: observedAt,
      status: status,
      readiness: readiness,
      nativeProtocol: protocol,
      nativeServiceState:
          nativeState['actualState']?.toString() ?? status.lifecycle.name,
      providerState: providerState,
      fixState: _fixState,
      lastNativeFixAt:
          trackingHealthDate(nativeState['lastPointAt']) ?? _lastNativeFixAt,
      lastJournaledAt: _lastJournaledAt,
      lastCommittedAt: _lastCommittedAt,
      lastAcceptedAt: _lastAcceptedAt,
      pendingNativeEvents: pendingEvents,
      pendingNativeBytes: pendingBytes,
      issues: issues,
    );
    _currentHealth = snapshot;
    if (!_healthController.isClosed) _healthController.add(snapshot);
    return snapshot;
  }

  Future<TrackingDoctorReport> runSetupDoctor() async {
    final health = await healthSnapshot();
    final battery = await batteryOptimizationState();
    final findings = <TrackingDoctorFinding>[
      TrackingDoctorFinding(
        code: 'background_tracking_capability',
        severity: TrackingDoctorFindingSeverity.error,
        applicable: true,
        passed: health.readiness.capabilities.backgroundTracking,
        troubleshootingAnchor: '#troubleshooting',
      ),
      TrackingDoctorFinding(
        code: 'location_services',
        severity: TrackingDoctorFindingSeverity.error,
        applicable: true,
        passed: health.providerState != 'disabled',
        troubleshootingAnchor: '#location-permissions',
      ),
      TrackingDoctorFinding(
        code: 'always_location_permission',
        severity: TrackingDoctorFindingSeverity.error,
        applicable: true,
        passed: health.readiness.permissions.canTrackInBackground,
        troubleshootingAnchor: '#location-permissions',
      ),
      TrackingDoctorFinding(
        code: 'precise_location',
        severity: TrackingDoctorFindingSeverity.error,
        applicable: true,
        passed: health.readiness.permissions.preciseLocation,
        troubleshootingAnchor: '#location-permissions',
      ),
      TrackingDoctorFinding(
        code: 'native_journal',
        severity: TrackingDoctorFindingSeverity.error,
        applicable: health.nativeProtocol.supports(
          NativeTrackingCapabilities.nativeJournalDiagnostics,
        ),
        passed: !health.issues
            .any((issue) => issue.code == 'native_journal_unhealthy'),
        troubleshootingAnchor: '#troubleshooting',
      ),
      TrackingDoctorFinding(
        code: 'battery_optimization',
        severity: TrackingDoctorFindingSeverity.warning,
        applicable: battery.supported,
        passed: battery.isIgnoringBatteryOptimizations,
        troubleshootingAnchor: '#battery-optimization',
      ),
    ];
    return TrackingDoctorReport(observedAt: _clock(), findings: findings);
  }

  Future<TrackingSupportReport> createSupportReport() async {
    final health = await healthSnapshot();
    return TrackingSupportReport(
      createdAt: _clock(),
      protocolVersion: health.nativeProtocol.version,
      capabilities: health.nativeProtocol.capabilityCodes,
      health: health,
      batteryOptimization: await batteryOptimizationState(),
    );
  }

  Future<void> deleteExport(TrackExportResult result) async {
    await initialize();
    await _exports.deleteExport(result);
  }

  void _ensureNotDisposed() {
    if (_disposed) throw StateError('TrackingClient is disposed.');
  }

  /// Throws while a route is being recorded; nothing is closed then.
  Future<void> _requireDisposable() async {
    if (_initialized && await _tracker.isRunning()) {
      throw StateError('Pause or complete the active track before dispose().');
    }
  }

  Future<void> dispose() async {
    if (_disposed) return;
    await _requireDisposable();
    _disposed = true;
    _batchUploadTimer?.cancel();
    _uploadRecoveryTimer?.cancel();
    _firstFixTimer?.cancel();
    _healthWatchdogTimer?.cancel();
    _appLifecycle?.dispose();
    await _locationSubscription?.cancel();
    await _activitySubscription?.cancel();
    await _nativeStatusSubscription?.cancel();
    await _currentTrackSubscription?.cancel();
    await _pointTail;
    await _batchUploader?.dispose();
    await _tracker.dispose();
    await _repository?.close();
    await _statusController.close();
    await _activityController.close();
    await _pointController.close();
    await _sessionController.close();
    await _healthController.close();
  }
}

final class _OwnerBoundTrackingController
    implements
        TrackingTripController,
        TrackingDiagnosticsController,
        StepCounterDiagnosticsController,
        TrackingConfigurationController,
        TrackingGeometryController,
        TrackingQualityController,
        TrackingStopController,
        TrackingSummaryController,
        TrackingMapController,
        TrackingExportController,
        TrackingManagedExportController,
        TrackingPrivacyController {
  _OwnerBoundTrackingController(this._client, this._owner) {
    _sessionSubscription = _client.sessionStream.listen(
      (snapshot) {
        if (!_sessions.isClosed) _sessions.add(_sanitize(snapshot));
      },
      onError: _sessions.addError,
      onDone: _sessions.close,
    );
    final initial = _client.currentSession;
    if (initial != null) _sessions.add(_sanitize(initial));
    _client._onNativeUserAction = _afterNativeUserAction;
  }

  /// Does what the matching button of the host would have done after
  /// [action]: refresh lists and prepare the finished route's details.
  void _afterNativeUserAction(Track track, NativeUserActionType action) {
    if (_disposed || !_owner.owns(track)) return;
    if (action == NativeUserActionType.stop) {
      scheduleBackfill();
      _enqueuePreparation(<String>[track.id]);
    }
    _history.add(TrackHistoryEvent(
      kind: TrackHistoryChangeKind.updated,
      trackId: track.id,
    ));
  }

  final TrackingClient _client;
  TrackingOwner _owner;
  late final StreamSubscription<TrackingSessionSnapshot> _sessionSubscription;
  final StreamController<TrackingSessionSnapshot> _sessions =
      StreamController<TrackingSessionSnapshot>.broadcast();
  final StreamController<TrackHistoryEvent> _history =
      StreamController<TrackHistoryEvent>.broadcast();
  TrackingSessionSnapshot? _snapshot;
  Future<void>? _backfill;
  final List<String> _preparationQueue = <String>[];
  Future<void>? _preparation;
  final Map<String, Future<DerivedGeometryRun>> _cleaning =
      <String, Future<DerivedGeometryRun>>{};
  bool _disposed = false;
  String? _foreignConflictTrackId;
  String? _foreignConflictToken;

  @override
  TrackingHealthSnapshot get currentHealth {
    final health = _client.currentHealth;
    if (health == null) {
      throw StateError('Health is unavailable before initialization.');
    }
    return health;
  }

  @override
  Stream<TrackingHealthSnapshot> get healthStream => _client.healthStream;

  @override
  bool get isInitialized => _client.isInitialized;

  @override
  TrackingOwner get currentOwner => _owner;

  @override
  TrackerStatus get currentStatus => currentSession.status;

  @override
  ActivitySnapshot get currentActivity => currentSession.activity;

  @override
  TrackingSessionSnapshot get currentSession {
    final current = _snapshot;
    final source = _client.currentSession;
    if (source == null) {
      if (current != null) return current;
      throw StateError('The owner-bound controller is not initialized.');
    }
    // The stream delivers a snapshot a moment after it was published.
    if (current != null && current.revision >= source.revision) return current;
    return _sanitize(source);
  }

  TrackingSessionSnapshot _sanitize(TrackingSessionSnapshot source) {
    final track = source.currentTrack;
    if (track == null || _owner.owns(track)) {
      _foreignConflictTrackId = null;
      _foreignConflictToken = null;
      return _snapshot = source;
    }
    final liveForeign = track.status == TrackStatus.active ||
        track.status == TrackStatus.starting ||
        track.status == TrackStatus.stopping;
    final status = const TrackerStatus(lifecycle: TrackerLifecycle.idle);
    if (liveForeign && _foreignConflictTrackId != track.id) {
      _foreignConflictTrackId = track.id;
      _foreignConflictToken = const Uuid().v4();
    } else if (!liveForeign) {
      _foreignConflictTrackId = null;
      _foreignConflictToken = null;
    }
    final sanitized = TrackingSessionSnapshot(
      revision: source.revision,
      observedAt: source.observedAt,
      status: status,
      currentTrack: null,
      activity: const ActivitySnapshot.unknown(),
      lastPoint: null,
      fixState: TrackingFixState.idle,
      readiness: source.readiness,
      allowedActions: liveForeign
          ? const TrackingLifecycleActions(
              canStartNew: false,
              canPause: false,
              canResume: false,
              canComplete: false,
              commandInProgress: false,
            )
          : TrackingLifecycleActions.fromState(
              status: status,
              currentTrack: null,
              readiness: source.readiness,
            ),
      blockerCode: liveForeign ? 'owner_scope_conflict' : null,
      blockerRecoveryToken: liveForeign ? _foreignConflictToken : null,
    );
    return _snapshot = sanitized;
  }

  @override
  Stream<TrackingSessionSnapshot> get sessionStream =>
      Stream<TrackingSessionSnapshot>.multi(
        (controller) {
          final subscription = _sessions.stream.listen(
            controller.add,
            onError: controller.addError,
            onDone: controller.close,
          );
          final current = _snapshot;
          if (current != null) controller.add(current);
          controller.onCancel = subscription.cancel;
        },
        isBroadcast: true,
      );

  @override
  Stream<TrackHistoryEvent> get trackHistoryEvents => _history.stream;

  @override
  bool get supportsPagedHistory =>
      _client._repository is PaginatedTrackRepository;

  @override
  Stream<TrackerStatus> get statusStream =>
      sessionStream.map((snapshot) => snapshot.status);

  @override
  Stream<ActivitySnapshot> get activityStream =>
      sessionStream.map((snapshot) => snapshot.activity);

  @override
  Stream<TrackPoint> get pointStream => _client.pointStream
      .asyncMap((point) async =>
          await _ownedTrack(point.trackId) == null ? null : point)
      .where((point) => point != null)
      .cast<TrackPoint>();

  @override
  Stream<Track?> watchCurrentTrack() =>
      sessionStream.map((snapshot) => snapshot.currentTrack);

  @override
  Future<void> initialize() => _client.initialize();

  @override
  Future<TrackingCapabilityReport> capabilities() => _client.capabilities();

  @override
  Future<TrackingPermissionState> permissions({bool request = false}) =>
      _client.permissions(request: request);

  @override
  Future<TrackingReadiness> checkReadiness() => _client.checkReadiness();

  @override
  Future<TrackingReadiness> requestNextPermission() =>
      _client.requestNextPermission();

  @override
  Future<TrackingReadiness> acknowledgeReadinessEducation(String issueCode) =>
      _client.acknowledgeReadinessEducation(issueCode);

  @override
  Future<OwnerSwitchResult> switchOwner(
    TrackingOwner next, {
    OwnerSwitchPolicy policy = OwnerSwitchPolicy.rejectIfResumable,
  }) async {
    final previous = _owner;
    if (_sameOwner(previous, next)) {
      return OwnerSwitchResult(previous: previous, current: next);
    }
    final active = await _client._store.findActiveTrack();
    if (active != null) {
      if (!previous.owns(active)) {
        throw const TrackingOwnershipException(
          code: 'owner_scope_conflict',
          message:
              'A foreign active capture must be resolved before switching.',
        );
      }
      if (policy != OwnerSwitchPolicy.pauseAndPreserveCurrent) {
        throw TrackingConflictException(
          code: 'active_track_conflict',
          message: 'Pause the active route before switching owner scope.',
          trackId: active.id,
        );
      }
      await _client.pauseTrack(trackId: active.id, reason: 'owner_switched');
    }
    _owner = next;
    _client._bindOwner(next);
    final source = _client.currentSession;
    if (source != null && !_sessions.isClosed) _sessions.add(_sanitize(source));
    return OwnerSwitchResult(previous: previous, current: next);
  }

  @override
  Future<OwnerConflictResolutionResult> resolveOwnerConflict(
    OwnerConflictResolutionRequest request,
  ) async {
    if (!request.confirmed) {
      throw const TrackingOwnershipException(
        code: 'owner_conflict_resolution_not_confirmed',
        message: 'Owner-conflict resolution requires explicit confirmation.',
      );
    }
    final trackId = _foreignConflictTrackId;
    if (trackId == null) {
      return const OwnerConflictResolutionResult(
        disposition: OwnerConflictResolutionDisposition.alreadyResolved,
      );
    }
    if (request.conflictToken != _foreignConflictToken) {
      throw const TrackingConflictException(
        code: 'owner_conflict_token_stale',
        message: 'The owner-conflict confirmation is stale; refresh state.',
      );
    }
    final track = await _client._store.getTrack(trackId);
    if (track == null ||
        (track.status != TrackStatus.starting &&
            track.status != TrackStatus.active &&
            track.status != TrackStatus.stopping)) {
      _foreignConflictTrackId = null;
      _foreignConflictToken = null;
      final source = _client.currentSession;
      if (source != null) _sessions.add(_sanitize(source));
      return const OwnerConflictResolutionResult(
        disposition: OwnerConflictResolutionDisposition.alreadyResolved,
      );
    }
    await _client.pauseTrack(
      trackId: trackId,
      reason: 'owner_scope_resolved',
      operationId: request.operationId,
    );
    _foreignConflictTrackId = null;
    _foreignConflictToken = null;
    final source = _client.currentSession;
    if (source != null) _sessions.add(_sanitize(source));
    return const OwnerConflictResolutionResult(
      disposition: OwnerConflictResolutionDisposition.preservedPaused,
    );
  }

  TripRepository get _tripStore {
    final repository = _client._repository;
    if (repository is TripRepository) return repository as TripRepository;
    throw const TrackingStorageException(
      code: 'capability_unsupported',
      message: 'This repository does not support multi-day Trips.',
    );
  }

  QualityDiagnosticsRepository get _qualityStore {
    final repository = _client._repository;
    if (repository is QualityDiagnosticsRepository) {
      return repository as QualityDiagnosticsRepository;
    }
    throw const TrackingStorageException(
      code: 'capability_unsupported',
      message: 'This repository does not support quality diagnostics.',
    );
  }

  @override
  Future<TrackingQualitySummary> trackQualitySummary(String trackId) =>
      _qualityStore.trackQualitySummary(owner: _owner, trackId: trackId);

  @override
  Future<TrackingQualitySummary> tripQualitySummary(String tripId) =>
      _qualityStore.tripQualitySummary(owner: _owner, tripId: tripId);

  @override
  Future<TripStartResult> startTrip(TripStartRequest request) async {
    final operationId = request.operationId ?? const Uuid().v4();
    final existing = await _tripStore.findTripOperationForOwner(
      owner: _owner,
      operationId: operationId,
      type: TripOperationType.start,
    );
    if (existing != null) {
      final bundle =
          await _tripStore.loadTripBundleForOwner(_owner, existing.tripId);
      return TripStartResult(
        trip: bundle.trip,
        leg: bundle.legs.firstWhere(
          (leg) => leg.trackId == existing.legTrackId,
          orElse: () => bundle.legs.first,
        ),
      );
    }
    final trackResult = await startNewTrack(
      TrackStartRequest(
        owner: _owner,
        routeId: request.routeId,
        requestedTrackId: request.requestedTripId,
        config: request.config,
      ),
    );
    final prepared = await _tripStore.registerImplicitTripStart(
      owner: _owner,
      tripId: trackResult.trackId,
      operationId: operationId,
      routePresentation: request.routePresentation,
      captureIntent: request.config?.captureIntent ??
          trackResult.track.config.captureIntent,
      reason: 'trip_started',
    );
    final label = request.dayLabel;
    final days = _tripStore;
    if (label != null && days is TripDayRepository) {
      await (days as TripDayRepository)
          .labelTripDay(trackResult.trackId, label);
    }
    await _tripStore.markTripOperationStage(
      operationRecordId: prepared.operation.id,
      stage: TripOperationStage.completed,
    );
    final bundle =
        await _tripStore.loadTripBundleForOwner(_owner, prepared.trip.id);
    return TripStartResult(
      trip: bundle.trip,
      leg: bundle.legs.firstWhere((leg) => leg.trackId == prepared.leg.trackId),
    );
  }

  @override
  Future<TripLifecycleResult> endCurrentDay({
    String reason = 'day_completed',
    String? operationId,
  }) async {
    final page = await _tripStore.listTripPage(
      TripQuery(owner: _owner, limit: 1, statuses: const {TripStatus.active}),
    );
    if (page.items.isEmpty) {
      if (operationId != null) {
        final existing = await _tripStore.findTripOperationForOwner(
          owner: _owner,
          operationId: operationId,
          type: TripOperationType.endDay,
        );
        if (existing?.stage == TripOperationStage.completed &&
            existing?.legTrackId != null) {
          final bundle =
              await _tripStore.loadTripBundleForOwner(_owner, existing!.tripId);
          return TripLifecycleResult(
            trip: bundle.trip,
            leg: bundle.legs.firstWhere(
              (leg) => leg.trackId == existing.legTrackId,
            ),
            status: _client.currentStatus,
          );
        }
      }
      throw const TrackingTripException(
        code: 'trip_not_active',
        message: 'There is no active Trip to end for the day.',
      );
    }
    return _finishTrip(
      page.items.single,
      reason: reason,
      operationId: operationId ?? const Uuid().v4(),
      completeTrip: false,
    );
  }

  @override
  Future<TripContinueResult> continueTrip(
    String tripId, {
    TrackingConfig? config,
    String? operationId,
    bool confirmCompletedTripContinuation = false,
  }) async {
    await _client.initialize();
    return _client._serializeCommand(() async {
      final trip = await _tripStore.getTripForOwner(_owner, tripId);
      if (trip == null) {
        throw const TrackingOwnershipException(
          code: 'owner_scope_conflict',
          message: 'The Trip is not available in this owner scope.',
        );
      }
      final readiness = await _client._requireReadinessForNativeStart();
      final selectedConfig = config ??
          (trip.currentLegTrackId == null
              ? _client.configuration.defaultTrackingConfig
              : (await _client._store.getTrack(trip.currentLegTrackId!))
                      ?.config ??
                  _client.configuration.defaultTrackingConfig);
      final prepared = await _tripStore.prepareNextTripLeg(
        owner: _owner,
        tripId: trip.id,
        config: selectedConfig,
        operationId: operationId ?? const Uuid().v4(),
        confirmCompletedTripContinuation: confirmCompletedTripContinuation,
      );
      final initialStatus = prepared.track.status;
      final disposition = prepared.created
          ? TripContinueDisposition.createdLeg
          : initialStatus == TrackStatus.interrupted ||
                  initialStatus == TrackStatus.paused
              ? TripContinueDisposition.resumedInterruptedLeg
              : TripContinueDisposition.reusedActiveLeg;
      try {
        if (prepared.created) {
          await _client._store.markTrackActive(prepared.track.id);
          _client._motionGate = MotionGate(selectedConfig);
          _client._acceptingLocations = true;
          await _client._bindNativeCommandLease(prepared.track.id);
          await _client._tracker.start(
            trackId: prepared.track.id,
            config: selectedConfig,
          );
          _client._beginFixAcquisition(
            (await _client._store.getTrack(prepared.track.id))!,
          );
          _client._scheduleBatchUploads(prepared.track.id, selectedConfig);
        } else if (initialStatus == TrackStatus.interrupted ||
            initialStatus == TrackStatus.paused) {
          await _client._resumeTrack(
            prepared.track.id,
            precheckedReadiness: readiness,
          );
        } else {
          await _client._activateExistingActiveTrack(prepared.track);
        }
        await _tripStore.markTripOperationStage(
          operationRecordId: prepared.operation.id,
          stage: TripOperationStage.completed,
        );
      } on Object {
        final current = await _client._store.getTrack(prepared.track.id);
        if (current != null &&
            (current.status == TrackStatus.starting ||
                current.status == TrackStatus.active)) {
          await _client._store.interruptTrack(
            current.id,
            reason: 'trip_continue_native_start_failed',
          );
        }
        await _tripStore.markTripOperationStage(
          operationRecordId: prepared.operation.id,
          stage: TripOperationStage.failed,
        );
        rethrow;
      }
      _client._emitStatus(
        TrackerStatus(
          lifecycle: TrackerLifecycle.tracking,
          trackId: prepared.track.id,
        ),
      );
      _history.add(TrackHistoryEvent(
        kind: prepared.created
            ? TrackHistoryChangeKind.created
            : TrackHistoryChangeKind.updated,
        trackId: prepared.track.id,
      ));
      final bundle = await _tripStore.loadTripBundleForOwner(_owner, trip.id);
      return TripContinueResult(
        trip: bundle.trip,
        leg: bundle.legs.firstWhere(
          (leg) => leg.trackId == prepared.track.id,
        ),
        disposition: disposition,
      );
    });
  }

  @override
  Future<TripLifecycleResult> completeTrip(
    String tripId, {
    String reason = 'trip_completed',
    String? operationId,
  }) async {
    final trip = await _tripStore.getTripForOwner(_owner, tripId);
    if (trip == null) {
      throw const TrackingOwnershipException(
        code: 'owner_scope_conflict',
        message: 'The Trip is not available in this owner scope.',
      );
    }
    if (trip.status == TripStatus.completed) {
      final outbox = _client._store;
      if (outbox is TripUploadOutboxRepository) {
        await (outbox as TripUploadOutboxRepository).enqueueTripCompletion(
          owner: _owner,
          tripId: trip.id,
        );
      }
      final bundle = await _tripStore.loadTripBundleForOwner(_owner, trip.id);
      return TripLifecycleResult(
        trip: bundle.trip,
        leg: bundle.legs.last,
        status: _client.currentStatus,
      );
    }
    return _finishTrip(
      trip,
      reason: reason,
      operationId: operationId ?? const Uuid().v4(),
      completeTrip: true,
    );
  }

  Future<TripLifecycleResult> _finishTrip(
    Trip trip, {
    required String reason,
    required String operationId,
    required bool completeTrip,
  }) async {
    await _client.initialize();
    return _client._serializeCommand(() async {
      final refreshed = await _tripStore.getTripForOwner(_owner, trip.id);
      if (refreshed == null || refreshed.currentLegTrackId == null) {
        throw const TrackingTripException(
          code: 'trip_operation_conflict',
          message: 'The Trip has no current leg.',
        );
      }
      final trackId = refreshed.currentLegTrackId!;
      final track = await _requireOwnedTrack(trackId);
      final operation = await _tripStore.beginTripOperation(
        owner: _owner,
        tripId: refreshed.id,
        trackId: track.id,
        type: completeTrip
            ? TripOperationType.complete
            : TripOperationType.endDay,
        operationId: operationId,
        reason: reason,
      );
      final nativeRunning = await _client._tracker.isRunning();
      final nativeState = await _client._tracker.runtimeState();
      if (nativeRunning &&
          nativeState.trackId != null &&
          nativeState.trackId != track.id) {
        throw TrackingTripException(
          code: 'active_trip_conflict',
          message: 'Native capture belongs to a different Trip.',
          tripId: refreshed.id,
        );
      }
      _client._acceptingLocations = false;
      try {
        if (nativeRunning || nativeState.trackId == track.id) {
          await _client._bindNativeCommandLease(track.id);
          await _client._recordFinalSteps(track.id);
          await _client._tracker.stop(trackId: track.id, reason: reason);
          await _client._waitUntilNativeStopped();
        }
      } on Object {
        _client._acceptingLocations = true;
        rethrow;
      }
      await _tripStore.markTripOperationStage(
        operationRecordId: operation.id,
        stage: TripOperationStage.nativeStopped,
      );
      await _client._pointTail;
      await _client._drainPendingNativeLocations(trackId: track.id);
      await _client._recordFinalSteps(track.id);
      if (completeTrip) {
        await _tripStore.completeTripAfterLegCompletion(
          owner: _owner,
          tripId: refreshed.id,
          trackId: track.id,
          reason: reason,
          operationId: operationId,
        );
        final outbox = _client._store;
        if (outbox is TripUploadOutboxRepository) {
          await (outbox as TripUploadOutboxRepository).enqueueTripCompletion(
            owner: _owner,
            tripId: refreshed.id,
          );
        }
      } else {
        await _tripStore.suspendTripAfterLegCompletion(
          owner: _owner,
          tripId: refreshed.id,
          trackId: track.id,
          reason: reason,
          operationId: operationId,
        );
      }
      _client._scheduleReview(track.id);
      _enqueuePreparation(<String>[track.id]);
      await _client._releaseNativeCommandLease(track.id);
      _client._clearFixAcquisition();
      _client._cancelBatchUploads(track.id);
      _client
          ._emitStatus(const TrackerStatus(lifecycle: TrackerLifecycle.idle));
      final batchUploader = _client._batchUploader;
      if (batchUploader != null && track.status != TrackStatus.failed) {
        await batchUploader.enqueueCompletion(track.id);
        unawaited(_client._finishUpload(track.id, batchUploader));
      }
      _history.add(TrackHistoryEvent(
        kind: TrackHistoryChangeKind.updated,
        trackId: track.id,
      ));
      final bundle =
          await _tripStore.loadTripBundleForOwner(_owner, refreshed.id);
      return TripLifecycleResult(
        trip: bundle.trip,
        leg: bundle.legs.firstWhere((leg) => leg.trackId == track.id),
        status: _client.currentStatus,
      );
    });
  }

  @override
  Future<Trip?> getTrip(String tripId) =>
      _tripStore.getTripForOwner(_owner, tripId);

  @override
  Future<TripPage> listTripPage(TripQuery query) {
    _requireOwner(query.owner);
    return _tripStore.listTripPage(query);
  }

  @override
  Future<TripBundle> loadTripBundle(String tripId) =>
      _tripStore.loadTripBundleForOwner(_owner, tripId);

  @override
  Future<RouteGeometryReport> assembleTripRouteGeometry(
    String tripId, {
    RouteGeometryContinuity? continuity,
  }) async {
    final tripBundle = await _tripStore.loadTripBundleForOwner(_owner, tripId);
    final sourceParts = <RouteGeometrySourcePart>[];
    for (final leg in tripBundle.legs) {
      final trackBundle = await _client._store.loadTrackBundle(leg.trackId);
      final safeLegacyAfterIds = _client._store is LegacyGapEvidenceRepository
          ? await (_client._store as LegacyGapEvidenceRepository)
              .safeLegacyAutomaticAfterSegmentIds(leg.trackId)
          : const <String>{};
      sourceParts.addAll(
        trackBundle.segments.map(
          (source) => RouteGeometrySourcePart(
            legNumber: leg.legNumber,
            segment: source.segment,
            points: source.points,
            legacyAutomaticGapEligible:
                safeLegacyAfterIds.contains(source.segment.id),
          ),
        ),
      );
    }
    return const RouteGeometryAssembler().assemble(
      sourceParts: sourceParts,
      gaps: tripBundle.gaps,
      continuity:
          continuity ?? tripBundle.trip.routePresentation.geometryContinuity,
    );
  }

  @override
  Future<TripExportResult> exportTrip({
    required String tripId,
    required TrackExportFormat format,
    TrackExportOptions options = const TrackExportOptions(),
    String? fileName,
    MultiDayRoutePresentation? routePresentationOverride,
  }) async {
    await _client.initialize();
    return TripExportService(
      repository: _client._store,
      fileWriter: _client._exportFileWriter!,
    ).exportTrip(
      owner: _owner,
      tripId: tripId,
      format: format,
      options: _client._exportOptions(options),
      fileName: fileName,
      routePresentationOverride: routePresentationOverride,
    );
  }

  @override
  Future<void> deleteTrip(String tripId) async {
    await _client.initialize();
    final bundle = await _tripStore.loadTripBundleForOwner(_owner, tripId);
    if (bundle.trip.status == TripStatus.active ||
        bundle.trip.status == TripStatus.suspended) {
      throw TrackingTripException(
        code: 'trip_not_terminal',
        message: 'Only a terminal Trip can be deleted.',
        tripId: tripId,
      );
    }

    // Managed snapshots and native journal entries live outside the Trip
    // relational cascade, so remove them before the irreversible DB delete.
    final managedExports = _exporter;
    for (final leg in bundle.legs) {
      if (_client._store is ManagedExportRepository) {
        final exports = await managedExports.listManagedExports(leg.trackId);
        for (final export in exports.where(
          (item) => item.state == ManagedExportState.committed.name,
        )) {
          await managedExports.deleteManagedExport(export.id);
        }
      }
      final tracker = _client._tracker;
      if (tracker is TrackScopedNativeDataAdapter) {
        await (tracker as TrackScopedNativeDataAdapter)
            .clearNativeTrackData(leg.trackId);
      }
    }
    await _tripStore.deleteTripForOwner(_owner, tripId);
    _history.add(
      TrackHistoryEvent(kind: TrackHistoryChangeKind.deleted),
    );
  }

  /// The V2 exporter bound to the current owner.
  TrackExportServiceV2 get _exporter {
    final owner = _owner;
    return TrackExportServiceV2(
      repository: _client._store,
      owner: owner,
      directoryName: _client.configuration.exportDirectoryName,
      isOwnerScopeCurrent: () => !_disposed && _sameOwner(owner, _owner),
    );
  }

  @override
  Future<TrackExportOperation> exportTrackV2(TrackExportRequest request) async {
    await _client.initialize();
    await _client._pointTail;
    return _exporter.exportTrackV2(
      TrackExportRequest(
        trackId: request.trackId,
        format: request.format,
        fileName: request.fileName,
        options: _client._exportOptions(request.options),
      ),
    );
  }

  @override
  Future<PreparedTrackShareFile> prepareExportForSharing(
    TrackExportResultV2 result,
  ) async {
    await _client.initialize();
    return _exporter.prepareExportForSharing(result);
  }

  @override
  Future<List<ManagedTrackExport>> listManagedExports(String trackId) async {
    await _client.initialize();
    return _exporter.listManagedExports(trackId);
  }

  @override
  Future<ManagedExportDeletionReport> deleteManagedExport(
    String exportId,
  ) async {
    await _client.initialize();
    return _exporter.deleteManagedExport(exportId);
  }

  TrackingPrivacyService get _privacy => TrackingPrivacyService(
        repository: _client._store,
        tracker: _client._tracker,
        owner: _owner,
        managedExports:
            _client._store is ManagedExportRepository ? _exporter : null,
        onCaptureStopped: () async {
          await _client._waitUntilNativeStopped();
          await _client._pointTail;
        },
      );

  @override
  TrackingPrivacyActions privacyActionsFor(Track? selectedTrack) =>
      _privacy.privacyActionsFor(selectedTrack);

  @override
  Future<TrackTerminalActionReport> abortCurrentTrack(
    AbortTrackRequest request,
  ) async {
    await _client.initialize();
    final store = _client._store;
    final track = store is OwnerScopedTrackRepository
        ? await (store as OwnerScopedTrackRepository)
                .findActiveTrackForOwner(_owner) ??
            await (store as OwnerScopedTrackRepository)
                .findLatestPausedTrackForOwner(_owner)
        : null;
    final report = await _client._endCaptureWith(
      track,
      () => _privacy.abortCurrentTrack(request),
    );
    _history.add(TrackHistoryEvent(
      kind: TrackHistoryChangeKind.updated,
      trackId: track?.id,
    ));
    return report;
  }

  @override
  Future<TrackDeletionReport> deleteRecordedTrack(
    DeleteTrackRequest request,
  ) async {
    await _client.initialize();
    final report = await _client._endCaptureWith(
      null,
      () => _privacy.deleteRecordedTrack(request),
    );
    _history.add(TrackHistoryEvent(
      kind: TrackHistoryChangeKind.deleted,
      trackId: request.trackId,
    ));
    return report;
  }

  @override
  Future<TrackErasureReport> eraseTrackEverywhere(
    EraseTrackRequest request,
  ) async {
    await _client.initialize();
    final report = await _client._endCaptureWith(
      request.confirmed ? await _ownedTrack(request.trackId) : null,
      () => _privacy.eraseTrackEverywhere(request),
    );
    _history.add(TrackHistoryEvent(
      kind: TrackHistoryChangeKind.deleted,
      trackId: request.trackId,
    ));
    return report;
  }

  @override
  Future<TrackStartResult> startNewTrack(TrackStartRequest request) async {
    _requireOwner(request.owner);
    final result = await _client.startNewTrack(request);
    _history.add(TrackHistoryEvent(
      kind: TrackHistoryChangeKind.created,
      trackId: result.trackId,
    ));
    return result;
  }

  @override
  Future<TrackStartResult> startOrRecoverTrack(
      TrackStartRequest request) async {
    _requireOwner(request.owner);
    final result = await _client.startOrRecoverTrack(request);
    _history.add(TrackHistoryEvent(
      kind: result.created
          ? TrackHistoryChangeKind.created
          : TrackHistoryChangeKind.updated,
      trackId: result.trackId,
    ));
    return result;
  }

  @override
  Future<TrackStartResult> resumeCurrentTrack() async {
    final result = await _client.resumeCurrentTrack(owner: _owner);
    _history.add(TrackHistoryEvent(
      kind: TrackHistoryChangeKind.updated,
      trackId: result.trackId,
    ));
    return result;
  }

  @override
  Future<TrackLifecycleResult> pauseCurrentTrack({
    String reason = 'user_paused',
  }) async {
    final track = await _currentOwnedTrack();
    await _client.pauseTrack(trackId: track.id, reason: reason);
    final updated = (await _client.getTrack(track.id))!;
    _history.add(TrackHistoryEvent(
      kind: TrackHistoryChangeKind.updated,
      trackId: track.id,
    ));
    return TrackLifecycleResult(track: updated, status: _client.currentStatus);
  }

  @override
  Future<TrackLifecycleResult> completeCurrentTrack({
    String reason = 'user_completed',
  }) async {
    final track = await _currentOwnedTrack();
    await _client.completeTrack(trackId: track.id, reason: reason);
    scheduleBackfill();
    _enqueuePreparation(<String>[track.id]);
    final updated = (await _client.getTrack(track.id))!;
    _history.add(TrackHistoryEvent(
      kind: TrackHistoryChangeKind.updated,
      trackId: track.id,
    ));
    return TrackLifecycleResult(track: updated, status: _client.currentStatus);
  }

  @override
  Future<String> startTrack({
    required String userId,
    required String organizationId,
    String? routeId,
    String? requestedTrackId,
    TrackingConfig? config,
  }) async {
    final requestedOwner =
        TrackingOwner(userId: userId, organizationId: organizationId);
    _requireOwner(requestedOwner);
    return (await startOrRecoverTrack(TrackStartRequest(
      owner: requestedOwner,
      routeId: routeId,
      requestedTrackId: requestedTrackId,
      config: config,
    )))
        .trackId;
  }

  @override
  Future<void> pauseTrack({
    String? trackId,
    String reason = 'user_paused',
    String? operationId,
  }) async {
    final track = trackId == null
        ? await _currentOwnedTrack()
        : await _requireOwnedTrack(trackId);
    await _client.pauseTrack(
      trackId: track.id,
      reason: reason,
      operationId: operationId,
    );
  }

  @override
  Future<void> resumeTrack(String trackId) async {
    await _requireOwnedTrack(trackId);
    await _client.resumeTrack(trackId);
  }

  @override
  Future<void> completeTrack({
    String? trackId,
    String reason = 'user_completed',
    String? operationId,
  }) async {
    final track = trackId == null
        ? await _currentOwnedTrack()
        : await _requireOwnedTrack(trackId);
    await _client.completeTrack(
      trackId: track.id,
      reason: reason,
      operationId: operationId,
    );
  }

  @override
  Future<TrackExportResult> exportTrack({
    required String trackId,
    required TrackExportFormat format,
    TrackExportOptions options = const TrackExportOptions(),
    String? fileName,
  }) async {
    await _requireOwnedTrack(trackId);
    // Derived coordinates are owner-scoped: load them here, then write them
    // with the same writer as a raw export.
    final derived = options.geometry is DerivedTrackGeometry
        ? await loadTrackGeometry(trackId, geometry: options.geometry)
        : null;
    return _client._exportTrack(
      trackId: trackId,
      format: format,
      options: options,
      fileName: fileName,
      bundle: derived,
    );
  }

  @override
  Future<void> deleteTrack(String trackId) async {
    await _requireOwnedTrack(trackId);
    await _client.deleteTrack(trackId);
    _history.add(TrackHistoryEvent(
      kind: TrackHistoryChangeKind.deleted,
      trackId: trackId,
    ));
  }

  @override
  Future<TrackBundle> loadTrackBundle(String trackId) async {
    await _requireOwnedTrack(trackId);
    await _client.initialize();
    await _ensureDetails(trackId);
    return _client.loadTrackBundle(trackId);
  }

  @override
  Future<List<TrackStop>> listTrackStops(String trackId) async {
    await _requireOwnedTrack(trackId);
    await _client.initialize();
    final store = _client._store;
    if (store is! TrackStopRepository) return const <TrackStop>[];
    await _ensureDetails(trackId);
    return (store as TrackStopRepository).listTrackStops(trackId);
  }

  RouteDetailService get _details => RouteDetailService(_client._store);

  /// Reviews [trackId] under the current rules when it completed under
  /// older ones, then derives its stops if it still waits for them.
  Future<void> _ensureDetails(String trackId) async {
    await _details.ensureReviewed(trackId);
    await _details.ensureStops(trackId);
  }

  /// Reviews, in the background, this owner's completed routes recorded
  /// under older rules, then derives the stops of routes recorded without
  /// live stop records, then compacts ended clean routes. A failed pass is
  /// retried on the next open, and reads review a route and derive its stops
  /// before returning them.
  void scheduleBackfill() {
    _backfill ??= _details
        .backfillReviews(owner: _owner, beforeEach: _client._pointsSettled)
        .catchError((Object _) {})
        .then(
          (_) => _details.backfillStops(
            owner: _owner,
            beforeEach: _client._pointsSettled,
          ),
        )
        .catchError((Object _) {})
        .then((_) => _compactCleanRoutes())
        .catchError((Object _) {})
        .whenComplete(() => _backfill = null);
  }

  /// Compacts this owner's ended clean routes, a batch at a time, once their
  /// stops are stored.
  Future<void> _compactCleanRoutes() async {
    final store = _client._store;
    if (store is! RecordingDetailRepository) return;
    final compaction = store as RecordingDetailRepository;
    while (await compaction.compactCleanRoutes(owner: _owner) > 0) {}
  }

  RouteSummaryRepository _summaryStore() {
    final store = _client._store;
    if (store is! RouteSummaryRepository) {
      throw const TrackingStorageException(
        code: 'capability_unsupported',
        message: 'This repository does not keep route summaries.',
      );
    }
    return store as RouteSummaryRepository;
  }

  @override
  Future<RouteSummary> routeSummary(String trackId) async {
    await _requireOwnedTrack(trackId);
    await _client.initialize();
    final store = _summaryStore();
    await _ensureDetails(trackId);
    final summary = await store.routeSummary(trackId);
    if (summary == null) {
      throw const TrackingOwnershipException(
        code: 'track_not_found_in_owner_scope',
        message: 'The route is not available in the current owner scope.',
      );
    }
    return summary;
  }

  @override
  Future<TripSummary> tripSummary(String tripId) async {
    final bundle = await loadTripBundle(tripId);
    final store = _summaryStore();
    for (final leg in bundle.legs) {
      await _ensureDetails(leg.trackId);
    }
    final summary = await store.tripSummary(tripId);
    if (summary == null) {
      throw const TrackingOwnershipException(
        code: 'trip_not_found_in_owner_scope',
        message: 'The Trip is not available in the current owner scope.',
      );
    }
    return summary;
  }

  @override
  Future<DerivedGeometryRun> currentCleanedGeometry(String trackId) async {
    await _requireOwnedTrack(trackId);
    await _client.initialize();
    return _cleanedGeometry(trackId);
  }

  @override
  Future<RouteMap> loadTrackMap(
    String trackId, {
    RouteGeometryView? view,
    RouteGeometryContinuity continuity =
        RouteGeometryContinuity.mergeAutomaticCallbackGaps,
    bool Function()? isCancelled,
  }) async {
    final checkpoint = _mapCheckpoint(isCancelled);
    await _client.initialize();
    checkpoint();
    final store = _client._store;
    if (store is! RouteMapRepository) {
      return _rawTrackMap(trackId, continuity, checkpoint);
    }
    final read = await _mapReader(store as RouteMapRepository).loadTrack(
      owner: _owner,
      trackId: trackId,
      view: view,
      continuity: continuity,
      checkpoint: checkpoint,
    );
    _prepareLater(read.prepare);
    return read.map;
  }

  @override
  Future<RouteMap> loadTripMap(
    String tripId, {
    RouteGeometryView? view,
    RouteGeometryContinuity? continuity,
    bool Function()? isCancelled,
  }) async {
    final checkpoint = _mapCheckpoint(isCancelled);
    await _client.initialize();
    checkpoint();
    final store = _client._store;
    if (store is! RouteMapRepository) {
      return _rawTripMap(tripId, continuity, checkpoint);
    }
    final read = await _mapReader(store as RouteMapRepository).loadTrip(
      owner: _owner,
      tripId: tripId,
      view: view,
      continuity: continuity,
      checkpoint: checkpoint,
    );
    _prepareLater(read.prepare);
    return read.map;
  }

  RouteMapReader _mapReader(RouteMapRepository store) =>
      RouteMapReader(store, now: _client._clock);

  /// Throws once [isCancelled] says so or the owner scope changes.
  void Function() _mapCheckpoint(bool Function()? isCancelled) {
    final owner = _owner;
    return () {
      if (isCancelled?.call() ?? false) {
        throw const TrackingException(
          code: 'route_map_cancelled',
          message: 'The route map load was cancelled.',
        );
      }
      if (!_sameOwner(owner, _owner)) {
        throw const TrackingOwnershipException(
          code: 'owner_scope_changed',
          message: 'The owner scope changed while the route map loaded.',
        );
      }
    };
  }

  /// A repository without lean map reads: the recorded route only, through
  /// the public contracts, without preparing anything.
  Future<RouteMap> _rawTrackMap(
    String trackId,
    RouteGeometryContinuity continuity,
    void Function() checkpoint,
  ) async {
    await _requireOwnedTrack(trackId);
    final store = _client._store;
    final report =
        await assembleTrackRouteGeometry(trackId, continuity: continuity);
    checkpoint();
    return RouteMap(
      geometry: report,
      view: RouteGeometryView.raw,
      views: const <RouteGeometryView>[RouteGeometryView.raw],
      stops: store is TrackStopRepository
          ? await (store as TrackStopRepository).listTrackStops(trackId)
          : const <TrackStop>[],
      routeSummary: store is RouteSummaryRepository
          ? await (store as RouteSummaryRepository).routeSummary(trackId)
          : null,
    );
  }

  Future<RouteMap> _rawTripMap(
    String tripId,
    RouteGeometryContinuity? continuity,
    void Function() checkpoint,
  ) async {
    final bundle = await _tripStore.loadTripBundleForOwner(_owner, tripId);
    final report =
        await assembleTripRouteGeometry(tripId, continuity: continuity);
    checkpoint();
    final store = _client._store;
    final stops = <TrackStop>[
      if (store is TrackStopRepository)
        for (final leg in bundle.legs)
          ...await (store as TrackStopRepository).listTrackStops(leg.trackId),
    ]..sort((a, b) => a.startedAt.compareTo(b.startedAt));
    return RouteMap(
      geometry: report,
      view: RouteGeometryView.raw,
      views: const <RouteGeometryView>[RouteGeometryView.raw],
      stops: stops,
      tripSummary: bundle.summary,
    );
  }

  /// Prepares [trackIds]' details after the current read has returned, so
  /// the read itself never writes.
  void _prepareLater(Iterable<String> trackIds) {
    final ids = trackIds.toList(growable: false);
    if (ids.isEmpty) return;
    Timer.run(() => _enqueuePreparation(ids, first: true));
  }

  /// Queues [trackIds] for background preparation: [first] puts them ahead
  /// of routes queued earlier, as for a map someone is looking at.
  void _enqueuePreparation(Iterable<String> trackIds, {bool first = false}) {
    if (_disposed) return;
    final ids = trackIds.where((id) => !_preparationQueue.contains(id));
    if (first) {
      _preparationQueue.insertAll(0, ids.toList(growable: false));
    } else {
      _preparationQueue.addAll(ids);
    }
    _preparation ??= _drainPreparation().whenComplete(
      () => _preparation = null,
    );
  }

  Future<void> _drainPreparation() async {
    // Let a background pass in progress finish first: both write.
    await _backfill;
    while (_preparationQueue.isNotEmpty && !_disposed) {
      final trackId = _preparationQueue.removeAt(0);
      try {
        await _prepareTrack(trackId);
      } on Object {
        // Retried the next time a map asks for it.
      }
    }
  }

  /// Reviews [trackId] or derives its stops when it still waits for them,
  /// then brings its cleaned view up to date, and tells listeners.
  Future<void> _prepareTrack(String trackId) async {
    final track = await _ownedTrack(trackId);
    if (track == null || _disposed) return;
    await _ensureDetails(trackId);
    if (_disposed) return;
    if (track.acceptedPointCount > 0 &&
        _client._store is DerivedGeometryRepository &&
        _client._store is StreamingTrackRepository) {
      await _cleanedGeometry(trackId);
    }
    if (_disposed || _history.isClosed) return;
    _history.add(TrackHistoryEvent(
      kind: TrackHistoryChangeKind.updated,
      trackId: trackId,
    ));
  }

  /// [trackId]'s current cleaned view, joining a derivation already running
  /// for it, so two never delete each other's run.
  Future<DerivedGeometryRun> _cleanedGeometry(String trackId) {
    final running = _cleaning[trackId];
    if (running != null) return running;
    final owner = _owner;
    final future = _details
        .currentCleanedGeometry(owner, trackId)
        // A block body: the removed entry is this future, and returning it
        // would make the future wait for itself.
        .whenComplete(() {
      _cleaning.remove(trackId);
    });
    _cleaning[trackId] = future;
    return future;
  }

  @override
  Future<List<TrackStop>> listTripStops(String tripId) async {
    final bundle = await loadTripBundle(tripId);
    final stops = <TrackStop>[
      for (final leg in bundle.legs) ...await listTrackStops(leg.trackId),
    ]..sort((a, b) => a.startedAt.compareTo(b.startedAt));
    return List<TrackStop>.unmodifiable(stops);
  }

  @override
  Future<Track?> getTrack(String trackId) => _ownedTrack(trackId);

  @override
  Future<TrackPage> listTrackPage(TrackQuery query) => _client.listTrackPage(
        TrackQuery(
          statuses: query.statuses,
          startedAfter: query.startedAfter,
          startedBefore: query.startedBefore,
          routeId: query.routeId,
          userId: _owner.userId,
          organizationId: _owner.organizationId,
          limit: query.limit,
          cursor: query.cursor,
        ),
      );

  @override
  Future<TrackingSettingsResult> openSettings(
    TrackingSettingsDestination destination,
  ) =>
      _client.openSettings(destination);

  @override
  Future<List<StepCounterDiagnostic>> stepCounterDiagnostics() =>
      _client.stepCounterDiagnostics();

  @override
  Future<BatteryOptimizationState> batteryOptimizationState() =>
      _client.batteryOptimizationState();

  @override
  Future<TrackingDoctorReport> runSetupDoctor() => _client.runSetupDoctor();

  @override
  Future<TrackingSupportReport> createSupportReport() =>
      _client.createSupportReport();

  @override
  Future<TrackingConfigurationUpdateResult> updateTrackingConfig(
    TrackingConfig config,
  ) =>
      _client.updateTrackingConfig(owner: _owner, config: config);

  @override
  Future<DerivedGeometryRun> deriveGeometry(
    String trackId, {
    DerivedGeometryRequest request = const DerivedGeometryRequest(),
  }) async {
    await _requireOwnedTrack(trackId);
    return DerivedGeometryService(_client._store).derive(
      owner: _owner,
      trackId: trackId,
      request: request,
    );
  }

  @override
  Future<List<DerivedGeometryRun>> listDerivedGeometry(String trackId) async {
    await _requireOwnedTrack(trackId);
    final store = _client._store;
    if (store is! DerivedGeometryRepository) {
      throw const TrackingStorageException(
        code: 'capability_unsupported',
        message: 'This repository does not support derived geometry.',
      );
    }
    return (store as DerivedGeometryRepository).listDerivedGeometryRuns(
      owner: _owner,
      trackId: trackId,
    );
  }

  @override
  Future<TrackBundle> loadTrackGeometry(
    String trackId, {
    TrackGeometrySelection geometry = const TrackGeometrySelection.raw(),
  }) async {
    await _requireOwnedTrack(trackId);
    return DerivedGeometryService(_client._store).loadForMap(
      owner: _owner,
      trackId: trackId,
      geometry: geometry,
    );
  }

  @override
  Future<RouteGeometryReport> assembleTrackRouteGeometry(
    String trackId, {
    RouteGeometryContinuity continuity =
        RouteGeometryContinuity.mergeAutomaticCallbackGaps,
  }) async {
    await _requireOwnedTrack(trackId);
    final bundle = await _client._store.loadTrackBundle(trackId);
    final continuityStore = _client._store is ContinuityTrackRepository
        ? _client._store as ContinuityTrackRepository
        : null;
    final legacyStore = _client._store is LegacyGapEvidenceRepository
        ? _client._store as LegacyGapEvidenceRepository
        : null;
    final gaps = await continuityStore?.listContinuityGaps(trackId) ??
        const <TrackingContinuityGap>[];
    final safeLegacyAfterIds =
        await legacyStore?.safeLegacyAutomaticAfterSegmentIds(trackId) ??
            const <String>{};
    return const RouteGeometryAssembler().assemble(
      sourceParts: bundle.segments.map(
        (source) => RouteGeometrySourcePart(
          legNumber: 1,
          segment: source.segment,
          points: source.points,
          legacyAutomaticGapEligible:
              safeLegacyAfterIds.contains(source.segment.id),
        ),
      ),
      gaps: gaps,
      continuity: continuity,
    );
  }

  @override
  Future<void> deleteDerivedGeometry(String trackId, String runId) async {
    await _requireOwnedTrack(trackId);
    final store = _client._store;
    if (store is! DerivedGeometryRepository) {
      throw const TrackingStorageException(
        code: 'capability_unsupported',
        message: 'This repository does not support derived geometry.',
      );
    }
    await (store as DerivedGeometryRepository).deleteDerivedGeometryRun(
      owner: _owner,
      trackId: trackId,
      runId: runId,
    );
  }

  Future<Track?> _ownedTrack(String trackId) async {
    final track = await _client.getTrack(trackId);
    return track != null && _owner.owns(track) ? track : null;
  }

  Future<Track> _requireOwnedTrack(String trackId) async {
    final track = await _ownedTrack(trackId);
    if (track != null) return track;
    throw const TrackingOwnershipException(
      code: 'owner_scope_conflict',
      message: 'The requested route is outside the bound owner scope.',
    );
  }

  Future<Track> _currentOwnedTrack() async {
    final active = await _client._ownerStore.findActiveTrackForOwner(_owner);
    if (active != null) return active;
    final paused =
        await _client._ownerStore.findLatestPausedTrackForOwner(_owner);
    if (paused != null) return paused;
    throw const TrackingConflictException(
      code: 'no_current_track',
      message: 'There is no current route in this owner scope.',
    );
  }

  void _requireOwner(TrackingOwner candidate) {
    if (_sameOwner(candidate, _owner)) return;
    throw const TrackingOwnershipException(
      code: 'owner_scope_conflict',
      message: 'The request owner does not match the controller owner scope.',
    );
  }

  static bool _sameOwner(TrackingOwner first, TrackingOwner second) =>
      first.userId == second.userId &&
      first.organizationId == second.organizationId;

  @override
  Future<void> dispose() async {
    if (_disposed) return;
    await _client._requireDisposable();
    _disposed = true;
    _preparationQueue.clear();
    await _preparation;
    await _backfill;
    await _sessionSubscription.cancel();
    await _history.close();
    if (!_sessions.isClosed) await _sessions.close();
    await _client.dispose();
  }
}

typedef FlutterBackgroundLocation = TrackingClient;

/// Fixes outside the hold radius since the last held or accepted fix.
final class _StopOutsideRun {
  const _StopOutsideRun({
    required this.trackId,
    required this.startedAt,
    required this.farthestMeters,
    this.count = 1,
  });

  final String trackId;
  final DateTime startedAt;
  final double farthestMeters;
  final int count;
}

/// The current quality-policy-3 stay of one route segment.
final class _ActiveStopSite {
  _ActiveStopSite({
    required this.trackId,
    required this.segmentId,
    required this.anchor,
    required this.anchorFix,
    required this.startedAt,
    this.anchorPointId,
  });

  final String trackId;
  final String segmentId;

  /// Centre the hold radius is measured from: the last route point while the
  /// stay is a pause, the stop's robust centre once it is a stop.
  StopSiteAnchor anchor;

  /// The last route point before the stay, a member of its centre.
  final DwellFix anchorFix;
  final String? anchorPointId;

  /// Evidence time the stay started; moving evidence counts only after it.
  final DateTime startedAt;

  /// Whether a still episode occurred during the stay.
  bool stillSeen = false;

  /// Whether the stay lasted the dwell time without net progress.
  bool promoted = false;

  /// Whether a stop record is open for the stay.
  bool recordOpen = false;

  /// Sequence range and newest capture time of the fixes rejected during
  /// the stay.
  int? firstHeldSequence;
  int? lastHeldSequence;
  DateTime? lastHeldAt;

  /// Fixes rejected during the stay.
  int heldCount = 0;

  /// Fixes held inside the radius, oldest dropped past the bound.
  final List<DwellFix> insideFixes = <DwellFix>[];

  /// Whether the stay is a stop: walking inside its radius is part of it.
  bool get isStop => stillSeen || promoted;

  void addInsideFix(DwellFix fix) {
    insideFixes.add(fix);
    if (insideFixes.length > StopSitePolicy.maximumDwellRunFixes) {
      insideFixes.removeAt(0);
    }
  }
}

/// Whether a fix moves, is quiet, or carries no evidence either way.
enum _FixEvidence { moving, quiet, unknown }

/// What a fix does to its stay: promote it to a stop around [promote], and
/// the stop record change to store with the fix.
final class _StopTransition {
  const _StopTransition({this.promote, this.change});

  final StopSiteAnchor? promote;
  final TrackStopChange? change;
}

/// What follows one fix's commit (FLT-02).
final class _FixEffects {
  const _FixEffects({
    required this.status,
    required this.accepted,
    required this.apply,
  });

  /// The status the fix's decision emits.
  final TrackerStatus status;

  /// Whether a new accepted point was stored.
  final bool accepted;

  /// Health events, acknowledgement, streams and, outside a batch, the
  /// upload trigger.
  final Future<void> Function({required bool inBatch}) apply;
}

/// What deciding and storing one fix reads and writes: the repository
/// itself, or one ingest batch's transaction (FLT-02).
abstract final class _PointStore {
  bool get recordsContinuity;
  bool get recordsStops;
  bool get recordsEpochs;
  bool get recordsDecisionTails;
  Future<Track?> findActiveTrack();
  Future<TrackPoint?> findLastRawPoint(String trackId);
  Future<TrackPoint?> findLastAcceptedPoint(String trackId,
      {String? segmentId});
  Future<TrackingConfigurationEpoch?> activeConfigurationEpoch(String trackId);
  Future<DecisionTail?> decisionTail(String trackId,
      {required String segmentId});
  Future<TrackStop?> findOpenTrackStop(String trackId);
  Future<PointAppendResult> append(
    PointWriteRequest request,
    TrackingContinuityDecision? continuity,
    TrackStopChange? stop,
    String segmentId,
  );
}

/// The per-fix path: exactly the capabilities the repository implements.
final class _RepositoryPointStore implements _PointStore {
  const _RepositoryPointStore(this.store);

  final TrackRepository store;

  @override
  bool get recordsContinuity => store is ContinuityTrackRepository;
  @override
  bool get recordsStops => store is TrackStopRepository;
  @override
  bool get recordsEpochs => store is ActiveConfigurationEpochRepository;
  @override
  bool get recordsDecisionTails => store is DecisionTailRepository;

  @override
  Future<Track?> findActiveTrack() => store.findActiveTrack();
  @override
  Future<TrackPoint?> findLastRawPoint(String trackId) =>
      (store as ContinuityTrackRepository).findLastRawPoint(trackId);
  @override
  Future<TrackPoint?> findLastAcceptedPoint(
    String trackId, {
    String? segmentId,
  }) =>
      store.findLastAcceptedPoint(trackId, segmentId: segmentId);
  @override
  Future<TrackingConfigurationEpoch?> activeConfigurationEpoch(
    String trackId,
  ) =>
      (store as ActiveConfigurationEpochRepository)
          .activeConfigurationEpoch(trackId);
  @override
  Future<DecisionTail?> decisionTail(
    String trackId, {
    required String segmentId,
  }) =>
      (store as DecisionTailRepository)
          .decisionTail(trackId, segmentId: segmentId);
  @override
  Future<TrackStop?> findOpenTrackStop(String trackId) =>
      (store as TrackStopRepository).findOpenTrackStop(trackId);

  @override
  Future<PointAppendResult> append(
    PointWriteRequest request,
    TrackingContinuityDecision? continuity,
    TrackStopChange? stop,
    String segmentId,
  ) async {
    final repository = store;
    if (repository is TrackStopRepository && stop != null) {
      return (repository as TrackStopRepository)
          .appendPointWithStop(request, continuity, stop);
    }
    if (repository is ContinuityTrackRepository) {
      return (repository as ContinuityTrackRepository)
          .appendPointWithContinuity(request, continuity);
    }
    return PointAppendResult(
      point: await repository.appendPoint(request),
      segmentId: segmentId,
      duplicate: false,
    );
  }
}

/// One ingest batch: every read and append goes through its transaction.
final class _SessionPointStore implements _PointStore {
  const _SessionPointStore(this.session);

  final PointIngestSession session;

  @override
  bool get recordsContinuity => true;
  @override
  bool get recordsStops => true;
  @override
  bool get recordsEpochs => true;
  @override
  bool get recordsDecisionTails => true;

  @override
  Future<Track?> findActiveTrack() => session.findActiveTrack();
  @override
  Future<TrackPoint?> findLastRawPoint(String trackId) =>
      session.findLastRawPoint(trackId);
  @override
  Future<TrackPoint?> findLastAcceptedPoint(
    String trackId, {
    String? segmentId,
  }) =>
      session.findLastAcceptedPoint(trackId, segmentId: segmentId);
  @override
  Future<TrackingConfigurationEpoch?> activeConfigurationEpoch(
    String trackId,
  ) =>
      session.activeConfigurationEpoch(trackId);
  @override
  Future<DecisionTail?> decisionTail(
    String trackId, {
    required String segmentId,
  }) =>
      session.decisionTail(trackId, segmentId: segmentId);
  @override
  Future<TrackStop?> findOpenTrackStop(String trackId) =>
      session.findOpenTrackStop(trackId);
  @override
  Future<PointAppendResult> append(
    PointWriteRequest request,
    TrackingContinuityDecision? continuity,
    TrackStopChange? stop,
    String segmentId,
  ) =>
      session.append(request, continuity, stop);
}
