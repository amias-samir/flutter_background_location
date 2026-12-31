import 'dart:async';
import 'dart:collection';
import 'dart:io' show File;
import 'dart:math' as math;

import 'package:flutter/foundation.dart' show kDebugMode;
import 'package:flutter/widgets.dart';
import 'package:path/path.dart' as path_util;
import 'package:path_provider/path_provider.dart' show getTemporaryDirectory;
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
import '../domain/package_version.dart';
import '../domain/permission_state.dart';
import '../domain/persisted_tracking_config.dart';
import '../domain/route_geometry.dart';
import '../domain/route_recording_detail.dart';
import '../domain/route_storage.dart';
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
import '../export/running_exports.dart';
import '../export/share_folder.dart';
import '../export/track_export_service.dart';
import 'route_detail_service.dart';
import 'route_map_service.dart';
import 'route_storage_service.dart';
import 'route_upkeep.dart';
import '../domain/route_map.dart';
import '../storage/route_map_repository.dart';
import '../export/track_export_v2_service.dart';
import '../export/trip_export_service.dart';
import '../platform/native_tracker_adapter.dart';
import '../platform/tracker_adapter.dart';
import 'point_ingest.dart';
import '../storage/late_fix_repository.dart';
import '../storage/redacted_error.dart';
import '../storage/route_storage_repository.dart';
import '../storage/sqlite_track_repository.dart';
import '../storage/summary_upkeep_repository.dart';
import '../storage/track_repository.dart';
import '../storage/trip_repository.dart';
import '../upload/track_uploader.dart';
import '../upload/tracking_batch_uploader.dart';
import 'capture_silence.dart';
import 'continuity_gap_detector.dart';
import 'held_fixes.dart';
import 'motion_gate.dart';
import 'native_calls.dart';
import 'route_decision_engine.dart';
import 'derived_geometry_service.dart';
import 'route_geometry_assembler.dart';
import 'sleep_proof_timers.dart';
import 'tracking_privacy_service.dart';
import 'upload_cadence.dart';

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
  /// Refuse the switch while the current owner's route is being recorded. A
  /// paused or interrupted route stays with its owner.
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
///
/// [TrackHistoryChangeKind.updated] also follows when the package has worked
/// out something about a route in the background, such as its totals or its
/// cleaned view. That happens at most once a second, however many routes are
/// prepared.
final class TrackHistoryEvent {
  const TrackHistoryEvent({required this.kind, this.trackId});

  /// Kind of history mutation.
  final TrackHistoryChangeKind kind;

  /// The route that changed, or null when several did: read the whole list
  /// and an open map again then.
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

  /// Ends the current day and leaves the Trip open. A paused or interrupted
  /// day can be ended too.
  Future<TripLifecycleResult> endCurrentDay({
    String reason = 'day_completed',
    String? operationId,
  });

  /// Starts the next day of [tripId], or goes on with its current day when
  /// that has not ended.
  ///
  /// Without [config], a new day records with the choices of the last one,
  /// under the rules of this version of the package. A completed Trip needs
  /// [confirmCompletedTripContinuation].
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
  /// Opens the package for [owner] and returns its controller.
  ///
  /// Leave [owner] out only in an app without accounts. Where people sign in,
  /// pass who did: without it they would all see the same routes.
  static Future<TrackingController> open({
    TrackingOwner owner = TrackingOwner.local,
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
      await client.healthSnapshot();
      await client._publishSessionSnapshot();
      return _OwnerBoundTrackingController(client, owner);
    } on Object {
      try {
        // The phone may go on recording; the next open takes over.
        await client._close();
      } on Object {
        // Preserve the initialization failure; partial cleanup is best effort.
      }
      rethrow;
    }
  }

  /// Opens the same owner-bound tracking client with the additive multi-day
  /// Trip API exposed in its static type.
  static Future<TrackingTripController> openWithTrips({
    TrackingOwner owner = TrackingOwner.local,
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

  /// The current track as the package repository's last change left it
  /// (FLT-05). Session snapshots after a fix, an activity reading or a status
  /// use it instead of querying the current track again. Null for a host
  /// repository, which may tell about changes less often.
  (Track?,)? get _knownCurrentTrack {
    final store = _store;
    return store is SqliteTrackRepository ? (store.latestCurrentTrack,) : null;
  }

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
  late final SleepProofTimers _timers = SleepProofTimers(_clock);
  Timer? _batchUploadTimer;
  Timer? _uploadRecoveryTimer;
  Timer? _firstFixTimer;
  Timer? _healthWatchdogTimer;
  UploadCadence? _uploadCadence;
  bool _initialized = false;
  bool _disposed = false;
  int _readinessRevision = 0;
  int _sessionRevision = 0;

  // Opening: whether `initialize` has returned, what it waits for, and what
  // to show when it returns while older fixes are still being stored.
  bool _opened = false;
  final Completer<void> _openedEarly = Completer<void>();
  Timer? _openingTimer;
  Future<void> _openingRecovery = Future<void>.value();
  TrackerStatus? _statusWhileOpening;

  /// The route whose recording this client stores, from the command that
  /// starts it until it ends; null while the phone records none of ours.
  String? _followedTrackId;

  /// The route a command of this client is ending right now. What the phone
  /// reports about it meanwhile is the command's own effect.
  String? _closingTrackId;

  /// Above zero while older fixes are stored first and while a command ends
  /// a route: live fixes then wait in [_heldFixes]. Opening holds them too.
  int _holds = 1;
  final HeldFixes _heldFixes = HeldFixes();

  /// Whether the phone's journal may hold fixes nobody delivers again.
  bool _journalBehind = true;

  /// Fixes the phone recorded without the app that are not stored yet, while
  /// there are enough of them to mention.
  int _unsavedFixCount = 0;

  /// Why the route database stores nothing right now. Every fix waits in the
  /// phone's journal, in order, until a retry works.
  Object? _storageFailure;

  /// Steps of [_recover] that failed the last time, by name.
  Set<String> _unfinishedRecovery = const <String>{};

  /// The step the phone did not answer in the last time.
  String? _silentStep;

  /// Commands and Trip operations the user was told had failed, by ID, that
  /// the database could not forget yet. They never run later.
  final Set<String> _failedCommands = <String>{};

  /// Commands, by ID, for which this app has waited once for the phone to
  /// stop. An app that was started again while the phone still stopped has
  /// not, whatever the one before it did.
  final Set<String> _waitedForStop = <String>{};
  Timer? _retryTimer;
  Duration _retryDelay = _firstRetryDelay;
  bool _recoveryQueued = false;

  /// The phone's own report that it ended the followed recording.
  TrackerStatus? _reportedEnd;

  /// The newest status of the followed recording, as the phone sent it.
  TrackerStatus? _nativeStatus;

  /// Silence before this moment says nothing about the running capture.
  DateTime? _silentSince;

  /// Routes with fewer stored fixes than the phone recorded, and how many
  /// are missing.
  final Map<String, int> _missingFixes = <String, int>{};

  static const _firstRetryDelay = Duration(seconds: 1);
  static const _longestRetryDelay = Duration(minutes: 1);

  /// How long `initialize` waits for unfinished work before it returns.
  static const _openingPatience = Duration(seconds: 1);

  /// Fewer waiting fixes than this are stored before anyone could notice.
  static const _mentionableFixes = 20;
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

  /// Activity readings buffered for the stop hold until the fixes they
  /// precede are evaluated. Live readings wait only while a backlog of older
  /// fixes is replayed; past this bound, about five hours of five-second
  /// readings, the oldest reading is applied immediately.
  static const _maximumPendingStopReadings = 4096;
  TrackingFixState _fixState = TrackingFixState.idle;

  /// The route the next three times belong to.
  String? _timedTrackId;
  DateTime? _lastNativeFixAt;
  DateTime? _lastJournaledAt;
  DateTime? _lastCommittedAt;

  /// The route [_lastAcceptedAt] belongs to.
  String? _lastAcceptedTrackId;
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

  /// Opens the route database and the connection to the phone.
  ///
  /// Fixes the phone recorded without the app are stored in the background
  /// when there are many: this returns first, and
  /// [TrackingSessionSnapshot.unsavedFixCount] counts them down. Lifecycle
  /// commands wait until that is done.
  @override
  Future<void> initialize() {
    configuration.validate();
    if (_opened) return Future<void>.value();
    return _initializing ??= _open();
  }

  Future<void> _open() async {
    try {
      await _initialize();
      _opened = true;
    } on DatabaseException catch (error, stack) {
      _initializing = null;
      Error.throwWithStackTrace(_storageError(error), stack);
    } on Object {
      // The next call tries again.
      _initializing = null;
      rethrow;
    }
  }

  Future<void> _initialize() async {
    _ensureNotDisposed();
    WidgetsFlutterBinding.ensureInitialized();
    if (_repository == null) {
      _ownsRepository = true;
      final path = await _routeDatabasePath();
      _repository =
          ownRouteRepository?.call(path) ?? SqliteTrackRepository(path: path);
    }
    final store = _store;
    if (store is RecordingDetailRepository) {
      (store as RecordingDetailRepository)
        ..newRouteRecordingDetail = recordingDetail
        ..recordsDiagnosticHealthEvents = recordsDiagnostics;
    }
    if (store is SummaryUpkeepRepository) {
      (store as SummaryUpkeepRepository).beforeBackgroundRefresh = () async {
        await _initializing;
        await _pointsSettled();
      };
    }
    await _store.initialize();
    await _noteRoutesLost();
    await _applyRouteBackup(store);
    _currentTrackSubscription ??= _store.currentTrackStream.listen((track) {
      unawaited(_publishSessionSnapshot(knownTrack: (track,)));
    });
    _exportFileWriter ??= PublicDownloadsExportWriter(
      directoryName: configuration.exportDirectoryName,
      includeInBackup: configuration.includeRoutesInBackup,
    );
    _exportService ??= TrackExportService(
      repository: _store,
      fileWriter: _exportFileWriter!,
    );
    _batchUploader ??= _createBatchUploader();
    _appLifecycle ??= AppLifecycleListener(onResume: _onAppResumed);

    _locationSubscription ??= _tracker.locationStream.listen(
      _enqueueLocation,
      onError: (Object error, StackTrace stackTrace) => _followPhoneSoon(),
    );
    _activitySubscription ??= _tracker.activityStream.listen(
      _handleActivity,
      onError: (Object error, StackTrace stackTrace) {
        _stopActivitySourceFailed = true;
        unawaited(
          _safeHealthEvent(
            trackId: _currentStatus.trackId,
            type: 'activity_stream_failed',
            details: <String, Object?>{'error': redactedError(error)},
          ),
        );
      },
    );
    _nativeStatusSubscription ??= _tracker.statusStream.listen(
      _handleNativeStatus,
      onError: (Object error, StackTrace stackTrace) => _followPhoneSoon(),
    );

    final nativeTracker = _tracker as Object;
    if (nativeTracker is NativeRecordingDetailAdapter) {
      nativeTracker.applyRecordingDetail(recordingDetail);
    }
    await _askTwice(_tracker.initialize);
    _capabilityReport = await _askTwice(_tracker.capabilities);
    final tracker = _tracker as Object;
    if (tracker is NativeProtocolAdapter) {
      try {
        _journaledDecisionInputs =
            (await _askTwice(tracker.protocolInfo)).supports(
          NativeTrackingCapabilities.journaledDecisionInputs,
        );
      } on Object {
        _journaledDecisionInputs = false;
      }
    }

    _initialized = true;
    _openingTimer = Timer(_openingPatience, _openNow);
    _openingRecovery = _serialize(() async {
      await _lookAhead();
      await _recover();
    }).catchError((Object _) {}).whenComplete(_finishOpening);
    await Future.any<void>(
      <Future<void>>[_openingRecovery, _openedEarly.future],
    );
    await _publishSessionSnapshot();
  }

  /// Asks again when the first answer is an error: right after the app
  /// started, the phone's side may not be ready yet.
  static Future<T> _askTwice<T>(Future<T> Function() question) async {
    try {
      return await askPhone(question);
    } on Object {
      return askPhone(question);
    }
  }

  /// Lets `initialize` return although older fixes are still being stored,
  /// or the phone or the database keeps recovery waiting.
  void _openNow() {
    if (_disposed || _openedEarly.isCompleted) return;
    _openedEarly.complete();
    final status = _statusWhileOpening;
    if (status != null) _emitStatus(status);
  }

  /// Finds out what to show should opening return before recovery is done:
  /// a recording that goes on is one, anything else is being brought in
  /// order first.
  Future<void> _lookAhead() async {
    try {
      final active = await _store.findActiveTrack();
      if (active == null) return;
      TrackerStatus shown(TrackerLifecycle lifecycle) => TrackerStatus(
            lifecycle: lifecycle,
            trackId: active.id,
            lastPointAt: active.lastPointAt,
          );
      _statusWhileOpening = shown(TrackerLifecycle.stopping);
      if (await _phoneRecords(active.id) ?? false) {
        _statusWhileOpening = shown(TrackerLifecycle.tracking);
      }
    } on Object {
      // Recovery reports it.
    }
  }

  void _finishOpening() {
    _openingTimer?.cancel();
    _statusWhileOpening = null;
    _releaseHold();
    if (_disposed) return;
    _startUploadRecoveryLoop();
    unawaited(_triggerAllUploads());
    unawaited(_quietly(_replaceDamagedDatabase));
  }

  /// Longest check of a large route database. Nothing waits for it.
  static const _databaseCheckLimit = Duration(minutes: 5);

  /// Looks for damage in a route database whose check before opening took
  /// longer than the app waits. On Android the first read of a damaged page
  /// would delete the whole file, so what is readable moves to a new one
  /// right away; fixes wait in the phone's journal meanwhile.
  Future<void> _replaceDamagedDatabase() async {
    final tracker = _tracker as Object;
    final store = _store;
    if (!_ownsRepository ||
        store is! SqliteTrackRepository ||
        tracker is! RouteDatabaseCheckAdapter ||
        !await tracker
            .isRouteDatabaseDamaged(store.path)
            .timeout(_databaseCheckLimit)) {
      return;
    }
    // What the database itself said: only that tells a full phone.
    Object? cause;
    try {
      await _serialize(() async {
        try {
          await _openAgain(
            store,
            () => tellPhone(() => tracker.setAsideRouteDatabase(store.path)),
          );
        } on Object catch (error) {
          cause = error;
          rethrow;
        }
      });
    } on Object catch (error) {
      // The phone was full, or did not move the file. Without a database
      // nothing is stored; recovery opens it again.
      if (!store.isOpen) _reportStorageFailure(cause ?? error);
      rethrow;
    }
    await _applyRouteBackup(store);
    _followPhoneSoon();
    await _publishSessionSnapshot();
    await _announceRestored();
  }

  /// Closes the route database once no fix is being stored, lets
  /// [inBetween] move its file away and opens it again, which reads what a
  /// damaged file still holds.
  Future<void> _openAgain(
    SqliteTrackRepository store,
    Future<void> Function() inBetween,
  ) async {
    final opened = _pointTail.then((_) async {
      _decisionEngine = null;
      _policyEpoch = null;
      await store.replaceDamagedDatabase(inBetween);
    });
    _pointTail = opened.catchError((Object _) {});
    await opened;
  }

  /// Repairs what a damaged route database left undone while the app runs:
  /// an opening that failed, as when the phone was full, and a damaged file
  /// that could not be read when the phone records a route nobody knows. That
  /// route is most likely in the file, and without it the recording would be
  /// ended as nobody's.
  Future<void> _reopenStorage() async {
    final store = _store;
    if (!_ownsRepository || store is! SqliteTrackRepository) return;
    var deleted = false;
    if (store.isOpen) {
      deleted = await _databaseFileIsGone(store);
      if (!deleted) {
        if (!store.routesWaitForOpening) return;
        final recorded = (await askPhone(_tracker.runtimeState)).trackId;
        if (recorded == null || await store.getTrack(recorded) != null) return;
      }
    }
    if (deleted) {
      await _replaceDeletedDatabase(store);
    } else {
      await _openAgain(store, () async {});
    }
    await _applyRouteBackup(store);
    await _publishSessionSnapshot();
    unawaited(_quietly(_announceRestored));
  }

  /// Whether the file of the open route database has no name any more.
  /// Android deletes a database at the first damaged page a read comes
  /// across; every statement fails from then on.
  static Future<bool> _databaseFileIsGone(SqliteTrackRepository store) async =>
      path_util.isAbsolute(store.path) && !await File(store.path).exists();

  /// Goes on in a new database after Android deleted the open one. The phone
  /// kept that file open and writes it out as the damaged copy, from which
  /// the routes are read back; when it could not, the routes are lost and the
  /// health report says so.
  Future<void> _replaceDeletedDatabase(SqliteTrackRepository store) async {
    final tracker = _tracker as Object;
    await _openAgain(store, () async {
      if (tracker is RouteDatabaseCheckAdapter) {
        await tellPhone(() => tracker.setAsideRouteDatabase(store.path));
      }
    });
    if (tracker is RouteDatabaseStatusAdapter) {
      final usual =
          path_util.join(await getDatabasesPath(), configuration.databaseName);
      // The database is open, so nothing moves; only the answer matters.
      final placed = await askPhone(
        () => tracker.placeRouteDatabase(
          path: usual,
          includeInBackup: configuration.includeRoutesInBackup,
        ),
      );
      if (placed.routesLost) {
        _routesLost = true;
        _routesLostNoted = false;
        await _noteRoutesLost();
      }
    }
    await _observeHealth();
  }

  /// Hears that routes came back from a damaged database.
  void Function()? _onRoutesRestored;

  /// Once they are all there, lists and maps show them, and the uploads that
  /// waited go on.
  Future<void> _announceRestored() async {
    final store = _store;
    if (store is! SummaryUpkeepRepository) return;
    final restored = await (store as SummaryUpkeepRepository).routesRestored;
    if (_disposed) return;
    _onRoutesRestored?.call();
    // The health report says that some have to wait.
    if (!restored) await _observeHealth();
    if (restored) await _triggerAllUploads();
  }

  /// Whether finished routes are still being read from a damaged database.
  bool get _routesIncomplete {
    final store = _store;
    return store is SummaryUpkeepRepository &&
        (store as SummaryUpkeepRepository).routesIncomplete;
  }

  bool get _routesWaitForOpening {
    final store = _store;
    return store is SummaryUpkeepRepository &&
        (store as SummaryUpkeepRepository).routesWaitForOpening;
  }

  /// The user may come back from system settings, or a missed report may have
  /// left the app behind the phone.
  void _onAppResumed() {
    if (!_initialized || _disposed) return;
    _timers.catchUp();
    _uploadWhenDue();
    unawaited(_observeHealth());
    _followPhoneSoon();
  }

  /// Runs [_recover] after the commands in progress. One run answers any
  /// number of reports.
  void _followPhoneSoon() {
    if (!_initialized || _disposed || _recoveryQueued) return;
    _recoveryQueued = true;
    unawaited(
      _serialize(() async {
        _recoveryQueued = false;
        await _recover();
      }).catchError((Object _) {
        _recoveryQueued = false;
      }),
    );
  }

  /// Finishes what an earlier run or a failed command left undone, then
  /// brings the routes in line with what the phone does.
  ///
  /// Runs when the app opens or comes to the front, when the phone reports
  /// something unexpected and again after a failure; repeating it changes
  /// nothing. A step that fails is reported and tried again later. It keeps
  /// neither the other steps nor the app from working.
  Future<void> _recover() async {
    final unfinished = <String>{};
    final silentBefore = _silentStep;
    _silentStep = null;
    Future<void> step(String name, Future<void> Function() run) async {
      if (_disposed) return;
      if (_silentStep != null) {
        unfinished.add(name);
        return;
      }
      try {
        await run();
      } on Object catch (error) {
        unfinished.add(name);
        // A phone that is silent now would keep every other step waiting as
        // well, and the user's next command behind them. When only this step
        // gets no answer, the next run goes on without it.
        if (error is TrackingNativeException &&
            error.code == 'native_call_timeout' &&
            name != silentBefore) {
          _silentStep = name;
        }
        if (_unfinishedRecovery.contains(name)) return;
        await _safeHealthEvent(
          type: 'recovery_step_failed',
          details: <String, Object?>{
            'step': name,
            'error': redactedError(error),
          },
        );
      }
    }

    await step('route_storage', _reopenStorage);
    await step('notification_action', _applyPendingNativeUserAction);
    await step('lifecycle_command', _recoverPendingLifecycleCommand);
    await step('configuration', _recoverPendingConfigurationUpdates);
    await step('trip_operations', _recoverPendingTripOperations);
    await step('recording', _reconcile);
    if (_latestReadiness == null) {
      await step('readiness', () async {
        _readinessFrom(
          await askPhone(_tracker.permissions),
          await _capabilities(),
        );
        await _publishSessionSnapshot();
      });
    }
    if (_disposed) return;
    _unfinishedRecovery = unfinished;
    if (unfinished.isEmpty && _storageFailure == null) {
      _retryTimer?.cancel();
      _retryTimer = null;
      _retryDelay = _firstRetryDelay;
      _reportUnsavedFixes(0);
    } else {
      _retryLater();
    }
  }

  void _retryLater() {
    if (_disposed || _retryTimer != null) return;
    _retryTimer = _timers.start(_retryDelay, () {
      _retryTimer = null;
      _followPhoneSoon();
    });
    final doubled = _retryDelay * 2;
    _retryDelay = doubled > _longestRetryDelay ? _longestRetryDelay : doubled;
  }

  /// Where the route database is, after moving it out of the phone's backup
  /// or back in when the host's choice differs from where it lies.
  ///
  /// Throws when the phone does not answer: it may still be moving the
  /// file, and opening one that moves could split the routes in two.
  Future<String> _routeDatabasePath() async {
    final path =
        path_util.join(await getDatabasesPath(), configuration.databaseName);
    final include = configuration.includeRoutesInBackup;
    final tracker = _tracker as Object;
    try {
      if (tracker is RouteDatabaseStatusAdapter) {
        final placed = await tellPhone(
          () =>
              tracker.placeRouteDatabase(path: path, includeInBackup: include),
        );
        _backupChoiceFailure =
            placed.backupProtected ? null : placed.reason ?? 'unknown';
        _routesLost = placed.routesLost;
        return placed.path;
      }
      if (tracker is RouteBackupAdapter) {
        return await tellPhone(
          () => tracker.prepareRouteDatabase(
            path: path,
            includeInBackup: include,
          ),
        );
      }
    } on Object catch (error) {
      if (error is TrackingNativeException &&
          error.code == 'native_call_timeout') {
        rethrow;
      }
      _backupChoiceFailure = 'unknown';
    }
    return path;
  }

  /// Why the route database is not where the host's backup choice wants it;
  /// null when it is.
  String? _backupChoiceFailure;

  /// Whether the phone says that the route database was deleted and nothing
  /// of it could be kept.
  bool _routesLost = false;

  /// Writes down, once per loss, that the routes recorded before are gone.
  Future<void> _noteRoutesLost() async {
    if (!_routesLost || _routesLostNoted) return;
    _routesLostNoted = true;
    await _safeHealthEvent(type: 'route_database_lost');
  }

  bool _routesLostNoted = false;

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
      await askPhone(
        () => tracker.applyRouteDatabaseBackup(
          path: store.path,
          includeInBackup: configuration.includeRoutesInBackup,
        ),
      );
    } on Object catch (error) {
      // Recording matters more; the next open tries again.
      _backupChoiceFailure ??= 'mark_failed';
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
      retryTimerFactory: _timers.start,
      limitTimerFactory: _timers.start,
      keepAwake: _keepPhoneAwake,
      mayUpload: _hasAllFixes,
      owner: _uploadOwner,
    );
  }

  /// False while fixes of [trackId] are still being read from a damaged
  /// database: a server that was told a route is complete takes no more.
  Future<bool> _hasAllFixes(String trackId) async {
    final store = _store;
    return store is! SummaryUpkeepRepository ||
        !await (store as SummaryUpkeepRepository).lacksFixes(trackId);
  }

  Future<void> _requireAllFixes(String trackId) async {
    if (await _hasAllFixes(trackId)) return;
    throw const TrackingExportException(
      code: 'routes_not_restored',
      message: 'Part of this route is still in the damaged database. The next '
          'start of the app tries to read it again.',
    );
  }

  /// Keeps the phone awake for one upload while a route records; the result
  /// lets it go again. An upload never waits for it for long, nor fails.
  Future<void Function()?> _keepPhoneAwake() async {
    final tracker = _tracker as Object;
    if (tracker is! ProcessorHoldAdapter) return null;
    try {
      final hold = await askPhone(tracker.holdProcessor);
      if (hold == null) return null;
      return () => unawaited(
            _quietly(() => askPhone(() => tracker.releaseProcessor(hold))),
          );
    } on Object {
      return null;
    }
  }

  /// Uploads [owner]'s routes from now on. The previous owner's unsent work
  /// stays in the outbox until that owner returns; a request already on its
  /// way finishes, but no further one starts.
  void _bindOwner(TrackingOwner owner) {
    _uploadOwner = owner;
    _tripRevision += 1;
    _latestPoint = null;
    _timeFixesOf(null);
    _lastAcceptedTrackId = null;
    _lastAcceptedAt = null;
    _missingFixes.clear();
    if (_currentHealth case final known?) {
      // Until the next report, only what is true of the phone.
      _currentHealth = TrackingHealthSnapshot(
        observedAt: known.observedAt,
        status: const TrackerStatus(lifecycle: TrackerLifecycle.idle),
        readiness: known.readiness,
        nativeProtocol: known.nativeProtocol,
        providerState: known.providerState,
        issues: _readinessIssues(known.readiness),
      );
    }
    final previous = _batchUploader;
    if (previous == null) return;
    unawaited(previous.dispose());
    _batchUploader = _createBatchUploader();
    _startUploadRecoveryLoop();
    unawaited(_triggerAllUploads());
  }

  /// Brings the routes in line with what the phone does now. It goes on
  /// with the recording of the current route, takes over one the phone
  /// started again by itself, stops one that is not ours, and closes a route
  /// the phone no longer records.
  Future<void> _reconcile() async {
    final ended = _reportedEnd;
    _reportedEnd = null;
    final recording = await askPhone(_tracker.isRunning);
    final native = await askPhone(_tracker.runtimeState);
    final active = await _store.findActiveTrack();
    if (recording) {
      final nativeTrackId = native.trackId;
      if (active != null &&
          (nativeTrackId == null || nativeTrackId == active.id)) {
        return _continueCapture(active, native);
      }
      final recorded =
          nativeTrackId == null ? null : await _store.getTrack(nativeTrackId);
      if (active == null && recorded != null && _canAdopt(recorded)) {
        return _adoptRunningTrack(recorded, native);
      }
      if (nativeTrackId != null) {
        if (recorded == null && _routesWaitForOpening) {
          // Nobody knows the route, but a damaged database that could not
          // be read may. The phone goes on recording until it was.
          throw const TrackingStorageException(
            code: 'route_storage_unavailable',
            message: 'The route that is being recorded is in a damaged '
                'database that could not be read yet. It is tried again; the '
                'phone keeps every fix.',
          );
        }
        await _stopUnknownCapture(
          nativeTrackId,
          reason: active == null
              ? 'orphan_native_session'
              : 'native_database_track_mismatch',
        );
      }
      if (active != null) {
        await _closeEndedRoute(
          active,
          const TrackerStatus(
            lifecycle: TrackerLifecycle.interrupted,
            message: 'Native and stored track identifiers did not match.',
          ),
          reason: 'native_database_track_mismatch',
        );
      }
    } else if (active != null) {
      final reported = ended != null &&
          (ended.trackId == null || ended.trackId == active.id);
      await _closeEndedRoute(
        active,
        reported ? ended : native,
        reported: reported,
      );
    }
    await _storeLateFixes();
    await _showResting();
  }

  /// Whether the phone records [trackId] right now, or waits to go on with
  /// it; null when it does not say.
  Future<bool?> _phoneRecords(String trackId) async {
    try {
      if (!await askPhone(_tracker.isRunning)) return false;
      final nativeTrackId = (await askPhone(_tracker.runtimeState)).trackId;
      return nativeTrackId == null || nativeTrackId == trackId;
    } on Object {
      return null;
    }
  }

  /// Goes on with [track], which the phone records.
  Future<void> _continueCapture(Track track, TrackerStatus native) async {
    if (track.status == TrackStatus.starting) {
      await _store.markTrackActive(track.id);
    }
    if (_followedTrackId != track.id) _followCapture(track);
    _nativeStatus ??= native;
    final shown = _currentStatus;
    final status = _statusFromPhone(native, track);
    if (shown.lifecycle != status.lifecycle ||
        shown.trackId != status.trackId ||
        shown.captureBlocker != status.captureBlocker) {
      _emitStatus(status);
    }
    if (_journalBehind) {
      final journaled = await _journaledFixCounts(track.id);
      await _storeJournal(trackId: track.id);
      _checkFixCounts(track.id, journaled);
    }
    _recordEndedSteps(track.id);
  }

  /// [native], a status of the recording of [track], as this client shows it.
  TrackerStatus _statusFromPhone(
    TrackerStatus native,
    Track track, {
    String? message,
  }) {
    final shown = _currentStatus.trackId == track.id ? _currentStatus : null;
    return TrackerStatus(
      lifecycle: TrackerLifecycle.tracking,
      trackId: track.id,
      lastPointAt:
          native.lastPointAt ?? shown?.lastPointAt ?? track.lastPointAt,
      message: message ?? native.message,
      motionState: native.motionState,
      samplingProfile: native.samplingProfile,
      motionEvidence: native.motionEvidence ?? shown?.motionEvidence,
      profileTransitionReason: native.profileTransitionReason,
      stepCoverage: native.stepCoverage,
      captureBlocker: native.captureBlocker,
      captureBlockedSince: native.captureBlockedSince,
    );
  }

  /// Closes [track], which the phone stopped recording without a command of
  /// this client, once everything the phone still holds is stored. [ended]
  /// is what the phone says; [reported] when it sent that by itself.
  Future<void> _closeEndedRoute(
    Track track,
    TrackerStatus ended, {
    bool reported = false,
    String? reason,
  }) async {
    final paused = reported && ended.lifecycle == TrackerLifecycle.paused;
    TrackerStatus shown(DateTime? lastPointAt) => TrackerStatus(
          lifecycle: paused
              ? TrackerLifecycle.paused
              : ended.lifecycle == TrackerLifecycle.failed
                  ? TrackerLifecycle.failed
                  : TrackerLifecycle.interrupted,
          trackId: track.id,
          lastPointAt: lastPointAt,
          message: paused
              ? null
              : ended.message ??
                  'Tracking was interrupted and requires an explicit resume.',
          motionState: ended.motionState,
          samplingProfile: ended.samplingProfile,
          motionEvidence: ended.motionEvidence,
        );
    final journaled = await _journaledFixCounts(track.id);
    try {
      if (track.status == TrackStatus.starting) {
        await _store.markTrackActive(track.id);
      }
      await _storeRest(track.id);
      if (paused) {
        await _store.pauseTrack(track.id, reason: 'native_paused');
      } else {
        await _store.interruptTrack(
          track.id,
          reason: reason ??
              (reported
                  ? 'native_${ended.lifecycle.name}'
                  : 'active_track_without_native_runner'),
        );
      }
    } on Object {
      // Nothing records any more, whether that can be stored now or not.
      _endCapture(track.id);
      await _showClosed(track, shown(track.lastPointAt));
      rethrow;
    }
    _endCapture(track.id);
    _checkFixCounts(track.id, journaled);
    await _showClosed(
      track,
      shown((await _store.getTrack(track.id))?.lastPointAt),
    );
    unawaited(_triggerUpload(track.id));
  }

  /// Shows [status], how [track] was closed. Another account's route is not
  /// this one's business: it sees its own instead.
  Future<void> _showClosed(Track track, TrackerStatus status) async {
    final owner = _uploadOwner;
    if (owner == null || owner.owns(track)) return _emitStatus(status);
    await _showResting();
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

  /// Goes on with [track], which the phone records again by itself, in a new
  /// segment that begins at its first fix.
  Future<void> _adoptRunningTrack(Track track, TrackerStatus native) async {
    final store = _store;
    if (store is LateFixRepository) {
      final first = await _firstJournaledFix(track.id);
      await (store as LateFixRepository).reopenForLateFixes(
        track.id,
        startedAt: first?.capturedAt ?? _clock(),
      );
    } else {
      await store.prepareResume(track.id);
      await store.markTrackActive(track.id);
    }
    await _safeHealthEvent(
      trackId: track.id,
      type: 'native_session_adopted',
      details: const <String, Object?>{},
    );
    _journalBehind = true;
    await _continueCapture((await _store.getTrack(track.id))!, native);
  }

  /// The oldest fix the phone still holds for [trackId], looked for in the
  /// first page of its journal.
  Future<LocationSample?> _firstJournaledFix(String trackId) async {
    final tracker = _tracker as Object;
    final List<LocationSample> fixes;
    if (tracker is PagedNativeLocationAdapter) {
      fixes = (await askPhone(tracker.pendingLocationPage)).events;
    } else {
      fixes = await askPhone(_tracker.pendingLocations);
    }
    LocationSample? first;
    for (final fix in fixes) {
      if (fix.trackId != trackId) continue;
      if (first == null || fix.capturedAt.isBefore(first.capturedAt)) {
        first = fix;
      }
    }
    return first;
  }

  /// Stops the phone from recording [trackId], which this client neither
  /// records nor may take over.
  Future<void> _stopUnknownCapture(
    String trackId, {
    required String reason,
  }) async {
    final leased = _leasedTrackId;
    if (leased != null && leased != trackId) {
      await _releaseNativeCommandLease(leased);
    }
    final stopped = await _haltCapture(
      trackId,
      () => _tracker.stop(trackId: trackId, reason: reason),
    );
    if (!stopped) throw _stillStopping();
    await _releaseNativeCommandLease(trackId);
    _journalBehind = true;
  }

  /// Shows the route that waits to be resumed, or that there is none.
  Future<void> _showResting() async {
    final resting = await _restingTrack();
    final shown = _currentStatus;
    if (resting == null) {
      if (shown.lifecycle == TrackerLifecycle.idle && shown.trackId == null) {
        return;
      }
      return _emitStatus(const TrackerStatus(lifecycle: TrackerLifecycle.idle));
    }
    final lifecycle = resting.status == TrackStatus.paused
        ? TrackerLifecycle.paused
        : TrackerLifecycle.interrupted;
    if (shown.trackId == resting.id &&
        (shown.lifecycle == lifecycle ||
            // Says why the route was interrupted.
            shown.lifecycle == TrackerLifecycle.failed &&
                lifecycle == TrackerLifecycle.interrupted)) {
      return;
    }
    _emitStatus(
      TrackerStatus(
        lifecycle: lifecycle,
        trackId: resting.id,
        lastPointAt: resting.lastPointAt,
      ),
    );
  }

  /// The newest paused or interrupted route of the bound owner.
  Future<Track?> _restingTrack() {
    final owner = _uploadOwner;
    final store = _store;
    return owner != null && store is OwnerScopedTrackRepository
        ? (store as OwnerScopedTrackRepository)
            .findLatestPausedTrackForOwner(owner)
        : store.findLatestPausedTrack();
  }

  /// From now on the phone's fixes for [track] are stored as they arrive, a
  /// silent GPS is noticed and batches are uploaded. [started] when a command
  /// just started the capture, whose first fix is then awaited.
  void _followCapture(Track track, {bool started = false}) {
    _followedTrackId = track.id;
    _timeFixesOf(track.id);
    _reportedEnd = null;
    _nativeStatus = null;
    _motionGate = MotionGate(track.config);
    _beginFixAcquisition(
      track,
      awaitFirstFix: started || track.acceptedPointCount == 0,
    );
    _scheduleBatchUploads(track.id, track.config);
  }

  void _endCapture(String trackId) {
    if (_followedTrackId == trackId) {
      _followedTrackId = null;
      _clearFixAcquisition();
    }
    _cancelBatchUploads(trackId);
  }

  /// Lets the phone name the Stop of its notification by what it does for
  /// [trackId]: it ends a day of a Trip, or the route
  /// ([_completeFromNotification]). The button does the same either way, so
  /// a database that cannot say leaves the general name.
  Future<void> _noteStopMeaning(String trackId) async {
    final tracker = _tracker;
    if (tracker is! StopMeaningAdapter) return;
    final store = _store;
    var endsDay = false;
    if (store is TripDayRepository) {
      try {
        endsDay = await (store as TripDayRepository).tripOfDay(trackId) != null;
      } on Object {
        endsDay = false;
      }
    }
    (tracker as StopMeaningAdapter).noteStopMeaning(trackId, endsDay: endsDay);
  }

  /// Has the phone record [track], which is active already so that an
  /// immediate first fix can be stored.
  ///
  /// An error, or no answer, still counts as started when the phone records
  /// the route anyway.
  Future<void> _startCapture(Track track, {bool resume = false}) async {
    if (_journalBehind) await _storeJournal(trackId: track.id);
    _followCapture(track, started: true);
    try {
      await _bindNativeCommandLease(track.id);
      await _noteStopMeaning(track.id);
      await tellPhone(
        () => resume
            ? _tracker.resume(trackId: track.id, config: track.config)
            : _tracker.start(trackId: track.id, config: track.config),
      );
    } on Object {
      await _dropNativeCommandLease(track.id);
      if (await _phoneRecords(track.id) ?? false) return;
      _endCapture(track.id);
      rethrow;
    }
  }

  /// Records [track], just created or prepared to resume. When the phone
  /// refuses, the route is left interrupted, so it can be resumed.
  Future<void> _beginRecording(
    Track track, {
    bool resume = false,
    required String failureReason,
    Future<void> Function(String trackId)? beforeCapture,
  }) async {
    _emitStatus(
      TrackerStatus(lifecycle: TrackerLifecycle.starting, trackId: track.id),
    );
    try {
      await beforeCapture?.call(track.id);
      // Mark active before native capture starts so an immediate first fix is
      // never rejected merely because the database is still "starting".
      await _store.markTrackActive(track.id);
      // A pause or completion that never finished must not end this later.
      await _forgetLifecycleCommand(track.id);
      await _startCapture(track, resume: resume);
    } on Object catch (error) {
      _endCapture(track.id);
      try {
        await _store.interruptTrack(track.id, reason: failureReason);
      } on Object {
        _retryLater();
      }
      _emitStatus(
        TrackerStatus(
          lifecycle: TrackerLifecycle.failed,
          trackId: track.id,
          message: redactedError(error),
        ),
      );
      rethrow;
    }
    _emitStatus(
      _statusFromPhone(
        _nativeStatus ??
            const TrackerStatus(lifecycle: TrackerLifecycle.tracking),
        track,
      ),
    );
  }

  Future<void> _forgetLifecycleCommand(String trackId) async {
    final pending = await _store.findPendingLifecycleCommand();
    if (pending == null || pending.trackId != trackId) return;
    await _store.clearPendingLifecycleCommand(pending.id);
  }

  /// Has the phone stop recording [trackId] with [command], after its newest
  /// steps were stored. False when the phone accepted and still records once
  /// the wait is over: it may be done a moment later.
  ///
  /// Android goes on recording for some seconds after it took a pause or
  /// stop, while it fetches its last fixes and steps, also when its answer
  /// then failed. So the phone is watched for that long before anything is
  /// concluded, and a question that fails meanwhile is asked again.
  ///
  /// Throws only while the phone may still record the route: an error after
  /// it stopped changes nothing. When the phone falls silent, a command it
  /// had accepted counts as carried out, any other as refused.
  Future<bool> _haltCapture(
    String trackId,
    Future<void> Function() command,
  ) async {
    var told = false;
    (Object, StackTrace)? failure;
    try {
      await _bindNativeCommandLease(trackId);
      await _recordFinalSteps(trackId);
      told = true;
      await tellPhone(command);
    } on Object catch (error, stack) {
      failure = (error, stack);
      await _dropNativeCommandLease(trackId);
    }
    // A phone that gave no answer had its time already, and one whose
    // command lease refused never began.
    final records = told && !_refusedOutright(failure?.$1)
        ? await _recordsAfterHalt(trackId)
        : await _phoneRecords(trackId);
    if (records ?? failure != null) {
      if (failure != null) Error.throwWithStackTrace(failure.$1, failure.$2);
      await _dropNativeCommandLease(trackId);
      return false;
    }
    // Fixes it journaled last may not have been delivered.
    _journalBehind = true;
    return true;
  }

  static bool _isTimeout(Object? error) =>
      error is TrackingNativeException && error.code == 'native_call_timeout';

  /// Whether [error] says that the phone did nothing with a command, or had
  /// all the time it needs.
  static bool _refusedOutright(Object? error) =>
      _isTimeout(error) ||
      error is TrackingNativeException &&
          error.code.startsWith('native_command_');

  /// Whether the phone still records [trackId] once it had the time a pause
  /// or stop takes; null when it does not say.
  Future<bool?> _recordsAfterHalt(String trackId) async {
    final watch = Stopwatch()..start();
    for (var look = 0; looksAgainAtStop(look, watch.elapsed); look += 1) {
      try {
        if (!await askPhone(_tracker.isRunning)) return false;
      } on Object catch (error) {
        // A silent phone is not asked a hundred times.
        if (_isTimeout(error)) return null;
      }
      await untilNextStopLook();
    }
    return _phoneRecords(trackId);
  }

  /// The phone accepted a pause or stop and has not carried it out in time.
  static TrackingNativeException _stillStopping() =>
      const TrackingNativeException(
        code: 'native_call_timeout',
        message: 'The phone took the command and still records. The route '
            'is closed as soon as the phone has stopped.',
      );

  /// Ends the recording of [track]: the phone stops with [halt], when it
  /// holds the route, then every fix and step it still has is stored, then
  /// [store] closes the route.
  ///
  /// A phone that refuses goes on recording, and so does the app: [forget]
  /// drops the command, so it never runs later by itself. When the route
  /// cannot be closed after the phone stopped, the command stays pending and
  /// [_recover] finishes it. So it does when the phone accepted and takes
  /// longer than the app waits (`native_call_timeout`): the route is closed
  /// as the user asked once the phone has stopped, never as one that broke
  /// off. While [recovering] the caller is [_recover] itself, a phone that
  /// does not answer is asked again later, and one that still records after
  /// this app's second wait keeps recording.
  Future<void> _closeCapture(
    Track track, {
    required Future<void> Function() store,
    Future<void> Function()? halt,
    (String id, Future<void> Function() run)? forget,
    bool recovering = false,
  }) async {
    _closingTrackId = track.id;
    try {
      await _holdingLiveFixes(() async {
        if (halt != null) {
          final bool stopped;
          try {
            stopped = await _haltCapture(track.id, halt);
          } on Object {
            if (forget != null &&
                (!recovering || (await _phoneRecords(track.id) ?? false))) {
              await _forgetCommand(forget.$1, forget.$2);
            }
            _closingTrackId = null;
            if (!recovering) await _showUnclosed(track);
            rethrow;
          }
          if (!stopped) {
            _closingTrackId = null;
            final waitedBefore =
                forget == null || !_waitedForStop.add(forget.$1);
            if (recovering) {
              // An app that was started again waits once more first: given
              // up now, the command would end as a route that broke off.
              if (forget != null && waitedBefore) {
                await _forgetCommand(forget.$1, forget.$2);
              }
            } else {
              // Not [_reconcile]: a phone that stops just now would make the
              // route one that broke off. The command is finished instead.
              _emitStatus(
                _statusFromPhone(
                  _nativeStatus ??
                      const TrackerStatus(lifecycle: TrackerLifecycle.tracking),
                  track,
                ),
              );
              _followPhoneSoon();
            }
            throw _stillStopping();
          }
        }
        final journaled = await _journaledFixCounts(track.id);
        try {
          await _storeRest(track.id);
          await store();
        } on Object {
          _endCapture(track.id);
          if (!recovering) {
            await _showClosed(
              track,
              TrackerStatus(
                lifecycle: TrackerLifecycle.interrupted,
                trackId: track.id,
                lastPointAt: track.lastPointAt,
                message: 'The route could not be saved yet; its fixes stay in '
                    'the native journal and this is tried again.',
              ),
            );
            _retryLater();
          }
          rethrow;
        }
        _endCapture(track.id);
        _checkFixCounts(track.id, journaled);
      });
    } finally {
      _closingTrackId = null;
    }
  }

  /// Shows [track] as it goes on after the phone refused to end it.
  Future<void> _showUnclosed(Track track) async {
    try {
      await _reconcile();
    } on Object {
      _retryLater();
    }
    if (_currentStatus.lifecycle != TrackerLifecycle.stopping) return;
    // The phone does not answer: most likely nothing has changed.
    _emitStatus(
      TrackerStatus(
        lifecycle: switch (track.status) {
          TrackStatus.paused => TrackerLifecycle.paused,
          TrackStatus.interrupted => TrackerLifecycle.interrupted,
          _ => TrackerLifecycle.tracking,
        },
        trackId: track.id,
        lastPointAt: track.lastPointAt,
      ),
    );
  }

  /// Gives up the command [id], which changed nothing and is reported as
  /// failed. When the database cannot forget it now, recovery does.
  Future<void> _forgetCommand(
    String id,
    Future<void> Function() forget,
  ) async {
    _failedCommands.add(id);
    _waitedForStop.remove(id);
    try {
      await forget();
      _failedCommands.remove(id);
    } on Object {
      _retryLater();
    }
  }

  static Future<void> _quietly(Future<void> Function() action) async {
    try {
      await action();
    } on Object {
      // The caller reports the failure that led here.
    }
  }

  /// Stores what the phone still holds for [trackId], whether the route is
  /// active or closed already, and its final steps.
  Future<void> _storeRest(String trackId) async {
    await _pointTail;
    await _storeJournal(trackId: trackId);
    await _storeLateFixes(onlyTrackId: trackId);
    await _recordFinalSteps(trackId);
  }

  @override
  Future<TrackingCapabilityReport> capabilities() async {
    await initialize();
    return _capabilities();
  }

  Future<TrackingCapabilityReport> _capabilities() async =>
      _capabilityReport ??=
          await askPhone<TrackingCapabilityReport>(_tracker.capabilities);

  @override
  Future<TrackingPermissionState> permissions({bool request = false}) async {
    await initialize();
    // Nobody knows how long someone looks at a permission dialog.
    if (request) return _tracker.permissions(request: true);
    return askPhone(_tracker.permissions);
  }

  Future<TrackingReadiness> checkReadiness() async {
    await initialize();
    final readiness = _readinessFrom(
      await askPhone(_tracker.permissions),
      await _capabilities(),
    );
    unawaited(_publishSessionSnapshot());
    return readiness;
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
      final updated = _readinessFrom(permission, await _capabilities());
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
        permission.canRequestPreciseLocation
            ? TrackingReadinessAction.requestForegroundLocation
            : TrackingReadinessAction.enablePreciseLocation,
        blocking: true,
        message: permission.message,
      );
    } else if (!permission.notificationGranted &&
        permission.notificationRequired) {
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
    } else if (permission.backgroundRestricted) {
      add(
        'background_restricted',
        TrackingReadinessAction.openAppSettings,
        blocking: true,
        message: 'The battery use of this app is set to "Restricted", so the '
            'phone would stop a recording soon after it starts.',
      );
    }

    if (!permission.notificationGranted &&
        !permission.notificationRequired &&
        permission.location == LocationPermissionLevel.always) {
      // Only tells the user that a recording has stopped.
      add(
        permission.notificationRequiresSettings
            ? 'notification_permission_requires_settings'
            : 'notification_permission_recommended',
        permission.notificationRequiresSettings
            ? TrackingReadinessAction.openAppSettings
            : TrackingReadinessAction.requestNotification,
        blocking: false,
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
    if (!permission.backgroundRefreshAvailable &&
        permission.location == LocationPermissionLevel.always) {
      add(
        'background_refresh_off',
        TrackingReadinessAction.openAppSettings,
        blocking: false,
        message: 'Background App Refresh is off, for this app or in Low Power '
            'Mode. iOS may then not go on with a recording after it ended '
            'the app.',
      );
    }
    if (permission.batterySaverStopsLocation) {
      add(
        CaptureBlocker.batterySaverStopsLocation,
        TrackingReadinessAction.none,
        blocking: false,
        message: "Battery Saver delivers no location while the phone's "
            'screen is off.',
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
      // One the phone can still ask for comes before one refused for good.
      nextAction = issues
          .firstWhere(
            (issue) => _isPermissionRequestAction(issue.action),
            orElse: () => issues.first,
          )
          .action;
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

  Future<TrackStartResult> startNewTrack(TrackStartRequest request) =>
      _startNewTrack(request);

  /// [beforeCapture] runs once the route exists and before the phone is told
  /// to record it.
  Future<TrackStartResult> _startNewTrack(
    TrackStartRequest request, {
    Future<void> Function(String trackId)? beforeCapture,
  }) async {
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
        beforeCapture: beforeCapture,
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
        final other = await _otherRecordedTrack(active.id);
        if (other != null) {
          throw _recordsAnotherRoute();
        }
        await _activateExistingActiveTrack(active);
        return active.id;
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
        readiness: _readinessFrom(permission, await _capabilities()),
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
    if (_routeStorage case final storage?) {
      final deletion = RouteStorageService(
        repository: _store,
        tracker: _tracker,
        owner: owner,
      );
      // Routes that are not uploaded yet wait for the next start.
      for (final item
          in await storage.cleanupItems(owner, uploads: _uploader != null)) {
        if (item.keptBecause == null &&
            !item.trackIds.contains(retainedTrackId)) {
          await deletion.delete(item);
        }
      }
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
        throw TrackingNativeException(
          code: 'invalid_state',
          message: 'A route that is ${track.status.name} cannot be paused.',
        );
      }
      final other = await _otherRecordedTrack(track.id);
      if (other != null) {
        throw _recordsAnotherRoute();
      }
      final command = await _store.beginLifecycleCommand(
        trackId: track.id,
        type: TrackCommandType.pause,
        reason: reason,
        operationId: operationId,
      );
      await _closeCapture(
        track,
        halt: () => _tracker.pause(trackId: track.id),
        forget: (
          command.id,
          () => _store.clearPendingLifecycleCommand(command.id),
        ),
        store: () async {
          await _store.pauseTrack(
            track.id,
            reason: command.reason,
            operationId: command.operationId,
          );
          await _store.clearPendingLifecycleCommand(command.id);
        },
      );
      await _showPaused(track.id);
    });
  }

  Future<void> _showPaused(String trackId) async {
    final track = (await _store.getTrack(trackId))!;
    await _showClosed(
      track,
      TrackerStatus(
        lifecycle: TrackerLifecycle.paused,
        trackId: trackId,
        lastPointAt: track.lastPointAt,
      ),
    );
    unawaited(_triggerUpload(trackId));
  }

  /// The route the phone records instead of [trackId], if any.
  Future<String?> _otherRecordedTrack(String trackId) async {
    if (!await askPhone(_tracker.isRunning)) return null;
    final recorded = (await askPhone(_tracker.runtimeState)).trackId;
    return recorded == trackId ? null : recorded;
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
    if (existing == null) throw _noSuchRoute();
    existing.config.validate(context: 'Track.config');
    if (existing.status == TrackStatus.active ||
        existing.status == TrackStatus.starting) {
      final nativeRunning = await askPhone(_tracker.isRunning);
      final nativeTrackId = nativeRunning
          ? (await askPhone(_tracker.runtimeState)).trackId
          : null;
      if (nativeRunning &&
          (nativeTrackId == null || nativeTrackId == trackId)) {
        return;
      }
      if (nativeRunning && nativeTrackId != trackId) {
        throw _recordsAnotherRoute();
      }
      await _storeRest(trackId);
      await _store.interruptTrack(
        trackId,
        reason: 'resume_found_inactive_native_runner',
      );
      _endCapture(trackId);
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
    // Fixes the phone recorded before belong to the part that ended.
    await _storeLateFixes();
    final prepared = await _store.prepareResume(trackId);
    if (prepared.status == TrackStatus.active) return;
    await _beginRecording(
      prepared,
      resume: await _phoneRecords(trackId) ?? false,
      failureReason: 'tracker_resume_failed',
    );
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
    Future<void> Function(String trackId)? beforeCapture,
  }) async {
    // Fixes the phone still holds belong to an earlier route.
    await _quietly(_storeLateFixes);
    final trackId = await _store.createTrack(
      userId: request.owner.userId,
      organizationId: request.owner.organizationId,
      routeId: request.routeId == null
          ? null
          : createRouteId(request.routeId!, _clock()),
      config: config,
      requestedTrackId: request.requestedTrackId,
    );
    await _beginRecording(
      (await _store.getTrack(trackId))!,
      failureReason: 'tracker_start_failed',
      beforeCapture: beforeCapture,
    );
    // Only now is there a newer route; the next start tries again.
    await _quietly(
      () => _applyRecordRetention(
        owner: request.owner,
        retainedTrackId: trackId,
      ),
    );
    return TrackStartResult(
      track: (await _store.getTrack(trackId))!,
      disposition: TrackStartDisposition.created,
      readiness: readiness,
    );
  }

  Future<void> _activateExistingActiveTrack(Track active) async {
    if (await _otherRecordedTrack(active.id) != null) {
      throw TrackingConflictException(
        code: 'active_track_conflict',
        message: 'Native tracking is already active for another route.',
        trackId: active.id,
      );
    }
    if (await _phoneRecords(active.id) ?? false) {
      return _continueCapture(active, await askPhone(_tracker.runtimeState));
    }
    await _beginRecording(active, failureReason: 'tracker_start_failed');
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
    await askPhone(
      () => leaseAdapter.acquireCommandLease(
        trackId: trackId,
        sessionControlToken: token,
      ),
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
    if (await askPhone(_tracker.isRunning)) return;
    final leased = _leasedTrackId;
    if (leased != null && leased != nextTrackId) {
      await _releaseNativeCommandLease(leased);
    }
    final heldTrackId = (await askPhone(_tracker.runtimeState)).trackId;
    if (heldTrackId == null || heldTrackId == nextTrackId) return;
    final held = await _store.getTrack(heldTrackId);
    if (held == null) {
      // The database never had this route or has lost it. That is every
      // phone restored from a backup, which brings the native session back
      // but not the routes. There is nothing to keep, and no token to bind.
      await tellPhone(
        () => _tracker.stop(
          trackId: heldTrackId,
          reason: 'native_session_released',
        ),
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
    await askPhone(
      () => adapter.acquireCommandLease(
        trackId: heldTrackId,
        sessionControlToken: token,
      ),
    );
    try {
      if (!held.isTerminal) await _recordFinalSteps(heldTrackId);
      await tellPhone(
        () => _tracker.stop(
          trackId: heldTrackId,
          reason: 'native_session_released',
        ),
      );
      await _waitUntilNativeStopped();
    } finally {
      await _dropNativeCommandLease(heldTrackId);
    }
  }

  Future<void> _releaseNativeCommandLease(String trackId) async {
    if (_leasedTrackId == trackId) _leasedTrackId = null;
    final adapter = _tracker;
    if (adapter is CommandLeaseTrackerAdapter) {
      await askPhone(
        () => (adapter as CommandLeaseTrackerAdapter)
            .releaseCommandLease(trackId: trackId),
      );
    }
  }

  /// Gives the lease up after a command failed or got no answer. The phone
  /// may still count that command as running and refuse the next one; a new
  /// lease starts over with the revision the phone has.
  Future<void> _dropNativeCommandLease(String trackId) =>
      _quietly(() => _releaseNativeCommandLease(trackId));

  /// Finishes changes of a route's settings that the end of the app or an
  /// error cut off. From the second stage on the phone may know the new ones.
  ///
  /// A change reported as failed is taken back, any other is completed. The
  /// phone hears of it only while it records the route; a resume tells it the
  /// settings anyway.
  Future<void> _recoverPendingConfigurationUpdates() async {
    final store = _store;
    if (store is! MutableConfigurationEpochRepository) return;
    final epochStore = store as MutableConfigurationEpochRepository;
    for (final operation in await epochStore.pendingConfigurationUpdates()) {
      final track = await _store.getTrack(operation.trackId);
      final failed = _failedCommands.contains(operation.id);
      final untold =
          operation.stage == TrackingConfigurationUpdateStage.pending;
      final over = track == null || track.isTerminal;
      await _holdingLiveFixes(() async {
        if (!untold && !over && (await _phoneRecords(track.id) ?? true)) {
          await _bindNativeCommandLease(track.id);
          await _noteStopMeaning(track.id);
          await tellPhone(
            () => _tracker.updateConfig(
              trackId: track.id,
              config: failed ? track.config : operation.proposedConfig,
            ),
          );
        }
        if (failed || untold || over) {
          await epochStore.cancelConfigurationUpdate(operation.id);
          _failedCommands.remove(operation.id);
        } else {
          await _activateConfiguration(epochStore, operation.id);
        }
      });
    }
  }

  /// Decides the fixes from the next one on with the settings of
  /// [operationId], which the phone has by now. Live fixes have to wait.
  Future<TrackingConfigurationEpoch> _activateConfiguration(
    MutableConfigurationEpochRepository store,
    String operationId,
  ) async {
    await _pointTail;
    await store.markConfigurationUpdateStage(
      operationId: operationId,
      stage: TrackingConfigurationUpdateStage.nativeApplied,
    );
    final epoch = await store.activateConfigurationUpdate(
      operationId: operationId,
    );
    _policyEpoch = null;
    if (_followedTrackId == epoch.trackId) {
      _motionGate = MotionGate(epoch.resolvedConfig);
      _expectFixesFrom(_clock());
      _startHealthWatchdog(epoch.resolvedConfig);
      _scheduleBatchUploads(epoch.trackId, epoch.resolvedConfig);
    }
    return epoch;
  }

  /// Changes the settings of the active route while it goes on recording, or
  /// waiting. A pause in between could end it: in the background, or without
  /// access to the location, a phone refuses to start again.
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
      // An unfinished change would be taken for this one.
      await _recoverPendingConfigurationUpdates();
      final operation = await epochStore.beginConfigurationUpdate(
        owner: owner,
        trackId: track.id,
        config: config,
      );
      var told = false;
      final TrackingConfigurationEpoch epoch;
      try {
        epoch = await _holdingLiveFixes(() async {
          // Recorded with the old settings, and decided with them.
          await _storeJournal(trackId: track.id);
          await _bindNativeCommandLease(track.id);
          await epochStore.markConfigurationUpdateStage(
            operationId: operation.id,
            stage: TrackingConfigurationUpdateStage.producerFenced,
          );
          told = true;
          await _noteStopMeaning(track.id);
          await tellPhone(
            () => _tracker.updateConfig(trackId: track.id, config: config),
          );
          return _activateConfiguration(epochStore, operation.id);
        });
      } on Object {
        // The old settings stay, and the phone gets them back.
        if (told) {
          _failedCommands.add(operation.id);
          await _dropNativeCommandLease(track.id);
          _followPhoneSoon();
        } else {
          await _forgetCommand(
            operation.id,
            () => epochStore.cancelConfigurationUpdate(operation.id),
          );
        }
        rethrow;
      }
      final updated = await _store.getTrack(track.id) ?? track;
      _emitStatus(
        _statusFromPhone(
          _nativeStatus ?? _currentStatus,
          updated,
          message: 'configuration_updated',
        ),
      );
      return TrackingConfigurationUpdateResult(
        trackId: track.id,
        epoch: epoch,
        resumedCapture: true,
      );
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
      final nativeRunning = await askPhone(_tracker.isRunning);
      final nativeState = await askPhone(_tracker.runtimeState);
      final nativeTrackId = nativeState.trackId;
      final nativeBelongsToTarget = nativeTrackId == track.id ||
          (nativeRunning &&
              nativeTrackId == null &&
              _currentStatus.trackId == track.id);
      if (nativeRunning && !nativeBelongsToTarget) {
        if (track.status == TrackStatus.active ||
            track.status == TrackStatus.starting ||
            track.status == TrackStatus.stopping) {
          throw _recordsAnotherRoute();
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
        await _uploadCompletion(track.id);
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
      await _closeCapture(
        track,
        halt: nativeRunning || nativeTrackId == track.id
            ? () => _tracker.stop(trackId: track.id, reason: command.reason)
            : null,
        forget: (
          command.id,
          () => _store.clearPendingLifecycleCommand(command.id),
        ),
        store: () async {
          await _store.completeTrack(
            track.id,
            reason: command.reason,
            operationId: command.operationId,
          );
          await _store.clearPendingLifecycleCommand(command.id);
        },
      );
      await _afterCompletion(track.id);
    });
  }

  /// What follows once [trackId] is stored as completed. Nothing here can
  /// undo that, so nothing that fails here is a failure of the command.
  Future<void> _afterCompletion(String trackId, {bool upload = true}) async {
    _scheduleReview(trackId);
    await _dropNativeCommandLease(trackId);
    try {
      if (await _store.findActiveTrack() == null) await _showResting();
    } on Object {
      _emitStatus(const TrackerStatus(lifecycle: TrackerLifecycle.idle));
      _retryLater();
    }
    if (upload) await _uploadCompletion(trackId);
  }

  Future<void> _uploadCompletion(String trackId) async {
    final batchUploader = _batchUploader;
    if (batchUploader == null) return;
    // The uploader finds a completed route by itself, with or without this.
    await _quietly(() => batchUploader.enqueueCompletion(trackId));
    unawaited(_finishUpload(trackId, batchUploader));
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
        details: <String, Object?>{'error': redactedError(error)},
      );
    }
  }

  /// Finishes the pauses and completions an earlier run, or a database that
  /// could not store, left undone.
  Future<void> _recoverPendingLifecycleCommand() async {
    while (true) {
      final command = await _store.findPendingLifecycleCommand();
      if (command == null) return;
      Future<void> forget() => _store.clearPendingLifecycleCommand(command.id);
      final track = await _store.getTrack(command.trackId);
      final pause = command.type == TrackCommandType.pause;
      if (track == null ||
          track.isTerminal ||
          pause && track.isResumable ||
          _failedCommands.contains(command.id)) {
        await forget();
        _failedCommands.remove(command.id);
        continue;
      }
      if (track.status == TrackStatus.starting) {
        await _store.markTrackActive(track.id);
      }
      final recording = await askPhone(_tracker.isRunning);
      final nativeTrackId = (await askPhone(_tracker.runtimeState)).trackId;
      final held = nativeTrackId == track.id && (recording || !pause) ||
          recording && nativeTrackId == null;
      await _closeCapture(
        (await _store.getTrack(track.id))!,
        recovering: true,
        halt: !held
            ? null
            : pause
                ? () => _tracker.pause(trackId: track.id)
                : () =>
                    _tracker.stop(trackId: track.id, reason: command.reason),
        forget: (command.id, forget),
        store: () async {
          if (pause) {
            await _store.pauseTrack(
              track.id,
              reason: command.reason,
              operationId: command.operationId,
            );
          } else {
            await _store.completeTrack(
              track.id,
              reason: command.reason,
              operationId: command.operationId,
            );
          }
          await forget();
        },
      );
      if (!pause) await _afterCompletion(track.id);
      // The command that asked for this returned long ago, without it: the
      // lists and the route's details hear of it as after the
      // notification's button.
      _onNativeUserAction?.call(
        track,
        pause ? NativeUserActionType.pause : NativeUserActionType.stop,
      );
    }
  }

  Future<void> _recoverPendingTripOperations() async {
    final repository = _store;
    if (repository is! TripRepository) return;
    final tripStore = repository as TripRepository;
    Object? firstError;
    for (final operation in await tripStore.pendingTripOperations()) {
      Future<void> fail() => tripStore.markTripOperationStage(
            operationRecordId: operation.id,
            stage: TripOperationStage.failed,
          );
      try {
        final trackId = operation.legTrackId;
        final track = trackId == null ? null : await _store.getTrack(trackId);
        if (track == null || _failedCommands.contains(operation.id)) {
          await fail();
          _failedCommands.remove(operation.id);
          continue;
        }
        switch (operation.type) {
          case TripOperationType.start:
          case TripOperationType.continueTrip:
            await _recoverTripNativeStart(
              tripStore: tripStore,
              operation: operation,
              track: track,
              fail: fail,
            );
          case TripOperationType.endDay:
          case TripOperationType.complete:
            await _recoverTripFinalization(
              tripStore: tripStore,
              operation: operation,
              track: track,
              fail: fail,
            );
        }
      } on Object catch (error) {
        if (error is TrackingTripException &&
            error.code != 'active_trip_conflict') {
          // The Trip can no longer take it; trying again changes nothing.
          await _quietly(fail);
          continue;
        }
        firstError ??= error;
        if (_unfinishedRecovery.isNotEmpty) continue;
        await _safeHealthEvent(
          trackId: operation.legTrackId,
          type: 'trip_operation_recovery_deferred',
          details: <String, Object?>{
            'operationType': operation.type.name,
            'operationStage': operation.stage.name,
            'error': redactedError(error),
          },
        );
      }
    }
    if (firstError != null) throw firstError;
  }

  /// Finishes a day that was being started when the app ended: the phone
  /// goes on with it, or starts it now for the owner who asked for it.
  /// Nobody else's movement is recorded into it.
  Future<void> _recoverTripNativeStart({
    required TripRepository tripStore,
    required TripOperationRecord operation,
    required Track track,
    required Future<void> Function() fail,
  }) async {
    if (track.isTerminal) return fail();
    final recording = await askPhone(_tracker.isRunning);
    final nativeTrackId = (await askPhone(_tracker.runtimeState)).trackId;
    if (recording && nativeTrackId != null && nativeTrackId != track.id) {
      throw TrackingTripException(
        code: 'active_trip_conflict',
        message: 'Native capture belongs to a different Trip.',
        tripId: operation.tripId,
      );
    }
    if (!recording) {
      final owner = _uploadOwner;
      if (owner != null && !owner.owns(track)) {
        // Its owner can resume it. The next step closes the route.
        return fail();
      }
      final resume = track.isResumable;
      try {
        await _beginRecording(
          resume ? await _store.prepareResume(track.id) : track,
          failureReason: 'trip_start_not_recovered',
        );
      } on Object {
        await fail();
        rethrow;
      }
    }
    await tripStore.markTripOperationStage(
      operationRecordId: operation.id,
      stage: TripOperationStage.completed,
    );
  }

  /// Finishes the end of a day or of a Trip that was interrupted.
  Future<void> _recoverTripFinalization({
    required TripRepository tripStore,
    required TripOperationRecord operation,
    required Track track,
    required Future<void> Function() fail,
  }) async {
    final recording = await askPhone(_tracker.isRunning);
    final nativeTrackId = (await askPhone(_tracker.runtimeState)).trackId;
    final completes = operation.type == TripOperationType.complete;
    final reason = operation.reason ??
        (completes ? 'trip_completed_recovered' : 'day_completed_recovered');
    await _finishTripDay(
      tripStore: tripStore,
      operation: operation,
      track: track,
      reason: reason,
      held: nativeTrackId == track.id || recording && nativeTrackId == null,
      recovering: true,
    );
  }

  /// Ends [track], the current day of [operation]'s Trip, and with a
  /// complete operation the whole Trip. [held] when the phone still has the
  /// route.
  Future<void> _finishTripDay({
    required TripRepository tripStore,
    required TripOperationRecord operation,
    required Track track,
    required String reason,
    required bool held,
    bool recovering = false,
  }) async {
    final owner = TrackingOwner(
      userId: track.userId,
      organizationId: track.organizationId,
    );
    final tripId = operation.tripId;
    Future<void> store() async {
      await tripStore.markTripOperationStage(
        operationRecordId: operation.id,
        stage: TripOperationStage.nativeStopped,
      );
      if (operation.type != TripOperationType.complete) {
        return tripStore.suspendTripAfterLegCompletion(
          owner: owner,
          tripId: tripId,
          trackId: track.id,
          reason: reason,
          operationId: operation.operationId,
        );
      }
      await tripStore.completeTripAfterLegCompletion(
        owner: owner,
        tripId: tripId,
        trackId: track.id,
        reason: reason,
        operationId: operation.operationId,
      );
    }

    Future<void> forget() => tripStore.markTripOperationStage(
          operationRecordId: operation.id,
          stage: TripOperationStage.failed,
        );
    if (track.isTerminal && !held) {
      // The day ended before; only the Trip is left to complete.
      try {
        await store();
      } on Object {
        if (!recovering) await _forgetCommand(operation.id, forget);
        rethrow;
      }
    } else {
      await _closeCapture(
        track,
        recovering: recovering,
        halt: held
            ? () => _tracker.stop(trackId: track.id, reason: reason)
            : null,
        forget: (operation.id, forget),
        store: store,
      );
    }
    final outbox = _store;
    if (operation.type == TripOperationType.complete &&
        outbox is TripUploadOutboxRepository &&
        outbox is! SqliteTrackRepository) {
      await _quietly(
        () => (outbox as TripUploadOutboxRepository)
            .enqueueTripCompletion(owner: owner, tripId: tripId),
      );
    }
    await _afterCompletion(
      track.id,
      upload: track.status != TrackStatus.failed,
    );
  }

  /// Applies Pause or Stop tapped in the notification. The phone stopped
  /// recording at once, with or without the app.
  Future<void> _applyPendingNativeUserAction() async {
    final adapter = _tracker as Object;
    if (adapter is! NativeUserActionAdapter) return;
    final action = await askPhone(adapter.pendingUserAction);
    if (action == null) return;
    var track = await _store.getTrack(action.trackId);
    if (track == null || _isObsolete(action, track)) {
      // The route was deleted, aborted or interrupted since the tap. The
      // phone has stopped capturing already, so nothing is left to apply;
      // failing here would fail every later open too.
      await askPhone(
        () => adapter.acknowledgePendingUserAction(action.actionId),
      );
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
    final route = track;
    if (action.action == NativeUserActionType.pause) {
      if (route.status != TrackStatus.paused) {
        await _closeCapture(
          route,
          recovering: true,
          store: () => _pauseFromNotification(route, action),
        );
      }
      await _showPaused(route.id);
    } else {
      if (route.status != TrackStatus.completed) {
        await _closeCapture(
          route,
          recovering: true,
          store: () => _completeFromNotification(route, action),
        );
      }
      // The notification stopped native capture without a command of ours,
      // so the lease that started the route is still held.
      await _afterCompletion(route.id);
    }
    await askPhone(
      () => adapter.acknowledgePendingUserAction(action.actionId),
    );
    _onNativeUserAction?.call(route, action.action);
  }

  /// Tells the opened controller that the notification changed a route.
  /// Tells the controller that [track] was paused or ended without a
  /// command of the host that returned with it: by the notification's
  /// button, or by a command that recovery finished later.
  void Function(Track track, NativeUserActionType action)? _onNativeUserAction;

  /// Pause in the notification. The database of this package stores the time
  /// of the tap: the app may see it only when it opens the next morning.
  Future<void> _pauseFromNotification(
    Track track,
    PendingNativeUserAction action,
  ) {
    final operationId = 'native:${action.actionId}';
    final store = _store;
    return store is SqliteTrackRepository
        ? store.pauseTrack(
            track.id,
            reason: action.reason,
            operationId: operationId,
            requestedAt: action.timestamp,
          )
        : store.pauseTrack(
            track.id,
            reason: action.reason,
            operationId: operationId,
          );
  }

  /// Stop in the notification completes a route, but only ends the day of a
  /// Trip: the Trip stays open for the next one.
  Future<void> _completeFromNotification(
    Track track,
    PendingNativeUserAction action,
  ) async {
    final operationId = 'native:${action.actionId}';
    final reason = action.reason;
    final requestedAt = action.timestamp;
    final store = _store;
    final tripId = store is TripDayRepository
        ? await (store as TripDayRepository).tripOfDay(track.id)
        : null;
    if (tripId == null || store is! TripRepository) {
      return store is SqliteTrackRepository
          ? store.completeTrack(
              track.id,
              reason: reason,
              operationId: operationId,
              requestedAt: requestedAt,
            )
          : store.completeTrack(
              track.id,
              reason: reason,
              operationId: operationId,
            );
    }
    final owner = TrackingOwner(
      userId: track.userId,
      organizationId: track.organizationId,
    );
    return store is SqliteTrackRepository
        ? store.suspendTripAfterLegCompletion(
            owner: owner,
            tripId: tripId,
            trackId: track.id,
            reason: reason,
            operationId: operationId,
            requestedAt: requestedAt,
          )
        : (store as TripRepository).suspendTripAfterLegCompletion(
            owner: owner,
            tripId: tripId,
            trackId: track.id,
            reason: reason,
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

  Future<Track> _resolveTrack(String? trackId) async {
    if (trackId != null) {
      final track = await _store.getTrack(trackId);
      if (track == null) throw _noSuchRoute();
      return track;
    }
    final track =
        await _store.findActiveTrack() ?? await _store.findLatestPausedTrack();
    if (track == null) {
      throw const TrackingConflictException(
        code: 'no_current_track',
        message: 'There is no route that is open.',
      );
    }
    return track;
  }

  // What a command finds at run time is told by code, so that a host can
  // react to it; a route that ended by itself a moment ago is no mistake of
  // the calling code.

  /// The route a command names is not stored, or no longer. The message
  /// never repeats the name.
  static TrackingOwnershipException _noSuchRoute() =>
      const TrackingOwnershipException(
        code: 'track_not_found_in_owner_scope',
        message: 'The route is not available in the current owner scope.',
      );

  static TrackingNativeException _recordsAnotherRoute() =>
      const TrackingNativeException(
        code: 'tracking_already_active',
        message: 'The phone records another route.',
      );

  /// Has what is known of the newest fixes be about [trackId] from now on.
  void _timeFixesOf(String? trackId) {
    if (trackId == _timedTrackId) return;
    _timedTrackId = trackId;
    _lastNativeFixAt = null;
    _lastJournaledAt = null;
    _lastCommittedAt = null;
  }

  /// Whether live fixes have to wait: for a command, for the database, or for
  /// older fixes of the route that are still to be read from the phone.
  bool get _liveFixesWait =>
      _holds > 0 ||
      _storageFailure != null ||
      _journalBehind && _followedTrackId != null;

  void _enqueueLocation(LocationSample sample) {
    final trackId = sample.trackId ?? _followedTrackId;
    if (_followedTrackId == null || trackId == _followedTrackId) {
      _timeFixesOf(trackId);
      _lastNativeFixAt = sample.nativeReceivedAt ?? _clock();
      _lastJournaledAt = sample.nativeReceivedAt;
    }
    if (_liveFixesWait) {
      _heldFixes.add(sample);
      if (_holds == 0) _retryLater();
    } else if (_followedTrackId != null) {
      _queueLocation(sample);
    } else {
      // The phone keeps it, and records a route this client has closed.
      _journalBehind = true;
      _followPhoneSoon();
    }
  }

  /// Runs [body] while live fixes wait, so that nothing it stores comes after
  /// a later fix.
  Future<T> _holdingLiveFixes<T>(Future<T> Function() body) async {
    _holds += 1;
    try {
      return await body();
    } finally {
      _releaseHold();
    }
  }

  void _releaseHold() {
    _holds -= 1;
    if (_holds > 0 || _heldFixes.isEmpty) return;
    if (_liveFixesWait) return _retryLater();
    final (fixes, :complete) = _heldFixes.take();
    if (_followedTrackId == null || !complete) {
      _journalBehind = true;
      _followPhoneSoon();
    }
    if (_followedTrackId != null) fixes.forEach(_queueLocation);
  }

  /// Completes once what was left unfinished at opening and the fixes queued
  /// so far are stored (or failed); used by background passes to yield the
  /// database to recording.
  Future<void> _pointsSettled() async {
    await _openingRecovery;
    await _pointTail;
  }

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

  /// The same for the newest fix stored since the last status the phone sent:
  /// what the session shows may differ.
  TrackerStatus? _unshownStatus;

  Future<void> _pumpPoints() async {
    try {
      while (_pointInbox.isNotEmpty) {
        await _pumpNextBatch();
      }
    } finally {
      _pointPumpScheduled = false;
    }
  }

  Future<void> _pumpNextBatch() async {
    final limit = pointBatchLimitOverride ??
        (_drainAcknowledgements != null ? _drainBatchLimit : _liveBatchLimit);
    var waiting = _takeBatch(limit);
    // Without a batch, or for the fix a batch stopped at, one fix alone. A
    // single fix is a batch too: its decision and its row need the same reads.
    var alone = 1;
    if (limit > 1 && _batchEligible(waiting)) {
      final stored = await _ingestBatch(waiting);
      if (stored == waiting.length) return;
      if (stored < 0) {
        // Rolled back: the same fixes again, one by one, first in line.
        alone = waiting.length;
      } else {
        waiting = waiting.sublist(stored);
      }
    }
    for (var index = 0; index < alone; index += 1) {
      if (await _processLocationGuarded(waiting[index])) continue;
      // Later fixes wait behind the one that could not be stored.
      _heldFixes.putBack(<LocationSample>[
        ...waiting.sublist(index),
        ..._pointInbox,
      ]);
      _pointInbox.clear();
      return;
    }
    _pointInbox.insertAll(0, waiting.sublist(alone));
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
    final int stored;
    try {
      stored = await repository
          .ingestBatch(trackId: batch.first.trackId, eventIds: <String>[
        for (final sample in batch)
          if (sample.eventId case final id?) id,
      ], captureGenerations: <String>{
        for (final sample in batch)
          if (sample.stepCount != null) sample.captureGenerationId ?? '',
      }, (session) async {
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
        await _applyEffects(effect, inBatch: true);
      }
    });
    if (batch.first.trackId case final trackId?) {
      final accepted = effects.where((effect) => effect.accepted).length;
      _uploadStored(trackId, accepted);
    }
    return stored;
  }

  /// Stores [sample]. Returns false when the database can store nothing right
  /// now; everything then waits for a retry.
  ///
  /// A fix that fails the same way three times can never be stored. It would
  /// stay in the native journal for good, replayed on every drain, so it is
  /// quarantined: committed with its evidence to `quarantined_native_events`,
  /// then acknowledged (REL-14).
  Future<bool> _processLocationGuarded(LocationSample sample) async {
    for (var attempt = 1;; attempt += 1) {
      try {
        await _processLocation(sample);
        return true;
      } on Object catch (error) {
        // The decision engine may have advanced in decide() before the store
        // failed; drop it so the next fix rebuilds it from the stored tail,
        // exactly as a restart does.
        _decisionEngine = null;
        _policyEpoch = null;
        if (!_isDeterministicPersistFailure(error)) {
          _reportStorageFailure(error);
          return false;
        }
        if (attempt < _quarantineAfterFailures) continue;
        return _quarantine(sample, error, failures: attempt);
      }
    }
  }

  static const _quarantineAfterFailures = 3;

  /// The database can store nothing right now: it is locked, damaged, closed
  /// or the phone is full. Every fix stays in the phone's journal until it is
  /// acknowledged, so none is lost. Storing goes on from there, in order,
  /// after a growing delay.
  void _reportStorageFailure(Object error) {
    final known = _storageFailure != null;
    _storageFailure = error;
    _journalBehind = true;
    _retryLater();
    if (known) return;
    final current = _currentStatus;
    // Never echo the error text: database errors can carry bound values.
    _emitStatus(
      TrackerStatus(
        lifecycle: current.lifecycle,
        trackId: current.trackId,
        lastPointAt: current.lastPointAt,
        message: 'Could not persist a location fix (${redactedError(error)}); '
            'it stays in the native journal and will be retried.',
        motionState: current.motionState,
        samplingProfile: current.samplingProfile,
        motionEvidence: current.motionEvidence,
        profileTransitionReason: current.profileTransitionReason,
        stepCount: current.stepCount,
        captureGenerationId: current.captureGenerationId,
        stepCoverage: current.stepCoverage,
        stepFinal: current.stepFinal,
        captureBlocker: current.captureBlocker,
        captureBlockedSince: current.captureBlockedSince,
      ),
    );
    unawaited(
      _safeHealthEvent(
        trackId: current.trackId,
        type: 'location_persist_failed',
        details: <String, Object?>{'errorType': error.runtimeType.toString()},
      ),
    );
    unawaited(_observeHealth());
  }

  /// Throws while the database can store nothing.
  void _requireStorage() {
    final failure = _storageFailure;
    if (failure == null) return;
    throw TrackingStorageException(
      code: 'route_storage_unavailable',
      message: 'The route database cannot store right now '
          '(${redactedError(failure)}). The phone keeps every fix.',
    );
  }

  /// Sets [sample], which can never be stored, aside. Returns false when even
  /// that fails for now.
  Future<bool> _quarantine(
    LocationSample sample,
    Object error, {
    required int failures,
  }) async {
    final eventId = sample.eventId;
    final trackId = sample.trackId ?? _followedTrackId;
    final store = _store;
    if (eventId == null || trackId == null || store is! SqliteTrackRepository) {
      // It stays in the phone's journal; the fixes after it go on.
      return true;
    }
    try {
      final quarantined = await store.quarantineNativeEvent(
        trackId: trackId,
        eventId: eventId,
        errorType: error.runtimeType.toString(),
        failureCount: failures,
        payload: _quarantinePayload(sample),
      );
      if (!quarantined) return true;
    } on Object catch (failure) {
      _reportStorageFailure(failure);
      return false;
    }
    await _acknowledgeCommitted(eventId, trackId: trackId);
    await _safeHealthEvent(
      trackId: trackId,
      type: 'native_event_quarantined',
      details: <String, Object?>{'errorType': error.runtimeType.toString()},
    );
    return true;
  }

  /// Whether storing the same fix again would fail the same way. Everything
  /// else is about the database or the phone, not about the fix.
  static bool _isDeterministicPersistFailure(Object error) {
    if (error is Error || error is FormatException) return true;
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
      'captureBlockedBy': sample.captureBlockedBy,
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
      if (_lostRoutes.contains(sourceTrackId)) return;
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
    await _applyEffects(effects, inBatch: false);
  }

  /// The fix is stored, so nothing that fails here is a failure to store it.
  Future<void> _applyEffects(
    _FixEffects effects, {
    required bool inBatch,
  }) async {
    try {
      await effects.apply(inBatch: inBatch);
    } on Object catch (error) {
      await _safeHealthEvent(
        trackId: effects.status.trackId,
        type: 'location_follow_up_failed',
        details: <String, Object?>{'errorType': error.runtimeType.toString()},
      );
    }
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
        : RouteDecisionInputs.withActivity(
            sample,
            capturedActivity,
            freshness: engine.config.activityFreshnessThreshold,
          );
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
      step: step,
    );
    final capturedMotionState =
        sample.capturedMotionState ?? _motionGate?.state ?? MotionState.unknown;
    final request = PointWriteRequest(
      trackId: track.id,
      sample: decided,
      activity: capturedActivity,
      motionState: capturedMotionState,
      accepted: decision.acceptedForGeometry,
      qualityFlags: RouteDecisionInputs.flagsOf(decision, sample),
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
        if (_timedTrackId == track.id) _lastCommittedAt = _clock();
        final eventId = sample.eventId;
        if (eventId != null) {
          await _acknowledgeCommitted(eventId, trackId: track.id);
        }
        if (!_pointController.isClosed) _pointController.add(point);
        _latestPoint = point;
        final live =
            _followedTrackId == track.id && _closingTrackId != track.id;
        // A fix held at a stop is as good as one the route keeps.
        if (live &&
            (point.accepted || _isStopHoldReason(point.rejectionReason))) {
          _firstFixTimer?.cancel();
          _firstFixTimer = null;
          _fixState = TrackingFixState.healthy;
          if (point.accepted) {
            _lastAcceptedTrackId = track.id;
            _lastAcceptedAt = point.capturedAt;
          }
        }
        if (live) {
          _emitStatus(
            TrackerStatus(
              lifecycle: status.lifecycle,
              trackId: status.trackId,
              lastPointAt: status.lastPointAt,
              motionState: status.motionState,
              // How often the phone reports now, not at the time of the fix.
              samplingProfile:
                  _nativeStatus?.samplingProfile ?? status.samplingProfile,
              motionEvidence: _currentStatus.motionEvidence,
              captureBlocker: _currentStatus.captureBlocker,
              captureBlockedSince: _currentStatus.captureBlockedSince,
            ),
          );
        }
        // The next fix's continuity builds on this one, also when it belongs
        // to a route that no longer records and the session does not change.
        _unshownStatus = status;
        if (!inBatch && point.accepted && !appendResult.duplicate) {
          _uploadStored(track.id, 1);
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
    required DecisionStep? step,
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
        fallbackLifecycle:
            (_batchStatus ?? _unshownStatus ?? _currentStatus).lifecycle,
        fallbackSamplingProfile:
            (_batchStatus ?? _unshownStatus ?? _currentStatus).samplingProfile,
        stayExplainsGap: step?.stayExplainsGap,
        clockMovedBack: step?.clockMovedBack ?? false,
        impossibleJump: step?.impossibleJump ?? false,
        captureBlockedBy: step?.captureBlockedBy,
        heldAtPlace: step?.heldAtPlace,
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
      final tail = await store.decisionTail(
        track.id,
        segmentId: segmentId,
        lookBack: engine.lookBack,
      );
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
            lastClosedStop: tail.lastClosedStop,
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

  /// Routes only a damaged route database knew. What the phone still holds of
  /// them stays there as long as the damaged file does.
  final Set<String> _lostRoutes = <String>{};

  /// Keeps a fix that belongs to another route out of the current one, whose
  /// owner may be someone else. Its evidence is committed to
  /// `quarantined_native_events` under the route that captured it, and is
  /// deleted with that route. Returns whether the native journal may drop it.
  Future<bool> _setAsideForeignLocation({
    required String sourceTrackId,
    required LocationSample sample,
  }) async {
    if (await _store.getTrack(sourceTrackId) == null) {
      // Nothing of an erased route may be kept. But a route is also missing
      // when its database was damaged and replaced.
      if (!await _replacedDamagedDatabase()) return true;
      _lostRoutes.add(sourceTrackId);
      return false;
    }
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

  /// The newest reading, when it was fresh at [capturedAt]. Never one from
  /// after it: a fix read late, as after the app was killed, would then tell
  /// of an activity that nothing had shown yet, and look like a standstill.
  ActivitySnapshot? _recentActivityFor(DateTime capturedAt) {
    final recordedAt = _latestActivity.recordedAt;
    if (recordedAt == null || recordedAt.isAfter(capturedAt)) return null;
    final age = capturedAt.difference(recordedAt);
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

  /// What the phone reports by itself: a change of the recording this client
  /// follows is shown at once, anything else is looked into.
  void _handleNativeStatus(TrackerStatus status) {
    if (_disposed) return;
    _timers.catchUp();
    _recordSamplingProfileChange(status);
    final followed = _followedTrackId;
    final trackId = status.trackId;
    final closing = _closingTrackId;
    if (closing != null && (trackId == null || trackId == closing)) return;
    if (followed == null || trackId != null && trackId != followed) {
      _journalBehind = true;
      return _followPhoneSoon();
    }
    if (status.lifecycle != TrackerLifecycle.tracking) {
      // Ended, or on the way there. The phone may have gone on since, so
      // this counts only once it says so when asked.
      if (status.lifecycle != TrackerLifecycle.starting &&
          status.lifecycle != TrackerLifecycle.stopping) {
        _reportedEnd = status;
      }
      return _followPhoneSoon();
    }
    final before = _nativeStatus;
    _nativeStatus = status;
    _recordEndedSteps(followed);
    if (before != null &&
        (before.samplingProfile != status.samplingProfile ||
            before.captureBlocker != status.captureBlocker ||
            before.captureGenerationId != status.captureGenerationId)) {
      // Another interval applies from now on, or another capture.
      _expectFixesFrom(_clock());
      if (status.samplingProfile == SamplingProfile.stationary &&
          before.samplingProfile != SamplingProfile.stationary) {
        _uploadBeforeRest();
      }
    }
    if (_currentStatus.lifecycle == TrackerLifecycle.starting) return;
    final shown = _currentStatus;
    _emitStatus(
      TrackerStatus(
        lifecycle: TrackerLifecycle.tracking,
        trackId: followed,
        lastPointAt: status.lastPointAt ?? shown.lastPointAt,
        message: status.message,
        motionState: status.motionState,
        samplingProfile: status.samplingProfile,
        motionEvidence: status.motionEvidence ?? shown.motionEvidence,
        profileTransitionReason: status.profileTransitionReason,
        stepCoverage: status.stepCoverage,
        captureBlocker: status.captureBlocker,
        captureBlockedSince: status.captureBlockedSince,
      ),
    );
    if (shown.captureBlocker != status.captureBlocker) {
      unawaited(_observeHealth());
    }
  }

  void _emitStatus(TrackerStatus status) {
    final before = _currentStatus.lifecycle;
    _statusWhileOpening = null;
    _unshownStatus = null;
    _currentStatus = status;
    if (!_statusController.isClosed) _statusController.add(status);
    _sessionPublication = _publishSessionSnapshot();
    final rests = status.lifecycle != TrackerLifecycle.starting &&
        status.lifecycle != TrackerLifecycle.tracking &&
        status.lifecycle != TrackerLifecycle.stopping;
    if (rests && before != status.lifecycle) _reviewHealthIssues();
  }

  /// The account each session snapshot was put together for: when it changes
  /// meanwhile, the next one must not see the Trip or status of the last.
  final Expando<TrackingOwner> _snapshotOwners = Expando<TrackingOwner>();

  /// The session snapshot the newest status is published with; never fails.
  Future<void> _sessionPublication = Future<void>.value();

  /// Publishes the session snapshot. [knownTrack] carries a current track a
  /// host repository told about (possibly none); otherwise it is queried.
  Future<void> _publishSessionSnapshot({(Track?,)? knownTrack}) async {
    if (!_initialized || _disposed || _sessionController.isClosed) return;
    final owner = _uploadOwner;
    try {
      final readiness = _latestReadiness ?? await _readinessOrUnknown();
      final currentTrack =
          await _currentTrackFrom(_knownCurrentTrack ?? knownTrack);
      final currentTrip = await _currentTripOf(currentTrack);
      final lastAcceptedAt = await _lastAcceptedAtOf(currentTrack);
      // A route is stored as closed before the status says so. When another
      // account owns it, that is all this one may see of it.
      final foreign = _currentStatus.trackId != currentTrack?.id &&
          await _isForeign(_currentStatus.trackId);
      final status = foreign
          ? const TrackerStatus(lifecycle: TrackerLifecycle.idle)
          : _currentStatus;
      final lastPoint = _latestPoint;
      final snapshot = TrackingSessionSnapshot(
        revision: ++_sessionRevision,
        observedAt: _clock(),
        status: status,
        currentTrack: currentTrack,
        currentTrip: currentTrip,
        activity: _latestActivity.evaluatedAt(
          _clock(),
          currentTrack?.config.activityFreshnessThreshold ??
              const Duration(seconds: 45),
        ),
        // Never the position of a route that ended or belongs to another
        // account.
        lastPoint: lastPoint?.trackId == currentTrack?.id ? lastPoint : null,
        lastAcceptedAt: lastAcceptedAt,
        fixState: _fixState,
        readiness: readiness,
        allowedActions: TrackingLifecycleActions.fromState(
          status: status,
          currentTrack: currentTrack,
          currentTrip: currentTrip,
          readiness: readiness,
        ),
        health: _currentHealth,
        unsavedFixCount: currentTrack == null ? 0 : _unsavedFixCount,
      );
      if (owner != null) _snapshotOwners[snapshot] = owner;
      _currentSession = snapshot;
      _sessionController.add(snapshot);
    } on Object {
      // Snapshot publication is diagnostic/UI support and must not break an
      // in-flight lifecycle or location command.
    }
  }

  /// When [track]'s newest accepted fix was recorded: read once for a route
  /// recorded before the app was opened, known from then on.
  Future<DateTime?> _lastAcceptedAtOf(Track? track) async {
    if (track == null || track.acceptedPointCount == 0) return null;
    if (_lastAcceptedTrackId != track.id) {
      final point = await _store.findLastAcceptedPoint(track.id);
      // A fix may have been stored meanwhile.
      if (_lastAcceptedTrackId != track.id) {
        _lastAcceptedTrackId = track.id;
        _lastAcceptedAt = point?.capturedAt;
      }
    }
    return _lastAcceptedAt;
  }

  /// The route the session is about: the one being recorded, whoever owns
  /// it, else the bound owner's newest paused or interrupted one. [known] is
  /// what the repository last emitted, which looks at every owner's routes.
  /// The Trip of the newest session and what it was looked up for: snapshots
  /// after a fix use it instead of asking the database again.
  ((String?, TrackStatus?, int), CurrentTrip?)? _sessionTrip;

  /// Goes up when a Trip changed without its current route.
  int _tripRevision = 0;

  /// The Trip to show with [track], the current route.
  Future<CurrentTrip?> _currentTripOf(Track? track) async {
    final store = _store;
    final owner = _uploadOwner;
    if (store is! TripRepository ||
        owner == null ||
        track != null && !owner.owns(track)) {
      return null;
    }
    final asked = (track?.id, track?.status, _tripRevision);
    if (_sessionTrip case (final key, final trip) when key == asked) {
      return trip;
    }
    try {
      final trips = store as TripRepository;
      Future<Trip?> newest(TripStatus status) async =>
          (await trips.listTripPage(
            TripQuery(owner: owner, limit: 1, statuses: <TripStatus>{status}),
          ))
              .items
              .firstOrNull;
      final Trip? trip;
      if (track == null) {
        trip = await newest(TripStatus.suspended);
      } else if (store is TripDayRepository) {
        final id = await (store as TripDayRepository).tripOfDay(track.id);
        trip = id == null ? null : await trips.getTripForOwner(owner, id);
      } else {
        trip = await newest(TripStatus.active);
      }
      final current =
          trip == null || track != null && trip.currentLegTrackId != track.id
              ? null
              : CurrentTrip(
                  id: trip.id,
                  routeId: trip.routeId,
                  startedAt: trip.startedAt,
                  dayNumber: trip.legCount,
                  isBetweenDays: track == null,
                );
      if (asked.$3 == _tripRevision) _sessionTrip = (asked, current);
      return current;
    } on Object {
      // What the phone does must show even when its Trip cannot be read.
      return null;
    }
  }

  /// Shows a Trip that ended, or is gone, while no route was open.
  Future<void> _showTrips() {
    _tripRevision += 1;
    return _publishSessionSnapshot();
  }

  Future<Track?> _currentTrackFrom((Track?,)? known) async {
    final owner = _uploadOwner;
    final reopened = _reopened;
    if (reopened != null) {
      return await _restingTrack() ??
          (owner == null || owner.owns(reopened) ? reopened : null);
    }
    if (known != null) {
      final track = known.$1;
      if (track == null || owner == null) return track;
      if (!track.isTerminal && (!track.isResumable || owner.owns(track))) {
        return track;
      }
    }
    return await _store.findActiveTrack() ?? await _restingTrack();
  }

  /// A closed route, as it was, that is open while its late fixes are being
  /// stored. The session goes on showing it closed.
  Track? _reopened;

  Future<TrackingReadiness> _readinessOrUnknown() async {
    try {
      return _readinessFrom(
        await askPhone(_tracker.permissions),
        await _capabilities(),
      );
    } on Object {
      final known = _latestReadiness;
      if (known != null) return known;
      // Nothing starts until the phone answers.
      final unknown = _readinessFrom(
        const TrackingPermissionState(
          location: LocationPermissionLevel.unknown,
          locationServiceEnabled: true,
        ),
        _capabilityReport!,
      );
      _latestReadiness = null;
      _retryLater();
      return unknown;
    }
  }

  void _beginFixAcquisition(Track track, {required bool awaitFirstFix}) {
    _firstFixTimer?.cancel();
    _firstFixTimer = null;
    _expectFixesFrom(_clock());
    _startHealthWatchdog(track.config);
    if (!awaitFirstFix) {
      _fixState = TrackingFixState.healthy;
      return;
    }
    _fixState = TrackingFixState.acquiringFix;
    _firstFixTimer = _timers.start(track.config.firstFixTimeout, () {
      if (_disposed || _followedTrackId != track.id) return;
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
    unawaited(_publishSessionSnapshot());
  }

  void _clearFixAcquisition() {
    _firstFixTimer?.cancel();
    _firstFixTimer = null;
    _fixState = TrackingFixState.idle;
    _healthWatchdogTimer?.cancel();
    _healthWatchdogTimer = null;
    _silentSince = null;
  }

  /// Silence counts from [moment] at the earliest: a capture, a sampling
  /// profile or a phone that can record again began then.
  void _expectFixesFrom(DateTime moment) => _silentSince = moment;

  /// Whether the followed recording has gone without a fix for longer than
  /// is normal for what the phone is doing.
  bool _isSilentTooLong(DateTime now) {
    final expectedFrom = _silentSince;
    final config = _motionGate?.config;
    if (_followedTrackId == null ||
        expectedFrom == null ||
        config == null ||
        _currentStatus.captureBlocker != null) {
      return false;
    }
    final limit = captureSilenceLimit(
      config: config,
      profile: (_nativeStatus ?? _currentStatus).samplingProfile,
      activity: currentActivity,
    );
    if (limit == null) return false;
    final lastFix = _lastNativeFixAt;
    final since = lastFix != null && lastFix.isAfter(expectedFrom)
        ? lastFix
        : expectedFrom;
    return now.difference(since) > limit;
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
        _healthWatchdogTimer = _timers.start(interval - quiet, onDeadline);
        return;
      }
      unawaited(_observeHealth().whenComplete(() {
        if (_disposed ||
            _healthWatchdogTimer != null ||
            _followedTrackId == null) {
          return;
        }
        lastObservedAt = _clock();
        final stationary = (_nativeStatus ?? _currentStatus).samplingProfile ==
            SamplingProfile.stationary;
        if (stationary) {
          final doubled = observeEvery * 2;
          observeEvery = doubled > _maximumStationaryHealthInterval
              ? _maximumStationaryHealthInterval
              : doubled;
        } else {
          observeEvery = interval;
        }
        _healthWatchdogTimer = _timers.start(observeEvery, onDeadline);
      }));
    }

    _healthWatchdogTimer = _timers.start(interval, onDeadline);
  }

  /// Renews a health report that names problems, now that something has ended
  /// which may have caused them: nothing else would before the next silence.
  void _reviewHealthIssues() {
    if (_currentHealth?.issues.isEmpty ?? true) return;
    unawaited(_observeHealth());
  }

  Future<void> _observeHealth() async {
    if (!_initialized || _disposed) return;
    final before = _fixState;
    try {
      await healthSnapshot();
    } on Object {
      // Observe-only watchdog failures never alter lifecycle state.
    }
    // The session says it when the GPS fell silent.
    if (_fixState != before) await _publishSessionSnapshot();
  }

  void _scheduleBatchUploads(String trackId, TrackingConfig config) {
    if (_batchUploader == null) return;
    _uploadCadence = UploadCadence(
      trackId: trackId,
      config: config,
      startedAt: _clock(),
    );
    _uploadWhenDue();
  }

  /// [accepted] more points of a route wait for their upload.
  void _uploadStored(String trackId, int accepted) {
    if (_batchUploader == null || accepted <= 0) return;
    final cadence = _uploadCadence;
    if (cadence?.trackId != trackId) {
      // Late fixes of a route that no longer records.
      if (_uploadRecoveryTimer == null) _startUploadRecoveryLoop();
      return;
    }
    cadence!.add(accepted);
    _uploadWhenDue();
  }

  /// Sends the waiting points of the recording, or looks again when they are
  /// due. Failed uploads are retried by the recovery loop instead.
  void _uploadWhenDue() {
    _batchUploadTimer?.cancel();
    _batchUploadTimer = null;
    final cadence = _uploadCadence;
    if (cadence == null || _disposed) return;
    final now = _clock();
    final wait = cadence.dueIn(now, hidden: _isAppHidden);
    if (wait == null) return;
    if (wait > Duration.zero) {
      _batchUploadTimer = _timers.start(wait, _uploadWhenDue);
      return;
    }
    cadence.sent(now);
    unawaited(_triggerUpload(cadence.trackId));
  }

  /// At a stop a sleeping phone may not wake for a quarter of an hour, so what
  /// waits goes now, with the fixes still being stored.
  void _uploadBeforeRest() {
    if (_batchUploader == null || !_isAppHidden) return;
    unawaited(
      _pointTail.then((_) {
        final cadence = _uploadCadence;
        if (_disposed || cadence == null || !cadence.hasWaiting) return;
        _batchUploadTimer?.cancel();
        _batchUploadTimer = null;
        cadence.sent(_clock());
        unawaited(_triggerUpload(cadence.trackId));
      }),
    );
  }

  static bool get _isAppHidden =>
      switch (WidgetsBinding.instance.lifecycleState) {
        AppLifecycleState.hidden ||
        AppLifecycleState.paused ||
        AppLifecycleState.detached =>
          true,
        _ => false,
      };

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
    _uploadRecoveryTimer = _timers.start(wait, () async {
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
        details: <String, Object?>{'error': redactedError(error)},
      );
      await _observeFailingUploads();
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
        details: <String, Object?>{'error': redactedError(error)},
      );
      await _observeFailingUploads();
      return true;
    }
  }

  void _cancelBatchUploads(String trackId) {
    if (_uploadCadence?.trackId != trackId) return;
    _batchUploadTimer?.cancel();
    _batchUploadTimer = null;
    _uploadCadence = null;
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
      // Without a limit, a call that is never answered would hold
      // `_pointTail`, and Pause or Complete with it. The IDs go with the next
      // commit then, like after any failed acknowledgement.
      await askPhone(() => _tracker.acknowledgeLocations(eventIds));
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

  /// Stores what the phone still holds for the active route: the fixes in its
  /// journal first, oldest first, then the live ones that arrived meanwhile.
  /// Each is acknowledged only after it is committed.
  ///
  /// Throws `route_storage_unavailable` while the database cannot store.
  Future<void> _storeJournal({String? trackId}) async {
    final active = await _store.findActiveTrack();
    if (active == null || (trackId != null && active.id != trackId)) return;
    if (_followedTrackId != active.id) _motionGate = MotionGate(active.config);
    await _holdingLiveFixes(() async {
      await _pointTail;
      _storageFailure = null;
      final seen = <String>{};
      void queue(LocationSample sample) {
        final eventId = sample.eventId;
        if (eventId == null || seen.add(eventId)) _queueLocation(sample);
      }

      var complete = false;
      while (!complete) {
        await _readJournal((fixes, remaining) async {
          _reportUnsavedFixes(fixes.length + remaining);
          await _withDrainAcknowledgements(() async {
            fixes.forEach(queue);
            await _pointTail;
          });
          _requireStorage();
        });
        if (_disposed) return;
        complete = true;
        while (!_heldFixes.isEmpty) {
          final (fixes, complete: all) = _heldFixes.take();
          complete = complete && all;
          fixes.forEach(queue);
          await _pointTail;
          _requireStorage();
        }
      }
      _journalBehind = false;
      _reportUnsavedFixes(0);
    });
  }

  /// Stores fixes the phone still holds for routes that are closed by now,
  /// each in its own route, whoever owns it. With [onlyTrackId] the others
  /// stay where they are.
  ///
  /// A paused or interrupted route is reopened for them and closed again as
  /// it was. A completed or aborted one never changes; its late fixes are
  /// set aside. Nothing of an erased route is kept.
  Future<void> _storeLateFixes({String? onlyTrackId}) async {
    if (!_journalBehind || await _store.findActiveTrack() != null) return;
    var left = false;
    Future<void> closeReopened() async {
      final track = _reopened;
      if (track == null) return;
      await _pointTail;
      try {
        await (_store as LateFixRepository).closeAfterLateFixes(track);
      } finally {
        _reopened = null;
      }
    }

    await _holdingLiveFixes(() async {
      await _pointTail;
      _storageFailure = null;
      try {
        await _readJournal((fixes, remaining) async {
          _reportUnsavedFixes(fixes.length + remaining);
          await _withDrainAcknowledgements(() async {
            for (final fix in fixes) {
              final trackId = fix.trackId;
              if (trackId == null ||
                  _lostRoutes.contains(trackId) ||
                  onlyTrackId != null && trackId != onlyTrackId) {
                left = true;
                continue;
              }
              if (_reopened?.id != trackId) {
                await closeReopened();
                _requireStorage();
                await _reopenForLateFixes(trackId, fix);
              }
              if (_reopened != null) {
                _queueLocation(fix);
              } else if (await _setAsideForeignLocation(
                sourceTrackId: trackId,
                sample: fix,
              )) {
                final eventId = fix.eventId;
                if (eventId != null) {
                  await _acknowledgeCommitted(eventId, trackId: trackId);
                }
              } else {
                left = true;
              }
            }
            await _pointTail;
          });
          _requireStorage();
        });
      } finally {
        await closeReopened();
      }
      // Live fixes held meanwhile are in the journal too.
      _journalBehind = left;
      _reportUnsavedFixes(0);
    });
  }

  /// Reopens [trackId] for its late fixes, of which [first] is the oldest,
  /// unless it takes no more.
  Future<void> _reopenForLateFixes(String trackId, LocationSample first) async {
    final store = _store;
    final track = await store.getTrack(trackId);
    if (track == null || !track.isResumable || store is! LateFixRepository) {
      return;
    }
    _reopened = track;
    try {
      await (store as LateFixRepository)
          .reopenForLateFixes(trackId, startedAt: first.capturedAt);
    } on Object {
      _reopened = null;
      rethrow;
    }
    _motionGate = MotionGate(track.config);
    await _safeHealthEvent(
      trackId: trackId,
      type: 'late_fixes_stored',
      details: const <String, Object?>{},
    );
  }

  /// Hands the phone's journal to [store] page by page, oldest first, with
  /// the number of fixes after each page.
  Future<void> _readJournal(
    Future<void> Function(List<LocationSample> fixes, int remaining) store,
  ) async {
    final tracker = _tracker as Object;
    if (tracker is PagedNativeLocationAdapter) {
      try {
        return await _readPagedJournal(tracker, store);
      } on TrackingNativeException catch (error) {
        if (error.code != 'capability_unsupported') rethrow;
      }
    }
    final pending = <LocationSample>[
      ...await askPhone(_tracker.pendingLocations),
    ]..sort((left, right) {
        final byTime = left.capturedAt.compareTo(right.capturedAt);
        if (byTime != 0) return byTime;
        return (left.eventId ?? '').compareTo(right.eventId ?? '');
      });
    for (var start = 0; start < pending.length; start += _drainPageSize) {
      final end = math.min(start + _drainPageSize, pending.length);
      await store(pending.sublist(start, end), pending.length - end);
      if (_disposed) return;
    }
  }

  /// Fixes replayed per acknowledgement when the journal is not paged.
  static const _drainPageSize = 100;

  Future<void> _readPagedJournal(
    PagedNativeLocationAdapter tracker,
    Future<void> Function(List<LocationSample> fixes, int remaining) store,
  ) async {
    String? cursor;
    for (var pageIndex = 0; pageIndex < 1000; pageIndex += 1) {
      final page = await askPhone(
        () => tracker.pendingLocationPage(cursor: cursor),
      );
      await store(page.events, page.remainingCount);
      if (!page.hasMore || _disposed) return;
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

  /// Tells the session how many fixes are still to be stored, and lets
  /// opening return, when there are enough of them to notice.
  void _reportUnsavedFixes(int count) {
    final shown = count > _mentionableFixes || count > 0 && _unsavedFixCount > 0
        ? count
        : 0;
    if (shown == _unsavedFixCount) return;
    _unsavedFixCount = shown;
    shown > 0 ? _openNow() : _reviewHealthIssues();
    unawaited(_publishSessionSnapshot());
  }

  /// How many fixes the phone journaled for [trackId], per capture
  /// generation; null when it does not count them.
  Future<Map<String, int>?> _journaledFixCounts(String trackId) async {
    final tracker = _tracker as Object;
    if (tracker is! JournaledFixCountAdapter || _store is! LateFixRepository) {
      return null;
    }
    try {
      return <String, int>{
        for (final count
            in await askPhone(() => tracker.journaledFixCounts(trackId)))
          count.captureGenerationId: count.count,
      };
    } on Object {
      return null;
    }
  }

  /// Compares [journaled] with what is stored of [trackId], in the
  /// background. Fixes still in the journal are not missing, so this runs
  /// only once all of them were read.
  void _checkFixCounts(String trackId, Map<String, int>? journaled) {
    final store = _store;
    if (journaled == null ||
        journaled.isEmpty ||
        _journalBehind ||
        store is! LateFixRepository) {
      return;
    }
    unawaited(
      _quietly(() async {
        final stored =
            await (store as LateFixRepository).storedFixCounts(trackId);
        var missing = 0;
        for (final MapEntry(:key, :value) in journaled.entries) {
          missing += math.max(0, value - (stored[key] ?? 0));
        }
        if (missing == (_missingFixes[trackId] ?? 0)) return;
        if (missing == 0) {
          _missingFixes.remove(trackId);
        } else {
          _missingFixes[trackId] = missing;
          await _safeHealthEvent(
            trackId: trackId,
            type: 'fixes_missing',
            details: <String, Object?>{'count': missing},
          );
        }
        await _observeHealth();
      }),
    );
  }

  /// The final step count recorded last, as its generation and count.
  (String, int)? _recordedEndedSteps;

  /// Records the final step count of a capture of [trackId] that ended while
  /// the route goes on, for example when the location was turned off: the
  /// phone keeps only the newest one. The fixes of that capture come first.
  void _recordEndedSteps(String trackId) {
    final last = _nativeStatus?.stepFinal;
    final store = _store;
    if (last == null ||
        last.trackId != trackId ||
        _recordedEndedSteps == (last.captureGenerationId, last.stepCount) ||
        _liveFixesWait ||
        store is! RouteSummaryRepository) {
      return;
    }
    _recordedEndedSteps = (last.captureGenerationId, last.stepCount);
    _pointTail = _pointTail.then(
      (_) => _quietly(
        () => (store as RouteSummaryRepository).recordStepCount(
          trackId,
          captureGenerationId: last.captureGenerationId,
          stepCount: last.stepCount,
          coverage: last.coverage,
        ),
      ),
    );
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
      final status = await askPhone(_tracker.runtimeState);
      final newest = store is ContinuityTrackRepository
          ? await (store as ContinuityTrackRepository).findLastRawPoint(trackId)
          : null;
      final summaries = store as RouteSummaryRepository;
      final last = status.stepFinal;
      // The phone keeps its newest final count while the next route records.
      // Native code that does not name the count's route is believed only for
      // the generation of this route's newest fix.
      if (last != null &&
          (last.trackId == null
              ? newest?.captureGenerationId == last.captureGenerationId
              : last.trackId == trackId)) {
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
          status.trackId != trackId ||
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
      return await askPhone(tracker.stepCounterDiagnostics);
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

  /// Waits until the phone has carried out a stop it accepted: it goes on
  /// recording for some seconds. A question that fails is asked again. A
  /// phone that does not answer, or still records afterwards, is
  /// `native_call_timeout`.
  Future<void> _waitUntilNativeStopped() async {
    final watch = Stopwatch()..start();
    for (var look = 0; looksAgainAtStop(look, watch.elapsed); look += 1) {
      try {
        if (!await askPhone(_tracker.isRunning)) return;
      } on Object catch (error) {
        if (_isTimeout(error)) rethrow;
      }
      await untilNextStopLook();
    }
    throw _stillStopping();
  }

  /// Runs [action], which aborts or erases [track], as a lifecycle command:
  /// the phone accepts it, no fix is stored behind it, and the session says
  /// what is left. [action] calls `stopped` once the phone has accepted.
  Future<T> _endCaptureWith<T>(
    Track? track,
    Future<T> Function(void Function() stopped) action,
  ) =>
      _serializeCommand(() async {
        var stopped = false;
        if (track == null || track.isTerminal) {
          await _pointTail;
          return action(() => stopped = true);
        }
        _closingTrackId = track.id;
        try {
          return await _holdingLiveFixes(() async {
            if (await _otherRecordedTrack(track.id) == null) {
              await _bindNativeCommandLease(track.id);
            }
            final result = await action(() => stopped = true);
            _endCapture(track.id);
            if (await _store.findActiveTrack() == null) await _showResting();
            return result;
          });
        } on Object {
          await _dropNativeCommandLease(track.id);
          _closingTrackId = null;
          if (stopped) {
            _endCapture(track.id);
            await _showClosed(
              track,
              TrackerStatus(
                lifecycle: TrackerLifecycle.interrupted,
                trackId: track.id,
                lastPointAt: track.lastPointAt,
              ),
            );
          }
          await _quietly(_reconcile);
          _retryLater();
          rethrow;
        } finally {
          _closingTrackId = null;
        }
      });

  /// Runs a command after every one given before it. What an earlier one
  /// could not finish is repaired first, so the command finds the routes as
  /// the phone has them.
  Future<T> _serializeCommand<T>(Future<T> Function() action) =>
      _serialize(() async {
        if (_retryTimer != null) await _recover();
        return action();
      });

  Future<T> _serialize<T>(Future<T> Function() action) async {
    _ensureNotDisposed();
    final previous = _commandTail;
    final completer = Completer<void>();
    _commandTail = completer.future;
    await previous.catchError((Object _) {});
    try {
      _ensureNotDisposed();
      return await action();
    } on DatabaseException catch (error, stack) {
      Error.throwWithStackTrace(_storageError(error), stack);
    } finally {
      completer.complete();
      // The caller reads the session next, so it has to be current.
      await _sessionPublication;
    }
  }

  /// What a host gets when the route database refuses a command: the
  /// registered code, never the database's own error, whose text quotes the
  /// values it failed on.
  static TrackingStorageException _storageError(DatabaseException error) =>
      TrackingStorageException(
        code: 'route_storage_unavailable',
        message: 'The route database cannot store right now '
            '(${redactedError(error)}). The phone keeps every fix.',
      );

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
    ExportFileWriter? writer,
  }) async {
    await initialize();
    await _pointTail;
    await _requireAllFixes(trackId);
    final exports = writer == null
        ? _exports
        : TrackExportService(repository: _store, fileWriter: writer);
    return exports.exportTrack(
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
      await _clearNativeTrackData(<String>[trackId]);
    });
  }

  @override
  Future<TrackBundle> loadTrackBundle(String trackId) async {
    await initialize();
    return _store.loadTrackBundle(trackId);
  }

  /// Removes what the phone still keeps of deleted routes. Best effort: a fix
  /// left behind is dropped when the journal is next read.
  Future<void> _clearNativeTrackData(Iterable<String> trackIds) async {
    final tracker = _tracker as Object;
    if (tracker is! TrackScopedNativeDataAdapter) return;
    try {
      for (final trackId in trackIds) {
        await askPhone(() => tracker.clearNativeTrackData(trackId));
      }
    } on Object {
      // The routes are already gone from the database.
    }
  }

  Future<LocationSample?> getLastNativeLocation() async {
    await initialize();
    return askPhone(_tracker.lastLocation);
  }

  Future<bool> openAppSettings() async {
    await initialize();
    return askPhone(_tracker.openAppSettings);
  }

  Future<TrackingSettingsResult> openSettings(
    TrackingSettingsDestination destination,
  ) async {
    await initialize();
    final tracker = _tracker as Object;
    const application = TrackingSettingsDestination.application;
    if (tracker is TrackerSettingsAdapter) {
      final result = await askPhone(() => tracker.openSettings(destination));
      if (result.opened || destination == application) return result;
      // No phone has every page, but every phone has the app's own.
      return TrackingSettingsResult(
        destination: application,
        supported: result.supported,
        opened: await askPhone(_tracker.openAppSettings),
        message: result.message,
      );
    }
    if (destination == application) {
      return TrackingSettingsResult(
        destination: destination,
        supported: true,
        opened: await askPhone(_tracker.openAppSettings),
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
    final tracker = _tracker as Object;
    if (tracker is TrackerSettingsAdapter) {
      return askPhone(tracker.batteryOptimizationState);
    }
    return const BatteryOptimizationState.unsupported();
  }

  /// What the phone, the journal and the database say right now. A part that
  /// does not answer is left out and named as an issue; this never fails
  /// because of it.
  Future<TrackingHealthSnapshot> healthSnapshot() async {
    await initialize();
    final observedAt = _clock();
    final tracker = _tracker as Object;
    var answered = true;
    Future<T> ask<T>(
      Future<T> Function()? question,
      FutureOr<T> Function() otherwise,
    ) async {
      if (question == null) return otherwise();
      try {
        return await askPhone(question);
      } on Object {
        answered = false;
        return otherwise();
      }
    }

    const nothing = <String, Object?>{};
    final (protocol, status, readiness, nativeState, journal, storage) = await (
      ask(
        tracker is NativeProtocolAdapter ? tracker.protocolInfo : null,
        NativeTrackingProtocol.legacy,
      ),
      ask(_tracker.runtimeState, () => _nativeStatus ?? _currentStatus),
      ask(checkReadiness, _readinessOrUnknown),
      ask(
        tracker is NativeTrackingHealthAdapter
            ? tracker.nativeHealthState
            : null,
        () => nothing,
      ),
      ask(
        tracker is NativeJournalDiagnosticsAdapter
            ? tracker.nativeJournalDiagnostic
            : null,
        () => nothing,
      ),
      ask(
        tracker is StorageReportAdapter
            ? () => tracker.storageReport(
                  exportDirectoryName: configuration.exportDirectoryName,
                )
            : null,
        () => (freeBytes: null, exportBytes: null),
      ),
    ).wait;
    final rawStats = journal['stats'];
    final stats = rawStats is Map
        ? rawStats.map((key, value) => MapEntry(key.toString(), value))
        : nothing;
    final pendingEvents = (stats['pendingRows'] as num?)?.toInt() ??
        (nativeState['pendingLocationCount'] as num?)?.toInt();
    final pendingBytes = (stats['pendingPayloadBytes'] as num?)?.toInt();
    final unreadableEvents = (stats['unreadableRows'] as num?)?.toInt() ?? 0;
    final recording = status.lifecycle == TrackerLifecycle.tracking;
    final silent = recording && _isSilentTooLong(observedAt);
    if (silent && _fixState != TrackingFixState.firstFixTimedOut) {
      _fixState = TrackingFixState.stale;
    } else if (!silent && _fixState == TrackingFixState.stale) {
      // Heard from again; an accepted fix makes it healthy.
      _fixState = TrackingFixState.acquiringFix;
    }
    final blocker = recording ? status.captureBlocker : null;
    final storageFailure = _storageFailure;
    final missing = await _missingFixCount();
    final issues = <TrackingHealthIssue>[
      ..._readinessIssues(readiness),
      if (blocker != null &&
          !readiness.issues.any((issue) => issue.code == blocker))
        TrackingHealthIssue(
          code: blocker,
          blocking: blocker != CaptureBlocker.batterySaverStopsLocation,
          message: 'The phone cannot record right now. It continues by itself '
              'once the cause is gone.',
        ),
      if (!answered)
        const TrackingHealthIssue(
          code: 'native_state_unavailable',
          blocking: false,
          message: 'The phone did not answer every question.',
        ),
      if (recording && _fixState == TrackingFixState.firstFixTimedOut)
        const TrackingHealthIssue(
          code: 'first_fix_timeout',
          blocking: false,
        ),
      if (silent && _fixState == TrackingFixState.stale)
        const TrackingHealthIssue(
          code: 'native_fix_stale',
          blocking: false,
          message: 'The route is being recorded, but the phone has delivered '
              'no location for several minutes.',
        ),
      if (storageFailure != null)
        TrackingHealthIssue(
          code: 'route_storage_unavailable',
          blocking: true,
          message: _isDiskFull(storageFailure)
              ? 'The phone has no free space left. Fixes wait in the native '
                  'journal until some is freed.'
              : 'The route database cannot store right now. Fixes wait in the '
                  'native journal, and storing is tried again.',
        ),
      if (_unfinishedRecovery.isNotEmpty)
        const TrackingHealthIssue(
          code: 'recovery_incomplete',
          blocking: false,
          message: 'Unfinished work of an earlier run could not be completed '
              'yet; it is tried again.',
        ),
      if (missing > 0)
        TrackingHealthIssue(
          code: 'fixes_missing',
          blocking: false,
          message: 'The phone recorded $missing more fixes than are stored.',
        ),
      if (journal['healthy'] == false &&
          journal['errorType'] != 'capability_unsupported')
        const TrackingHealthIssue(
          code: 'native_journal_unhealthy',
          blocking: true,
        ),
      if (unreadableEvents > 0)
        TrackingHealthIssue(
          code: 'native_journal_unreadable_fixes',
          blocking: false,
          message: '$unreadableEvents waiting fixes could not be read and '
              'were set aside.',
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
          message: 'The route database was damaged. What could be read moved '
              'to a new one; the damaged file is deleted after 30 days.',
        ),
      if (_routesLost)
        const TrackingHealthIssue(
          code: 'route_database_lost',
          blocking: false,
          message: 'The route database was damaged and Android deleted it '
              'before it could be read. The routes recorded before are gone; '
              'recording goes on in a new database.',
        ),
      if (_routesWaitForOpening)
        const TrackingHealthIssue(
          code: 'routes_not_restored',
          blocking: false,
          message: 'Not all routes could be read out of the damaged database. '
              'The next start of the app tries again.',
        ),
      if (_backupChoiceFailure case final reason?)
        TrackingHealthIssue(
          code: 'route_backup_choice_not_applied',
          blocking: false,
          message: configuration.includeRoutesInBackup
              ? 'Phone backups may leave the routes out ($reason).'
              : 'Phone backups may contain the routes ($reason).',
        ),
      if ((storage.freeBytes ?? _fewFreeBytes) < _fewFreeBytes)
        const TrackingHealthIssue(
          code: TrackingHealthIssue.deviceStorageLow,
          blocking: false,
          message: 'The phone has almost no free space left. A full phone '
              'stores no more fixes.',
        ),
      if (await _routesTakeTooMuch())
        const TrackingHealthIssue(
          code: 'route_storage_large',
          blocking: false,
          message: 'The stored routes take up more than the app allows. Old '
              'ones can be deleted.',
        ),
      if (await _failingUploadAttempts() case final attempts
          when attempts >= _manyUploadAttempts)
        TrackingHealthIssue(
          code: 'uploads_failing',
          blocking: false,
          message: 'An upload failed $attempts times in a row. The later '
              'fixes of its route wait behind it.',
        ),
      if (pendingEvents != null && pendingEvents >= 8000)
        const TrackingHealthIssue(
          code: 'native_queue_pressure',
          blocking: false,
        ),
    ];
    final trackId = status.trackId;
    // Which route another account records, and when its positions arrived,
    // is not for this one.
    final foreign = await _isForeign(trackId);
    final foreignTimes = foreign || await _isForeign(_timedTrackId);
    final foreignPoint = foreign || await _isForeign(_lastAcceptedTrackId);
    final snapshot = TrackingHealthSnapshot(
      observedAt: observedAt,
      status: foreign
          ? const TrackerStatus(lifecycle: TrackerLifecycle.idle)
          : status,
      readiness: readiness,
      nativeProtocol: protocol,
      nativeServiceState:
          nativeState['actualState']?.toString() ?? status.lifecycle.name,
      providerState: providerStateForPermission(readiness.permissions),
      fixState: foreign ? TrackingFixState.idle : _fixState,
      lastNativeFixAt: foreignTimes
          ? null
          : trackId == null
              ? _lastNativeFixAt
              : trackingHealthDate(nativeState['lastPointAt']) ??
                  _lastNativeFixAt,
      lastJournaledAt: foreignTimes ? null : _lastJournaledAt,
      lastCommittedAt: foreignTimes ? null : _lastCommittedAt,
      lastAcceptedAt: foreignPoint ? null : _lastAcceptedAt,
      pendingNativeEvents: pendingEvents,
      pendingNativeBytes: pendingBytes,
      issues: issues,
    );
    _currentHealth = snapshot;
    if (!_healthController.isClosed) _healthController.add(snapshot);
    return snapshot;
  }

  /// A day of recording takes less than a tenth of it.
  static const _fewFreeBytes = 100 * 1024 * 1024;

  /// The tenth attempt comes about 50 minutes after the first.
  static const _manyUploadAttempts = 10;

  RouteStorageRepository? get _routeStorage => switch (_store as Object) {
        final RouteStorageRepository store => store,
        _ => null,
      };

  Future<bool> _routesTakeTooMuch() async {
    final limit = configuration.storageWarningBytes;
    final store = _routeStorage;
    if (limit == null || store == null) return false;
    try {
      return (await store.storageBytes()).database > limit;
    } on Object {
      return false;
    }
  }

  Future<int> _failingUploadAttempts() async {
    final owner = _uploadOwner;
    final store = _routeStorage;
    if (_uploader == null || owner == null || store == null) return 0;
    try {
      return await store.failedUploadAttempts(owner);
    } on Object {
      return 0;
    }
  }

  /// Reports an upload that keeps failing once it has failed often.
  Future<void> _observeFailingUploads() async {
    if (_disposed) return;
    final known = _currentHealth?.issues
            .any((issue) => issue.code == 'uploads_failing') ??
        false;
    if ((await _failingUploadAttempts() >= _manyUploadAttempts) != known) {
      await _observeHealth();
    }
  }

  static List<TrackingHealthIssue> _readinessIssues(
    TrackingReadiness readiness,
  ) =>
      <TrackingHealthIssue>[
        for (final issue in readiness.issues)
          TrackingHealthIssue(
            code: issue.code,
            blocking: issue.blocking,
            message: issue.message,
          ),
      ];

  /// How many fixes never arrived of the routes this account has.
  Future<int> _missingFixCount() async {
    var missing = 0;
    for (final MapEntry(key: trackId, :value)
        in _missingFixes.entries.toList()) {
      try {
        final track = await _store.getTrack(trackId);
        if (track == null) {
          _missingFixes.remove(trackId);
        } else if (_uploadOwner?.owns(track) ?? true) {
          missing += value;
        }
      } on Object {
        // The next report may tell.
      }
    }
    return missing;
  }

  /// Whether [trackId] is a route the signed-in account must not learn
  /// about; true as well when that cannot be told.
  Future<bool> _isForeign(String? trackId) async {
    final owner = _uploadOwner;
    if (owner == null || trackId == null) return false;
    final current = _currentSession?.currentTrack;
    if (current != null && current.id == trackId) return !owner.owns(current);
    try {
      final track = await _store.getTrack(trackId);
      return track == null || !owner.owns(track);
    } on Object {
      return true;
    }
  }

  /// SQLITE_FULL.
  static bool _isDiskFull(Object error) =>
      error is DatabaseException && (error.getResultCode() ?? 0) & 0xff == 13;

  Future<TrackingDoctorReport> runSetupDoctor() async {
    final health = await healthSnapshot();
    final battery = await batteryOptimizationState();
    final permissions = health.readiness.permissions;
    final capabilities = health.readiness.capabilities;
    final findings = <TrackingDoctorFinding>[
      TrackingDoctorFinding(
        code: 'background_tracking_capability',
        severity: TrackingDoctorFindingSeverity.error,
        applicable: true,
        passed: capabilities.backgroundTracking,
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
        passed: permissions.location == LocationPermissionLevel.always,
        troubleshootingAnchor: '#location-permissions',
      ),
      TrackingDoctorFinding(
        code: 'precise_location',
        severity: TrackingDoctorFindingSeverity.error,
        applicable: true,
        passed: permissions.preciseLocation,
        troubleshootingAnchor: '#location-permissions',
      ),
      TrackingDoctorFinding(
        code: 'notification_permission',
        severity: permissions.notificationRequired
            ? TrackingDoctorFindingSeverity.error
            : TrackingDoctorFindingSeverity.warning,
        applicable: true,
        passed: permissions.notificationGranted,
        troubleshootingAnchor: '#location-permissions',
      ),
      TrackingDoctorFinding(
        code: 'background_restricted',
        severity: TrackingDoctorFindingSeverity.error,
        applicable: battery.supported || permissions.backgroundRestricted,
        passed: !permissions.backgroundRestricted,
        troubleshootingAnchor: '#battery-optimization',
      ),
      TrackingDoctorFinding(
        code: 'background_refresh',
        severity: TrackingDoctorFindingSeverity.warning,
        applicable: permissions.platform == 'ios',
        passed: permissions.backgroundRefreshAvailable,
        troubleshootingAnchor: '#background-app-refresh',
      ),
      TrackingDoctorFinding(
        code: 'activity_recognition',
        severity: TrackingDoctorFindingSeverity.warning,
        applicable: capabilities.activityRecognition,
        passed: permissions.activityRecognitionGranted,
        troubleshootingAnchor: '#no-activity-classification',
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

  Future<TrackingSupportReport> createSupportReport() => _supportReport();

  /// A support report. With [owner], it lists only days on which that
  /// account recorded and no other did: the phone counts its days for
  /// everybody together, and when somebody recorded is theirs to tell.
  Future<TrackingSupportReport> _supportReport({TrackingOwner? owner}) async {
    final health = await healthSnapshot();
    final tracker = _tracker as Object;
    Map<String, Object?> device = const <String, Object?>{};
    var battery = const BatteryOptimizationState.unsupported();
    await _quietly(() async {
      if (tracker is DeviceReportAdapter) {
        device = await askPhone(tracker.deviceReport);
      }
    });
    await _quietly(() async {
      battery = await askPhone(batteryOptimizationState);
    });
    if (owner != null) {
      final days = switch (device['recordingDays']) {
        final List<Object?> days =>
          days.whereType<Map<Object?, Object?>>().toList(),
        _ => const <Map<Object?, Object?>>[],
      };
      // The phone counts for everybody together. A day is listed only when
      // the routes say that it was this account's alone: none when they
      // cannot be read now, or are kept where nobody can ask.
      var own = const <int>{};
      await _quietly(() async {
        final store = _repository;
        if (store is RouteStorageRepository) {
          own = await (store as RouteStorageRepository).daysOnlyOf(
            owner,
            days.map((day) => day['epochDay']).whereType<int>(),
          );
        }
      });
      device = <String, Object?>{
        ...device,
        'recordingDays': <Object?>[
          for (final day in days)
            if (own.contains(day['epochDay'])) day,
        ],
      };
    }
    return TrackingSupportReport(
      createdAt: _clock(),
      protocolVersion: health.nativeProtocol.version,
      capabilities: health.nativeProtocol.capabilityCodes,
      health: health,
      batteryOptimization: battery,
      packageVersion: packageVersion,
      device: device,
      recordingDays: switch (device['recordingDays']) {
        final List<Object?> days => days
            .whereType<Map<Object?, Object?>>()
            .map((day) => day.map((key, value) => MapEntry('$key', value))),
        _ => const <Map<String, Object?>>[],
      },
    );
  }

  Future<void> deleteExport(TrackExportResult result) async {
    await initialize();
    await _exports.deleteExport(result);
  }

  void _ensureNotDisposed() {
    if (_disposed) throw StateError('TrackingClient is disposed.');
  }

  /// Throws while a route is being recorded; nothing is closed then. A phone
  /// that does not answer cannot keep the app from closing.
  Future<void> _requireDisposable() async {
    if (!_initialized) return;
    final bool recording;
    try {
      recording = await askPhone(_tracker.isRunning);
    } on Object {
      return;
    }
    if (recording) {
      throw const TrackingNativeException(
        code: 'invalid_state',
        message: 'A route is being recorded. Pause or complete it before '
            'dispose().',
      );
    }
  }

  Future<void> dispose() async {
    if (_disposed) return;
    await _requireDisposable();
    await _close();
  }

  /// Longest wait for work in progress when closing.
  static const _closingPatience = Duration(seconds: 2);

  /// Closes everything, whether or not the phone records: it goes on, and
  /// the next client takes over. Work in progress gets a moment to finish;
  /// [settled] is the caller's own. Fixes not stored by then stay in the
  /// phone's journal.
  Future<void> _close({Future<void> Function()? settled}) async {
    if (_disposed) return;
    _disposed = true;
    _openingTimer?.cancel();
    _timers.cancelAll();
    _appLifecycle?.dispose();
    await _locationSubscription?.cancel();
    await _activitySubscription?.cancel();
    await _nativeStatusSubscription?.cancel();
    await _currentTrackSubscription?.cancel();
    await _briefly(() async {
      await _commandTail;
      await _pointTail;
      await settled?.call();
      await _batchUploader?.dispose();
    });
    // An opening that failed has waited for the phone long enough: it is
    // told, and nobody waits for its answer.
    final told = _quietly(_tellDatabaseCloses);
    if (_initialized) await _briefly(() => told);
    await _briefly(_tracker.dispose);
    await _repository?.close();
    await _statusController.close();
    await _activityController.close();
    await _pointController.close();
    await _sessionController.close();
    await _healthController.close();
  }

  /// Android keeps a database that is deleted while the app uses it. From
  /// here on the app no longer does, and a file that goes was deleted on
  /// purpose.
  Future<void> _tellDatabaseCloses() async {
    final store = _repository;
    final tracker = _tracker as Object;
    if (_ownsRepository &&
        store is SqliteTrackRepository &&
        tracker is RouteDatabaseCheckAdapter) {
      await tracker.routeDatabaseClosing(store.path);
    }
  }

  static Future<void> _briefly(Future<void> Function() work) => _quietly(
        () => work().timeout(_closingPatience, onTimeout: () {}),
      );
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
        TrackingExportFilesController,
        TrackingStorageController,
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
    _client._onRoutesRestored = () => _changed(null);
    if (_client._routesIncomplete) unawaited(_client._announceRestored());
    _upkeep = _upkeepFor(_owner)..catchUp();
  }

  RouteUpkeep _upkeepFor(TrackingOwner owner) => RouteUpkeep(
        owner: owner,
        details: _details,
        turn: _client._pointsSettled,
        cleanView: _bringCleanedViewUpToDate,
        changed: _changed,
      );

  /// Does what the matching button of the host would have done after
  /// [action]: refresh lists and prepare the finished route's details.
  void _afterNativeUserAction(Track track, NativeUserActionType action) {
    if (_disposed || !_owner.owns(track)) return;
    if (action == NativeUserActionType.stop) _prepareEnded(track.id);
    _changed(track.id);
  }

  /// Prepares the details and the cleaned view of a route that just ended.
  void _prepareEnded(String trackId) => _upkeep
    ..catchUp()
    ..want(<String>[trackId], cleanedView: true);

  final TrackingClient _client;
  TrackingOwner _owner;
  late final StreamSubscription<TrackingSessionSnapshot> _sessionSubscription;
  final StreamController<TrackingSessionSnapshot> _sessions =
      StreamController<TrackingSessionSnapshot>.broadcast();
  final StreamController<TrackHistoryEvent> _history =
      StreamController<TrackHistoryEvent>.broadcast();
  TrackingSessionSnapshot? _snapshot;
  late RouteUpkeep _upkeep;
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
    final madeFor = _client._snapshotOwners[source];
    if (track == null
        ? madeFor == null || _sameOwner(madeFor, _owner)
        : _owner.owns(track)) {
      _foreignConflictTrackId = null;
      _foreignConflictToken = null;
      return _snapshot = source;
    }
    final liveForeign = track != null &&
        (track.status == TrackStatus.active ||
            track.status == TrackStatus.starting ||
            track.status == TrackStatus.stopping);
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
      .asyncMap((point) async => await _ownsPoint(point) ? point : null)
      .where((point) => point != null)
      .cast<TrackPoint>();

  /// The route of the newest point, read once: its owner never changes.
  Track? _pointRoute;

  Future<bool> _ownsPoint(TrackPoint point) async {
    var route = _pointRoute;
    if (route?.id != point.trackId) {
      _pointRoute = route = await _client.getTrack(point.trackId);
    }
    return route != null && _owner.owns(route);
  }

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
    await _client.initialize();
    // Commands already given belong to the account that gave them.
    final active =
        await _client._serializeCommand(_client._store.findActiveTrack);
    if (active != null &&
        previous.owns(active) &&
        policy == OwnerSwitchPolicy.pauseAndPreserveCurrent) {
      await pauseTrack(trackId: active.id, reason: 'owner_switched');
    }
    await _client._serializeCommand(() async {
      final active = await _client._store.findActiveTrack();
      if (active != null) {
        if (!previous.owns(active)) {
          throw const TrackingOwnershipException(
            code: 'owner_scope_conflict',
            message:
                'A foreign active capture must be resolved before switching.',
          );
        }
        throw TrackingConflictException(
          code: 'active_track_conflict',
          message: 'Pause the active route before switching owner scope.',
          trackId: active.id,
        );
      }
      _owner = next;
      _snapshot = null;
      unawaited(_upkeep.stop());
      _upkeep = _upkeepFor(next)..catchUp();
      _client._bindOwner(next);
      await _client._showResting();
      await _client._publishSessionSnapshot();
    });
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
    await _client.initialize();
    final trips = _tripStore;
    final operationId = request.operationId ?? const Uuid().v4();
    final existing = await trips.findTripOperationForOwner(
      owner: _owner,
      operationId: operationId,
      type: TripOperationType.start,
    );
    if (existing != null) {
      if (existing.stage != TripOperationStage.completed) {
        await _finishTripStart(existing);
      }
      return _startedTrip(existing.tripId, existing.legTrackId);
    }
    final config =
        request.config ?? _client.configuration.defaultTrackingConfig;
    TripOperationRecord? operation;
    final TrackStartResult result;
    try {
      result = await _client._startNewTrack(
        TrackStartRequest(
          owner: _owner,
          routeId: request.routeId,
          requestedTrackId: request.requestedTripId,
          config: request.config,
        ),
        // Known before the phone starts, so a start that is cut short is
        // finished, or marked as failed, at the next opening.
        beforeCapture: (trackId) async {
          operation = (await trips.registerImplicitTripStart(
            owner: _owner,
            tripId: trackId,
            operationId: operationId,
            routePresentation: request.routePresentation,
            captureIntent: config.captureIntent,
            reason: 'trip_started',
          ))
              .operation;
          final label = request.dayLabel;
          if (label != null && trips is TripDayRepository) {
            await (trips as TripDayRepository).labelTripDay(trackId, label);
          }
        },
      );
    } on Object {
      await _failTripOperation(operation);
      rethrow;
    }
    await _settleTripStart(operation!);
    _changed(result.trackId, TrackHistoryChangeKind.created);
    return _startedTrip(operation!.tripId, result.trackId);
  }

  Future<TripStartResult> _startedTrip(String tripId, String? trackId) async {
    final bundle = await _tripStore.loadTripBundleForOwner(_owner, tripId);
    return TripStartResult(
      trip: bundle.trip,
      leg: bundle.legs.firstWhere(
        (leg) => leg.trackId == trackId,
        orElse: () => bundle.legs.first,
      ),
    );
  }

  /// Records the day of a start that failed, for the host that tries again
  /// with the same operation ID.
  Future<void> _finishTripStart(TripOperationRecord operation) async {
    final trackId = operation.legTrackId;
    final track = trackId == null ? null : await _ownedTrack(trackId);
    if (track == null || track.isTerminal) {
      throw TrackingTripException(
        code: 'trip_operation_conflict',
        message: 'The day this operation started has ended.',
        tripId: operation.tripId,
      );
    }
    await _client._serializeCommand(() async {
      final readiness = await _client._requireReadinessForNativeStart();
      final current = await _requireOwnedTrack(track.id);
      if (current.isResumable) {
        await _client._resumeTrack(
          current.id,
          precheckedReadiness: readiness,
        );
      } else {
        await _client._activateExistingActiveTrack(current);
      }
      await _settleTripStart(operation);
    });
    _changed(track.id);
  }

  /// Notes that the phone records the day. When that cannot be stored now,
  /// recovery does it: the start itself worked.
  Future<void> _settleTripStart(TripOperationRecord operation) async {
    try {
      await _tripStore.markTripOperationStage(
        operationRecordId: operation.id,
        stage: TripOperationStage.completed,
      );
    } on Object {
      _client._retryLater();
    }
  }

  Future<void> _failTripOperation(TripOperationRecord? operation) async {
    if (operation == null) return;
    await _client._forgetCommand(
      operation.id,
      () => _tripStore.markTripOperationStage(
        operationRecordId: operation.id,
        stage: TripOperationStage.failed,
      ),
    );
  }

  @override
  Future<TripLifecycleResult> endCurrentDay({
    String reason = 'day_completed',
    String? operationId,
  }) async {
    await _client.initialize();
    final trip = await _tripOfCurrentDay();
    if (trip == null) {
      final existing = operationId == null
          ? null
          : await _tripStore.findTripOperationForOwner(
              owner: _owner,
              operationId: operationId,
              type: TripOperationType.endDay,
            );
      if (existing != null &&
          existing.stage == TripOperationStage.completed &&
          existing.legTrackId != null) {
        return _finishedTrip(existing.tripId, existing.legTrackId!);
      }
      throw const TrackingTripException(
        code: 'trip_not_active',
        message: 'There is no day to end.',
      );
    }
    return _finishTrip(
      trip,
      reason: reason,
      operationId: operationId ?? const Uuid().v4(),
      completeTrip: false,
    );
  }

  /// The Trip whose current day this owner records, has paused or left
  /// interrupted.
  Future<Trip?> _tripOfCurrentDay() async {
    final trips = _tripStore;
    if (trips is! TripDayRepository) {
      final page = await trips.listTripPage(
        TripQuery(owner: _owner, limit: 1, statuses: const {TripStatus.active}),
      );
      return page.items.isEmpty ? null : page.items.single;
    }
    final tracks = _client._ownerStore;
    final day = await tracks.findActiveTrackForOwner(_owner) ??
        await tracks.findLatestPausedTrackForOwner(_owner);
    if (day == null) return null;
    // A route started without a Trip has one of its own, with the same ID.
    final tripId =
        await (trips as TripDayRepository).tripOfDay(day.id) ?? day.id;
    final trip = await trips.getTripForOwner(_owner, tripId);
    return trip?.currentLegTrackId == day.id ? trip : null;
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
      final ended =
          operationId == null ? null : await _dayEndedSince(trip, operationId);
      if (ended != null) return ended;
      final readiness = await _client._requireReadinessForNativeStart();
      final lastLegId = trip.currentLegTrackId;
      final lastLeg =
          lastLegId == null ? null : await _client._store.getTrack(lastLegId);
      final selectedConfig = config ??
          (lastLeg == null
              ? _client.configuration.defaultTrackingConfig
              : configForNewRoute(lastLeg.config));
      // Fixes the phone still holds belong to an earlier day.
      await TrackingClient._quietly(_client._storeLateFixes);
      final prepared = await _tripStore.prepareNextTripLeg(
        owner: _owner,
        tripId: trip.id,
        config: selectedConfig,
        operationId: operationId ?? const Uuid().v4(),
        confirmCompletedTripContinuation: confirmCompletedTripContinuation,
      );
      final leg = prepared.track;
      final disposition = prepared.created
          ? TripContinueDisposition.createdLeg
          : leg.isResumable
              ? TripContinueDisposition.resumedInterruptedLeg
              : TripContinueDisposition.reusedActiveLeg;
      try {
        if (prepared.created) {
          await _client._beginRecording(
            leg,
            failureReason: 'trip_continue_native_start_failed',
          );
        } else if (leg.isResumable) {
          await _client._resumeTrack(leg.id, precheckedReadiness: readiness);
        } else {
          await _client._activateExistingActiveTrack(leg);
        }
      } on Object {
        await _failTripOperation(prepared.operation);
        rethrow;
      }
      await _settleTripStart(prepared.operation);
      _changed(
        leg.id,
        prepared.created
            ? TrackHistoryChangeKind.created
            : TrackHistoryChangeKind.updated,
      );
      final bundle = await _tripStore.loadTripBundleForOwner(_owner, trip.id);
      return TripContinueResult(
        trip: bundle.trip,
        leg: bundle.legs.firstWhere((item) => item.trackId == leg.id),
        disposition: disposition,
      );
    });
  }

  /// The day of [trip] that [operationId] had started, when that day is over:
  /// giving the same command again starts nothing.
  Future<TripContinueResult?> _dayEndedSince(
    Trip trip,
    String operationId,
  ) async {
    final operation = await _tripStore.findTripOperationForOwner(
      owner: _owner,
      operationId: operationId,
      type: TripOperationType.continueTrip,
    );
    final trackId = operation?.legTrackId;
    if (trackId == null || operation!.tripId != trip.id) return null;
    if (!(await _requireOwnedTrack(trackId)).isTerminal) return null;
    if (operation.stage != TripOperationStage.completed) {
      throw TrackingTripException(
        code: 'trip_operation_conflict',
        message: 'The day this operation started has ended.',
        tripId: trip.id,
      );
    }
    final bundle = await _tripStore.loadTripBundleForOwner(_owner, trip.id);
    return TripContinueResult(
      trip: bundle.trip,
      leg: bundle.legs.firstWhere((leg) => leg.trackId == trackId),
      disposition: TripContinueDisposition.reusedActiveLeg,
    );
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
        status: currentStatus,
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
    final trackId = await _client._serializeCommand(() async {
      final refreshed = await _tripStore.getTripForOwner(_owner, trip.id);
      final legTrackId = refreshed?.currentLegTrackId;
      if (refreshed == null || legTrackId == null) {
        throw const TrackingTripException(
          code: 'trip_operation_conflict',
          message: 'The Trip has no current leg.',
        );
      }
      final track = await _requireOwnedTrack(legTrackId);
      if (refreshed.status == TripStatus.completed ||
          !completeTrip &&
              track.isTerminal &&
              refreshed.status == TripStatus.suspended) {
        // Done by the command before this one, such as the first of two taps.
        return track.id;
      }
      final tracker = _client._tracker;
      final recording = await askPhone(tracker.isRunning);
      final nativeTrackId = (await askPhone(tracker.runtimeState)).trackId;
      if (!track.isTerminal &&
          recording &&
          nativeTrackId != null &&
          nativeTrackId != track.id) {
        throw TrackingTripException(
          code: 'active_trip_conflict',
          message: 'Native capture belongs to a different Trip.',
          tripId: refreshed.id,
        );
      }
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
      if (operation.legTrackId != track.id) {
        // Given before, for an earlier day of the Trip.
        if (operation.stage == TripOperationStage.completed &&
            operation.legTrackId != null) {
          return operation.legTrackId!;
        }
        throw TrackingTripException(
          code: 'trip_operation_conflict',
          message: 'The operation belongs to another day of the Trip.',
          tripId: refreshed.id,
        );
      }
      if (operation.stage == TripOperationStage.completed) return track.id;
      if (!track.isTerminal) {
        _client._emitStatus(
          TrackerStatus(
            lifecycle: TrackerLifecycle.stopping,
            trackId: track.id,
            lastPointAt: track.lastPointAt,
          ),
        );
      }
      await _client._finishTripDay(
        tripStore: _tripStore,
        operation: operation,
        track: track,
        reason: reason,
        held: nativeTrackId == track.id ||
            !track.isTerminal && recording && nativeTrackId == null,
      );
      return track.id;
    });
    _prepareEnded(trackId);
    _changed(trackId);
    await _client._showTrips();
    return _finishedTrip(trip.id, trackId);
  }

  Future<TripLifecycleResult> _finishedTrip(
    String tripId,
    String trackId,
  ) async {
    final bundle = await _tripStore.loadTripBundleForOwner(_owner, tripId);
    return TripLifecycleResult(
      trip: bundle.trip,
      leg: bundle.legs.firstWhere((leg) => leg.trackId == trackId),
      status: currentStatus,
    );
  }

  /// Tells listeners that [trackId] changed.
  void _changed(
    String? trackId, [
    TrackHistoryChangeKind kind = TrackHistoryChangeKind.updated,
  ]) {
    if (_history.isClosed) return;
    _history.add(TrackHistoryEvent(kind: kind, trackId: trackId));
  }

  @override
  Future<Trip?> getTrip(String tripId) =>
      _tripStore.getTripForOwner(_owner, tripId);

  @override
  Future<TripPage> listTripPage(TripQuery query) async {
    _requireOwnerOrNone(query.owner);
    return _tripStore.listTripPage(
      TripQuery(
        owner: _owner,
        limit: query.limit,
        cursor: query.cursor,
        statuses: query.statuses,
      ),
    );
  }

  @override
  Future<TripBundle> loadTripBundle(String tripId) async {
    final bundle = await _tripStore.loadTripBundleForOwner(_owner, tripId);
    if (bundle.summary?.isPending ?? false) {
      _upkeep.want(bundle.legs.map((leg) => leg.trackId));
    }
    return bundle;
  }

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
  }) =>
      _exportTripWith(
        null,
        tripId: tripId,
        format: format,
        options: options,
        fileName: fileName,
        routePresentationOverride: routePresentationOverride,
      );

  /// Exports [tripId] with [writer], or into the export folder.
  Future<TripExportResult> _exportTripWith(
    ExportFileWriter? writer, {
    required String tripId,
    required TrackExportFormat format,
    required TrackExportOptions options,
    required String? fileName,
    required MultiDayRoutePresentation? routePresentationOverride,
  }) async {
    await _client.initialize();
    return _runningExports.run(() async {
      final bundle = await _tripStore.loadTripBundleForOwner(_owner, tripId);
      if ((bundle.summary?.isPending ?? false) || _client._routesIncomplete) {
        for (final leg in bundle.legs) {
          await _settleDetails(leg.trackId);
        }
      }
      final owner = _owner;
      final result = await TripExportService(
        repository: _client._store,
        fileWriter: writer ?? _client._exportFileWriter!,
      ).exportTrip(
        owner: owner,
        tripId: tripId,
        format: format,
        options: _client._exportOptions(options),
        fileName: fileName,
        routePresentationOverride: routePresentationOverride,
      );
      if (writer == null) await _rememberExport(owner, result.path);
      return result;
    });
  }

  /// So that the file goes with everything else of [owner]
  /// ([eraseEverything]).
  Future<void> _rememberExport(TrackingOwner owner, String path) =>
      TrackingClient._quietly(
        () async => _client._routeStorage?.rememberExportFile(owner, path),
      );

  Future<void> _forgetExport(String path) => TrackingClient._quietly(
        () async => _client._routeStorage?.forgetExportFile(path),
      );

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

    // Exported files live outside the Trip's relational cascade, so remove
    // them before the irreversible DB delete.
    final managedExports = _exporter;
    if (_client._store is ManagedExportRepository) {
      for (final leg in bundle.legs) {
        final exports = await managedExports.listManagedExports(leg.trackId);
        for (final export in exports.where(
          (item) => item.state == ManagedExportState.committed.name,
        )) {
          await managedExports.deleteManagedExport(export.id);
        }
      }
    }
    await _tripStore.deleteTripForOwner(_owner, tripId);
    _changed(null, TrackHistoryChangeKind.deleted);
    await _client._showTrips();
    await _client._clearNativeTrackData(
      bundle.legs.map((leg) => leg.trackId),
    );
  }

  /// The V2 exporter bound to the current owner.
  TrackExportServiceV2 get _exporter {
    final owner = _owner;
    return TrackExportServiceV2(
      repository: _client._store,
      owner: owner,
      directoryName: _client.configuration.exportDirectoryName,
      includeInBackup: _client.configuration.includeRoutesInBackup,
      isOwnerScopeCurrent: () => !_disposed && _sameOwner(owner, _owner),
    );
  }

  @override
  Future<TrackExportOperation> exportTrackV2(TrackExportRequest request) async {
    await _client.initialize();
    await _client._pointTail;
    final running = await _runningExports.begin();
    try {
      if (await _ownedTrack(request.trackId) != null) {
        await _settleDetails(request.trackId);
      }
      final operation = await _exporter.exportTrackV2(
        TrackExportRequest(
          trackId: request.trackId,
          format: request.format,
          fileName: request.fileName,
          options: _client._exportOptions(request.options),
        ),
      );
      running.cancel = operation.cancel;
      unawaited(
        operation.result.then(
          (_) => running.end(),
          onError: (Object _) => running.end(),
        ),
      );
      return operation;
    } on Object {
      running.end();
      rethrow;
    }
  }

  @override
  Future<PreparedTrackShareFile> prepareExportForSharing(
    TrackExportResultV2 result,
  ) async {
    await _client.initialize();
    return _runningExports.run(() => _exporter.prepareExportForSharing(result));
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

  TrackingPrivacyService get _privacy => _privacyFor();

  /// The privacy actions. [stopped] hears that the phone accepted to stop.
  /// The fixes of [keeping] are kept, so its last ones are stored before the
  /// phone's journal is cleared. When they cannot be stored now, the action
  /// fails and the journal keeps them.
  TrackingPrivacyService _privacyFor({
    void Function()? stopped,
    Track? keeping,
  }) =>
      TrackingPrivacyService(
        repository: _client._store,
        tracker: _client._tracker,
        owner: _owner,
        managedExports:
            _client._store is ManagedExportRepository ? _exporter : null,
        onCaptureStopped: () async {
          stopped?.call();
          // Not before the phone has stopped: until then it journals fixes
          // of the route, also after what it held was cleared.
          await _client._waitUntilNativeStopped();
          await _client._pointTail;
          if (keeping == null) return;
          _client._journalBehind = true;
          await _client._storeRest(keeping.id);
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
      (stopped) => _privacyFor(stopped: stopped, keeping: track)
          .abortCurrentTrack(request),
    );
    _changed(track?.id);
    await _client._showTrips();
    return report;
  }

  @override
  Future<TrackDeletionReport> deleteRecordedTrack(
    DeleteTrackRequest request,
  ) async {
    await _client.initialize();
    final report = await _client._endCaptureWith(
      null,
      (_) => _privacy.deleteRecordedTrack(request),
    );
    _changed(request.trackId, TrackHistoryChangeKind.deleted);
    await _client._showTrips();
    return report;
  }

  @override
  Future<TrackErasureReport> eraseTrackEverywhere(
    EraseTrackRequest request,
  ) async {
    await _client.initialize();
    final report = await _runningExports.without((_) async {
      final report = await _client._endCaptureWith(
        request.confirmed ? await _ownedTrack(request.trackId) : null,
        (stopped) =>
            _privacyFor(stopped: stopped).eraseTrackEverywhere(request),
      );
      await TrackingClient._quietly(_exporter.deleteUnfinished);
      return report;
    });
    _changed(request.trackId, TrackHistoryChangeKind.deleted);
    await _client._showTrips();
    return report;
  }

  RouteStorageService get _routeStorage => RouteStorageService(
        repository: _client._store,
        tracker: _client._tracker,
        owner: _owner,
        managedExports:
            _client._store is ManagedExportRepository ? _exporter : null,
        exportWriter: _client._exportFileWriter,
        deleteUnfinishedExports: _exporter.deleteUnfinished,
      );

  @override
  Future<RouteStorageUse> storageUse() async {
    await _client.initialize();
    final bytes = await _routeStorage.store.storageBytes();
    final tracker = _client._tracker as Object;
    int? free;
    int? exports;
    if (tracker is StorageReportAdapter) {
      await TrackingClient._quietly(() async {
        final report = await askPhone(
          () => tracker.storageReport(
            exportDirectoryName: _client.configuration.exportDirectoryName,
          ),
        );
        free = report.freeBytes;
        exports = report.exportBytes;
      });
    }
    return RouteStorageUse(
      databaseBytes: bytes.database,
      damagedCopyBytes: bytes.damagedCopy,
      exportBytes: exports,
      freeBytes: free,
    );
  }

  @override
  Future<RouteCleanup> previewRoutesBefore(DateTime date) async {
    await _client.initialize();
    return RouteCleanup(
      before: date,
      deleted: false,
      items: await _routeStorage.store.cleanupItems(
        _owner,
        uploads: _client._uploader != null,
        before: date,
      ),
    );
  }

  @override
  Future<RouteCleanup> deleteRoutesBefore(
    DateTime date, {
    bool confirmed = false,
  }) async {
    RouteStorageService.requireConfirmed(confirmed);
    final preview = await previewRoutesBefore(date);
    final storage = _routeStorage;
    final gone = <RouteCleanupItem>[];
    final kept = <RouteCleanupItem>[...preview.kept];
    try {
      for (final item in preview.routes) {
        // One at a time, so that a Pause in between does not wait long.
        final result =
            await _client._serializeCommand(() => storage.delete(item));
        (result.keptBecause == null ? gone : kept).add(result);
      }
    } finally {
      if (gone.isNotEmpty) {
        await TrackingClient._quietly(
          () => storage.clearNativeData(gone.expand((item) => item.trackIds)),
        );
        _changed(null, TrackHistoryChangeKind.deleted);
        await _client._showTrips();
      }
    }
    return RouteCleanup(
      before: date,
      deleted: true,
      items: <RouteCleanupItem>[...gone, ...kept],
    );
  }

  @override
  Future<TrackErasureReport> eraseEverything({bool confirmed = false}) async {
    RouteStorageService.requireConfirmed(confirmed);
    await _client.initialize();
    final storage = _routeStorage;
    final owner = _owner;
    storage.store;
    // Routes that still come back from a damaged database are erased too, and
    // those of other people have to be out of it first.
    if (_client._repository case final SummaryUpkeepRepository upkeep) {
      await upkeep.routesRestored;
    }
    final open = await _client._ownerStore.findActiveTrackForOwner(owner) ??
        await _client._ownerStore.findLatestPausedTrackForOwner(owner);
    if (open != null) {
      await _client._endCaptureWith(
        open,
        (stopped) => _privacyFor(stopped: stopped).abortCurrentTrack(
          const AbortTrackRequest(reason: 'erased_by_host'),
        ),
      );
    }
    unawaited(_upkeep.stop());
    try {
      return await _runningExports.without(
        (allEnded) => _client._serializeCommand(() async {
          final report = await storage.eraseEverything(exportsEnded: allEnded);
          _client._bindOwner(owner);
          // Fixes nobody has a route for any more.
          await TrackingClient._quietly(_client._storeLateFixes);
          await _client._showResting();
          return report;
        }),
      );
    } finally {
      _upkeep = _upkeepFor(_owner)..catchUp();
      _changed(null, TrackHistoryChangeKind.deleted);
      await _client._showTrips();
    }
  }

  @override
  Future<TrackStartResult> startNewTrack(TrackStartRequest request) async {
    final result = await _client.startNewTrack(_own(request));
    _changed(result.trackId, TrackHistoryChangeKind.created);
    return result;
  }

  /// [request] for the account this controller was opened for.
  TrackStartRequest _own(TrackStartRequest request) {
    _requireOwnerOrNone(request.owner);
    return TrackStartRequest(
      owner: _owner,
      routeId: request.routeId,
      requestedTrackId: request.requestedTrackId,
      config: request.config,
    );
  }

  @override
  Future<TrackStartResult> startOrRecoverTrack(
      TrackStartRequest request) async {
    final result = await _client.startOrRecoverTrack(_own(request));
    _changed(
        result.trackId,
        result.created
            ? TrackHistoryChangeKind.created
            : TrackHistoryChangeKind.updated);
    return result;
  }

  @override
  Future<TrackStartResult> resumeCurrentTrack() async {
    final result = await _client.resumeCurrentTrack(owner: _owner);
    _changed(result.trackId);
    return result;
  }

  @override
  Future<TrackLifecycleResult> pauseCurrentTrack({
    String reason = 'user_paused',
  }) async {
    final track = await _currentOwnedTrack();
    await pauseTrack(trackId: track.id, reason: reason);
    return _lifecycleResult(track.id);
  }

  @override
  Future<TrackLifecycleResult> completeCurrentTrack({
    String reason = 'user_completed',
  }) async {
    final track = await _currentOwnedTrack();
    await completeTrack(trackId: track.id, reason: reason);
    return _lifecycleResult(track.id);
  }

  Future<TrackLifecycleResult> _lifecycleResult(String trackId) async =>
      TrackLifecycleResult(
        track: (await _client.getTrack(trackId))!,
        status: currentStatus,
      );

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
    _changed(track.id);
  }

  @override
  Future<void> resumeTrack(String trackId) async {
    await _requireOwnedTrack(trackId);
    await _client.resumeTrack(trackId);
    _changed(trackId);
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
    _prepareEnded(track.id);
    _changed(track.id);
  }

  @override
  Future<TrackExportResult> exportTrack({
    required String trackId,
    required TrackExportFormat format,
    TrackExportOptions options = const TrackExportOptions(),
    String? fileName,
  }) =>
      _exportTrackWith(
        null,
        trackId: trackId,
        format: format,
        options: options,
        fileName: fileName,
      );

  @override
  Future<PreparedTrackShareFile> prepareTrackForSharing({
    required String trackId,
    required TrackExportFormat format,
    TrackExportOptions options = const TrackExportOptions(),
    String? fileName,
  }) =>
      _shareCopy((writer) async {
        final result = await _exportTrackWith(
          writer,
          trackId: trackId,
          format: format,
          options: options,
          fileName: fileName,
        );
        return (result.path, result.mimeType);
      });

  @override
  Future<PreparedTrackShareFile> prepareTripForSharing({
    required String tripId,
    required TrackExportFormat format,
    TrackExportOptions options = const TrackExportOptions(),
    String? fileName,
    MultiDayRoutePresentation? routePresentationOverride,
  }) =>
      _shareCopy((writer) async {
        final result = await _exportTripWith(
          writer,
          tripId: tripId,
          format: format,
          options: options,
          fileName: fileName,
          routePresentationOverride: routePresentationOverride,
        );
        return (result.path, result.mimeType);
      });

  /// The file [export] writes into the cache, for the owner who asked.
  Future<PreparedTrackShareFile> _shareCopy(
    Future<(String path, String mimeType)> Function(ExportFileWriter writer)
        export,
  ) async {
    final owner = _owner;
    final folder = await const ShareFolder(getTemporaryDirectory).open();
    final (path, mimeType) = await export(FileSystemExportWriter(folder.path));
    final copy = ShareFile(
      file: File(path),
      allowedRoot: folder.path,
      mimeType: mimeType,
      displayName: path_util.basename(path),
    );
    if (_disposed || !_sameOwner(owner, _owner)) {
      await copy.delete();
      throw const TrackingOwnershipException(
        code: 'owner_scope_changed',
        message: 'The owner scope changed during share preparation.',
      );
    }
    return copy;
  }

  @override
  Future<void> deleteExport(TrackExportResult result) async {
    await _requireNotForeign(result.trackId);
    await _client.deleteExport(result);
    await _forgetExport(result.path);
  }

  @override
  Future<void> deleteTripExport(TripExportResult result) async {
    // The first day of a Trip has the Trip's id.
    await _requireNotForeign(result.tripId);
    await _client._exportFileWriter!.delete(result.path);
    await _forgetExport(result.path);
  }

  /// Refuses a route of another account. One that is gone is fine: its files
  /// can still be cleared away.
  Future<void> _requireNotForeign(String trackId) async {
    await _client.initialize();
    final track = await _client._store.getTrack(trackId);
    if (track != null && !_owner.owns(track)) await _requireOwnedTrack(trackId);
  }

  /// Exports [trackId] with [writer], or into the export folder.
  Future<TrackExportResult> _exportTrackWith(
    ExportFileWriter? writer, {
    required String trackId,
    required TrackExportFormat format,
    required TrackExportOptions options,
    required String? fileName,
  }) async {
    await _client.initialize();
    return _runningExports.run(() async {
      await _requireOwnedTrack(trackId);
      await _settleDetails(trackId);
      // Derived coordinates are owner-scoped: load them here, then write them
      // with the same writer as a raw export.
      final derived = options.geometry is DerivedTrackGeometry
          ? await loadTrackGeometry(trackId, geometry: options.geometry)
          : null;
      final owner = _owner;
      final result = await _client._exportTrack(
        trackId: trackId,
        format: format,
        options: options,
        fileName: fileName,
        bundle: derived,
        writer: writer,
      );
      if (writer == null) await _rememberExport(owner, result.path);
      return result;
    });
  }

  @override
  Future<void> deleteTrack(String trackId) async {
    await _requireOwnedTrack(trackId);
    await _client.deleteTrack(trackId);
    _changed(trackId, TrackHistoryChangeKind.deleted);
    await _client._showTrips();
  }

  @override
  Future<TrackBundle> loadTrackBundle(String trackId) async {
    await _requireOwnedTrack(trackId);
    final bundle = await _client.loadTrackBundle(trackId);
    _prepareIfPending(bundle.summary);
    return bundle;
  }

  @override
  Future<List<TrackStop>> listTrackStops(String trackId) async {
    await _requireOwnedTrack(trackId);
    await _client.initialize();
    final store = _client._store;
    if (store is! TrackStopRepository) return const <TrackStop>[];
    if (store is RouteSummaryRepository) {
      _prepareIfPending(
        await (store as RouteSummaryRepository).routeSummary(trackId),
      );
    }
    return (store as TrackStopRepository).listTrackStops(trackId);
  }

  RouteDetailService get _details => RouteDetailService(_client._store);

  void _prepareIfPending(RouteSummary? summary) {
    if (summary != null && summary.isPending) {
      _upkeep.want(<String>[summary.trackId]);
    }
  }

  /// Makes the details of [trackId] final before they are written to a file.
  /// The export goes on with what is stored when that fails, but not without
  /// fixes that are still in a damaged database.
  Future<void> _settleDetails(String trackId) async {
    await TrackingClient._quietly(() => _details.ensureDetails(trackId));
    await _client._requireAllFixes(trackId);
  }

  final RunningExports _runningExports = RunningExports();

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
    final summary = await _summaryStore().routeSummary(trackId);
    if (summary == null) {
      throw const TrackingOwnershipException(
        code: 'track_not_found_in_owner_scope',
        message: 'The route is not available in the current owner scope.',
      );
    }
    _prepareIfPending(summary);
    return summary;
  }

  @override
  Future<TripSummary> tripSummary(String tripId) async {
    final bundle = await loadTripBundle(tripId);
    final summary = bundle.summary ?? await _summaryStore().tripSummary(tripId);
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
    _upkeep.want(read.prepare, cleanedView: true, first: true);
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
    _upkeep.want(read.prepare, cleanedView: true, first: true);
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

  /// Brings [trackId]'s cleaned view up to date, when it can have one.
  Future<void> _bringCleanedViewUpToDate(String trackId) async {
    final track = await _ownedTrack(trackId);
    if (track == null ||
        _disposed ||
        track.acceptedPointCount == 0 ||
        _client._store is! DerivedGeometryRepository ||
        _client._store is! StreamingTrackRepository) {
      return;
    }
    await _cleanedGeometry(trackId);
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
      _client._supportReport(owner: _owner);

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

  /// A request made without an owner carries [TrackingOwner.local] and means
  /// the account this controller was opened for. Another account is refused.
  void _requireOwnerOrNone(TrackingOwner candidate) {
    if (_sameOwner(candidate, TrackingOwner.local)) return;
    _requireOwner(candidate);
  }

  void _requireOwner(TrackingOwner candidate) {
    if (_sameOwner(candidate, _owner)) return;
    throw const TrackingOwnershipException(
      code: 'owner_scope_conflict',
      message: 'The request names another owner than the one the package was '
          'opened for. Leave the owner out, or call switchOwner first.',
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
    final stopped = _upkeep.stop();
    await _client._close(settled: () => stopped);
    await _sessionSubscription.cancel();
    await _history.close();
    if (!_sessions.isClosed) await _sessions.close();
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
      {required String segmentId, required Duration lookBack});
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
    required Duration lookBack,
  }) =>
      (store as DecisionTailRepository)
          .decisionTail(trackId, segmentId: segmentId, lookBack: lookBack);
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
    required Duration lookBack,
  }) =>
      session.decisionTail(trackId, segmentId: segmentId, lookBack: lookBack);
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
