import 'dart:async';

import 'package:flutter_background_location_tracker/flutter_background_location_tracker.dart';

/// What one phone keeps while Flutter engines and app processes come and go:
/// the durable native session, its command lease and its location journal.
///
/// The lease follows `test/fixtures/cross_language/command_lease_v1.json`,
/// the contract Kotlin and Swift replay too, so a client flow the phone would
/// refuse fails here as well.
final class FakeNativeDevice {
  String? trackId;
  String state = 'idle';
  String? sessionControlToken;
  int commandRevision = 0;
  String? lastCommandId;
  bool capturing = false;
  bool locationAllowed = true;
  final List<LocationSample> journal = <LocationSample>[];
  PendingNativeUserAction? userAction;
  DateTime? damagedJournalSetAsideAt;

  ({String engine, String trackId, String token, String leaseToken})? _lease;
  String? _pendingCommandId;
  bool _pendingReplayed = false;
  var _leases = 0;
  LeasedFakeTracker? _engine;

  bool get hasLease => _lease != null;

  static Never _reject(String code) => throw TrackingNativeException(
        code: code,
        message: 'The native command lease refused this command.',
      );

  String acquire(String engine, String track, String token) {
    if (track.isEmpty || token.isEmpty) _reject('native_command_lease_invalid');
    final replaceable = state == 'failed' && !capturing;
    if (state != 'idle' && !(replaceable && trackId != track)) {
      if (trackId != null && trackId != track) {
        _reject('native_command_lease_conflict');
      }
      if (sessionControlToken != null && sessionControlToken != token) {
        _reject('native_command_lease_conflict');
      }
    }
    final current = _lease;
    if (current != null) {
      if (current.engine != engine ||
          current.trackId != track ||
          current.token != token) {
        _reject('native_command_lease_conflict');
      }
      return current.leaseToken;
    }
    if (sessionControlToken != token) {
      commandRevision = 0;
      lastCommandId = null;
    }
    sessionControlToken = token;
    final leaseToken = 'lease-${_leases++}';
    _lease =
        (engine: engine, trackId: track, token: token, leaseToken: leaseToken);
    return leaseToken;
  }

  /// Reserves a command; true when it was already applied.
  bool begin({
    required String engine,
    required String? leaseToken,
    required String track,
    required String token,
    required String commandId,
    required int expectedRevision,
  }) {
    final current = _lease;
    if (current == null ||
        current.engine != engine ||
        current.leaseToken != leaseToken ||
        current.trackId != track ||
        current.token != token) {
      _reject('native_command_lease_conflict');
    }
    if (lastCommandId == commandId) return _pendingReplayed = true;
    if (expectedRevision != commandRevision) {
      _reject('native_command_revision_conflict');
    }
    if (_pendingCommandId != null) _reject('native_command_in_progress');
    _pendingCommandId = commandId;
    return _pendingReplayed = false;
  }

  int complete() {
    if (_pendingReplayed) return commandRevision;
    lastCommandId = _pendingCommandId;
    _pendingCommandId = null;
    return commandRevision += 1;
  }

  void fail() => _pendingCommandId = null;

  String? leaseTokenOf(String engine) =>
      _lease?.engine == engine ? _lease!.leaseToken : null;

  void release(String engine, String? leaseToken) {
    final current = _lease;
    if (current == null || current.engine != engine) return;
    if (leaseToken != null && leaseToken != current.leaseToken) return;
    _lease = null;
    _pendingCommandId = null;
  }

  /// The user taps Stop or Pause in the Android notification.
  void tapNotification(NativeUserActionType action) {
    final track = trackId!;
    userAction = PendingNativeUserAction(
      actionId: 'action-${action.name}-$track',
      trackId: track,
      action: action,
      timestamp: DateTime.utc(2026, 7, 20, 9),
      reason: action == NativeUserActionType.stop
          ? 'notification_stopped'
          : 'notification_paused',
    );
    capturing = false;
    if (action == NativeUserActionType.stop) {
      state = 'idle';
      trackId = null;
    } else {
      state = 'paused';
    }
    _engine?._emitState(track);
  }

  /// The app process dies: capture and the lease end, durable state stays.
  void killProcess() {
    capturing = false;
    _lease = null;
    _pendingCommandId = null;
    _engine = null;
  }
}

/// A tracker adapter with the phone's own lease and session rules.
///
/// One instance is one Flutter engine; build another on the same [device] to
/// reopen the app.
final class LeasedFakeTracker
    implements
        TrackerAdapter,
        CommandLeaseTrackerAdapter,
        NativeUserActionAdapter,
        StagedPermissionAdapter,
        TrackScopedNativeDataAdapter,
        RouteBackupAdapter,
        NativeJournalDiagnosticsAdapter {
  LeasedFakeTracker(this.device) : engineId = 'engine-${_engines++}' {
    device._engine = this;
  }

  static var _engines = 0;
  final FakeNativeDevice device;
  final String engineId;
  final List<String> commands = <String>[];

  /// Thrown once by the named native call (`pause`, `stop`, `clear`, ...).
  final Map<String, Object> failures = <String, Object>{};
  TrackingPermissionState permissionState = const TrackingPermissionState(
    platform: 'test',
    location: LocationPermissionLevel.always,
    locationServiceEnabled: true,
    preciseLocation: true,
    activityRecognitionGranted: true,
    notificationGranted: true,
  );

  final StreamController<LocationSample> _locations =
      StreamController<LocationSample>.broadcast();
  final StreamController<ActivitySnapshot> _activities =
      StreamController<ActivitySnapshot>.broadcast();
  final StreamController<TrackerStatus> _statuses =
      StreamController<TrackerStatus>.broadcast();
  NativeCommandLease? _lease;
  var _commandIds = 0;

  /// Journals [sample], then delivers it, as both native trackers do.
  void deliver(LocationSample sample) {
    device.journal.add(sample);
    _locations.add(sample);
  }

  /// The route database calls, as `prepare` or `apply` with their arguments.
  final List<String> backupCalls = <String>[];

  /// Where the phone keeps the database, when not at its usual place.
  String? routeDatabase;

  @override
  Future<String> prepareRouteDatabase({
    required String path,
    required bool includeInBackup,
  }) async {
    final failure = failures.remove('prepareRouteDatabase');
    if (failure != null) throw failure;
    backupCalls.add('prepare $includeInBackup');
    return routeDatabase ?? path;
  }

  @override
  Future<void> applyRouteDatabaseBackup({
    required String path,
    required bool includeInBackup,
  }) async {
    final failure = failures.remove('applyRouteDatabaseBackup');
    if (failure != null) throw failure;
    backupCalls.add('apply $includeInBackup $path');
  }

  @override
  Future<Map<String, Object?>> nativeJournalDiagnostic({
    bool performMaintenance = false,
  }) async =>
      <String, Object?>{
        'healthy': true,
        'opened': true,
        'integrityCheck': 'ok',
        'damagedJournalSetAsideAt':
            device.damagedJournalSetAsideAt?.millisecondsSinceEpoch,
        'stats': <String, Object?>{'pendingRows': device.journal.length},
      };

  TrackerStatus _status([String? track]) => TrackerStatus(
        lifecycle: switch (device.state) {
          'tracking' => TrackerLifecycle.tracking,
          'paused' => TrackerLifecycle.paused,
          'interrupted' => TrackerLifecycle.interrupted,
          'failed' => TrackerLifecycle.failed,
          _ => TrackerLifecycle.idle,
        },
        trackId: track ?? device.trackId,
      );

  void _emitState([String? track]) {
    if (!_statuses.isClosed) _statuses.add(_status(track));
  }

  Future<void> _command(
    String name,
    String trackId,
    void Function() apply,
  ) async {
    final lease = _lease;
    if (lease == null) {
      // The legacy path is refused while any engine holds a lease.
      if (device.hasLease) {
        FakeNativeDevice._reject('native_command_lease_conflict');
      }
    } else {
      if (lease.trackId != trackId) {
        FakeNativeDevice._reject('native_command_session_mismatch');
      }
      device.begin(
        engine: engineId,
        leaseToken: lease.engineLeaseToken,
        track: trackId,
        token: lease.sessionControlToken,
        commandId: '$engineId-${_commandIds++}',
        expectedRevision: device.commandRevision,
      );
    }
    final failure = failures.remove(name);
    if (failure != null) {
      device.fail();
      throw failure;
    }
    try {
      apply();
    } on Object {
      device.fail();
      rethrow;
    }
    commands.add('$name:$trackId');
    if (lease != null) device.complete();
    // Both phones forget the route before they report idle.
    _emitState();
  }

  /// A native status that still names [trackId], arriving after Dart moved on.
  void emitLateStatus(TrackerLifecycle lifecycle, String trackId) =>
      _statuses.add(TrackerStatus(lifecycle: lifecycle, trackId: trackId));

  void _begin(String trackId) {
    if (!device.locationAllowed) {
      FakeNativeDevice._reject('location_permission_denied');
    }
    if (device.trackId != null &&
        device.trackId != trackId &&
        device.capturing) {
      FakeNativeDevice._reject('tracking_already_active');
    }
    device
      ..trackId = trackId
      ..state = 'tracking'
      ..capturing = true;
  }

  @override
  Future<NativeCommandLease> acquireCommandLease({
    required String trackId,
    required String sessionControlToken,
  }) async =>
      _lease = NativeCommandLease(
        trackId: trackId,
        sessionControlToken: sessionControlToken,
        supported: true,
        engineLeaseToken:
            device.acquire(engineId, trackId, sessionControlToken),
        commandRevision: device.commandRevision,
      );

  @override
  Future<void> releaseCommandLease({required String trackId}) async {
    final lease = _lease;
    if (lease == null || lease.trackId != trackId) return;
    _lease = null;
    device.release(engineId, lease.engineLeaseToken);
  }

  @override
  Future<void> start({
    required String trackId,
    required TrackingConfig config,
  }) =>
      _command('start', trackId, () => _begin(trackId));

  @override
  Future<void> resume({
    required String trackId,
    required TrackingConfig config,
  }) =>
      _command('resume', trackId, () => _begin(trackId));

  @override
  Future<void> pause({required String trackId}) =>
      _command('pause', trackId, () {
        if (device.trackId != trackId) {
          FakeNativeDevice._reject('track_mismatch');
        }
        device
          ..state = 'paused'
          ..capturing = false;
      });

  @override
  Future<void> stop({required String trackId, required String reason}) =>
      _command('stop', trackId, () {
        final current = device.trackId;
        if (current != null && current != trackId) {
          FakeNativeDevice._reject('track_mismatch');
        }
        device
          ..state = 'idle'
          ..trackId = null
          ..capturing = false;
      });

  @override
  Future<void> updateConfig({
    required String trackId,
    required TrackingConfig config,
  }) =>
      _command('updateConfig', trackId, () {});

  @override
  Future<bool> isRunning() async => device.capturing;

  @override
  Future<TrackerStatus> runtimeState() async => _status();

  @override
  Future<PendingNativeUserAction?> pendingUserAction() async =>
      device.userAction;

  @override
  Future<void> acknowledgePendingUserAction(String actionId) async {
    if (device.userAction?.actionId == actionId) device.userAction = null;
  }

  @override
  Future<List<LocationSample>> pendingLocations() async =>
      List<LocationSample>.of(device.journal);

  @override
  Future<void> acknowledgeLocations(Iterable<String> eventIds) async {
    final ids = eventIds.toSet();
    device.journal.removeWhere((sample) => ids.contains(sample.eventId));
  }

  @override
  Future<int> clearNativeTrackData(String trackId) async {
    final failure = failures.remove('clear');
    if (failure != null) throw failure;
    final before = device.journal.length;
    device.journal.removeWhere((sample) => sample.trackId == trackId);
    return before - device.journal.length;
  }

  @override
  Future<TrackingPermissionState> permissions({bool request = false}) async =>
      permissionState;

  @override
  Future<TrackingPermissionState> requestPermissionStep({
    required TrackingReadinessAction action,
    required int expectedReadinessRevision,
  }) async =>
      permissionState;

  @override
  Future<TrackingCapabilityReport> capabilities() async =>
      const TrackingCapabilityReport(
        platform: 'test',
        backgroundTracking: true,
        activityRecognition: true,
        mockDetection: true,
        pauseResume: true,
        adaptiveSampling: true,
        terminatedRecovery: true,
      );

  @override
  Stream<LocationSample> get locationStream => _locations.stream;
  @override
  Stream<ActivitySnapshot> get activityStream => _activities.stream;
  @override
  Stream<TrackerStatus> get statusStream => _statuses.stream;
  @override
  Future<void> initialize() async {}
  @override
  Future<LocationSample?> lastLocation() async => device.journal.lastOrNull;
  @override
  Future<bool> openAppSettings() async => true;

  @override
  Future<void> dispose() async {
    final lease = _lease;
    if (lease != null) await releaseCommandLease(trackId: lease.trackId);
    await _locations.close();
    await _activities.close();
    await _statuses.close();
  }
}
