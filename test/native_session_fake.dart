import 'dart:async';
import 'dart:io';

import 'package:flutter_background_location_tracker/flutter_background_location_tracker.dart';

/// The text of every injected error. A real one may quote a position, an
/// account or a server, so it must never be stored, shown or reported.
const privateErrorText =
    'PRIVATE user-1 at 27.71,85.32 https://server.example/routes';

/// What a call to the phone does instead of working.
enum NativeFault {
  /// The phone refuses, and nothing happened.
  refused,

  /// It happened, but the phone answers with an error.
  failedAfterwards,

  /// Nothing happens, and no answer ever comes.
  unanswered,

  /// It happened, but the answer never comes.
  answerLost,

  /// The app process dies before the call reaches the phone.
  killedBefore,

  /// It happened, then the app process dies.
  killedAfterwards,
}

/// What a phone reports for one native situation: Kotlin's `NativeStatus.of`,
/// replayed against the same `native_status_v1.json`.
({String actualState, TrackerLifecycle lifecycle, bool isTracking})
    nativeStatusOf({
  required bool captureAlive,
  required bool waitingForAccess,
  required bool serviceAlive,
  required bool trackingEnabled,
  required bool isPaused,
  required bool hasTrackId,
  required String state,
  required bool startFresh,
}) {
  final startRequested = state == 'starting' && startFresh;
  final actualState = switch (null) {
    _ when captureAlive => 'live',
    _ when isPaused => 'paused',
    _ when state == 'failed' => 'failed',
    _ when !trackingEnabled || !hasTrackId => 'stopped',
    _ when state == 'interrupted' => 'interrupted',
    _ when serviceAlive && waitingForAccess => 'waiting',
    _ when serviceAlive || startRequested => 'starting',
    _ => 'interrupted',
  };
  return (
    actualState: actualState,
    lifecycle: switch (actualState) {
      'live' || 'waiting' => TrackerLifecycle.tracking,
      'stopped' => TrackerLifecycle.idle,
      _ => TrackerLifecycle.values.byName(actualState),
    },
    isTracking: switch (actualState) {
      'live' || 'waiting' => true,
      'starting' => startRequested,
      _ => false,
    },
  );
}

/// What one phone keeps while Flutter engines and app processes come and go:
/// the durable native session, its command lease and its location journal.
///
/// The lease follows `test/fixtures/cross_language/command_lease_v1.json`,
/// which Kotlin and Swift replay too, and the status `native_status_v1.json`,
/// which Kotlin replays, so a client flow the phone would refuse fails here as
/// well.
final class FakeNativeDevice {
  // Kept when the process dies.
  String? trackId;
  String state = 'idle';
  String? sessionControlToken;
  int commandRevision = 0;
  String? lastCommandId;
  final List<LocationSample> journal = <LocationSample>[];

  /// Fixes ever journaled, per route and capture generation.
  final Map<String, Map<String, int>> journaledFixes =
      <String, Map<String, int>>{};
  PendingNativeUserAction? userAction;
  DateTime? damagedJournalSetAsideAt;
  int unreadableRows = 0;
  StepFinal? stepFinal;

  /// What the phone has free, and what the exports take up; null when it does
  /// not say.
  int? freeBytes = 20 << 30;
  int? exportBytes = 0;

  /// The settings the phone records with, as it keeps them.
  TrackingConfig? config;

  // Gone when the process dies.
  bool capturing = false;

  /// The service still runs without capturing: waiting for access, or closing.
  bool serviceAlive = false;
  bool startFresh = false;

  /// Why capture cannot record, one of [CaptureBlocker]'s codes.
  String? blocker;
  DateTime? blockedSince;
  String? generation;

  /// Steps of the running generation, null without a step counter.
  int? steps;
  SamplingProfile profile = SamplingProfile.moving;
  bool locationAllowed = true;

  ({String engine, String trackId, String token, String leaseToken})? _lease;
  String? _pendingCommandId;
  bool _pendingReplayed = false;
  var _leases = 0;
  var _generations = 0;
  var _fixes = 0;
  LeasedFakeTracker? _engine;

  /// Runs when the app process dies.
  void Function()? onKilled;

  bool get hasLease => _lease != null;

  bool get _waits =>
      blocker != null && blocker != CaptureBlocker.batterySaverStopsLocation;

  /// What `getState` answers and what the status stream sends.
  TrackerStatus status() {
    final answer = nativeStatusOf(
      captureAlive: capturing,
      waitingForAccess: _waits,
      serviceAlive: serviceAlive,
      trackingEnabled: const <String>{
        'starting',
        'tracking',
        'stationary',
        'interrupted',
      }.contains(state),
      isPaused: state == 'paused',
      hasTrackId: trackId != null,
      state: state,
      startFresh: startFresh,
    );
    final recording = answer.lifecycle == TrackerLifecycle.tracking;
    return TrackerStatus(
      lifecycle: answer.lifecycle,
      trackId: trackId,
      samplingProfile: profile,
      captureGenerationId: capturing ? generation : null,
      stepCount: capturing ? steps : null,
      stepFinal: stepFinal,
      captureBlocker: recording ? blocker : null,
      captureBlockedSince: recording ? blockedSince : null,
    );
  }

  bool get isTracking => nativeStatusOf(
        captureAlive: capturing,
        waitingForAccess: _waits,
        serviceAlive: serviceAlive,
        trackingEnabled: const <String>{
          'starting',
          'tracking',
          'stationary',
          'interrupted',
        }.contains(state),
        isPaused: state == 'paused',
        hasTrackId: trackId != null,
        state: state,
        startFresh: startFresh,
      ).isTracking;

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
    // Its lease was released while it ran.
    if (_pendingCommandId == null) _reject('native_command_invalid');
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

  /// Capture begins, in a new generation, or waits for a [blocker].
  void beginCapture() {
    state = 'tracking';
    startFresh = false;
    serviceAlive = true;
    capturing = !_waits;
    if (!capturing) return;
    generation = 'generation-${++_generations}';
    if (steps != null) steps = 0;
  }

  /// Capture ends and the final step count of its generation is kept, with
  /// the route it belongs to, until the next generation ends.
  void endCapture() {
    final ended = generation;
    final count = steps;
    if (capturing && ended != null && count != null) {
      stepFinal = StepFinal(
        captureGenerationId: ended,
        stepCount: count,
        trackId: trackId,
      );
    }
    capturing = false;
    serviceAlive = false;
    startFresh = false;
    generation = null;
  }

  /// Journals and delivers a fix of the running capture, stamped as both
  /// phones stamp it.
  LocationSample recordFix(
    DateTime capturedAt, {
    double latitude = 27.7,
    double longitude = 85.3,
    double accuracy = 5,
    double? speed,
  }) {
    if (!capturing) throw StateError('The phone records nothing.');
    final sample = LocationSample(
      latitude: latitude,
      longitude: longitude,
      horizontalAccuracy: accuracy,
      speed: speed,
      capturedAt: capturedAt,
      nativeReceivedAt: capturedAt,
      eventId: 'fix-${++_fixes}',
      trackId: trackId,
      captureGenerationId: generation,
      stepCount: steps,
    );
    journalFix(sample);
    final engine = _engine;
    if (engine != null && !engine._locations.isClosed) {
      engine._locations.add(sample);
    }
    return sample;
  }

  /// Writes [sample] to the journal and counts it, in one transaction.
  void journalFix(LocationSample sample) {
    journal.add(sample);
    final track = sample.trackId;
    final generation = sample.captureGenerationId;
    if (track == null || generation == null) return;
    final counts = journaledFixes.putIfAbsent(track, () => <String, int>{});
    counts[generation] = (counts[generation] ?? 0) + 1;
  }

  /// Something keeps the phone from recording, or no longer does.
  void setBlocker(String? code, {DateTime? since}) {
    blocker = code;
    blockedSince = code == null ? null : since;
    if (state == 'tracking') {
      if (_waits && capturing) {
        endCapture();
        serviceAlive = true;
      } else if (!_waits && !capturing && serviceAlive) {
        beginCapture();
      }
    }
    _engine?._emitState();
  }

  /// Recording ends by itself, as after an error the phone cannot recover
  /// from. Its service closes a moment later.
  void interrupt({String as = 'interrupted'}) {
    endCapture();
    state = as;
    serviceAlive = true;
    _engine?._emitState();
  }

  /// The user taps Stop or Pause in the Android notification, [at] this time.
  void tapNotification(NativeUserActionType action, {DateTime? at}) {
    final track = trackId!;
    userAction = PendingNativeUserAction(
      actionId: 'action-${action.name}-$track',
      trackId: track,
      action: action,
      timestamp: at ?? DateTime.utc(2026, 7, 20, 9),
      reason: action == NativeUserActionType.stop
          ? 'notification_stopped'
          : 'notification_paused',
    );
    endCapture();
    if (action == NativeUserActionType.stop) {
      state = 'idle';
      trackId = null;
    } else {
      state = 'paused';
    }
    _engine?._emitState();
  }

  /// The app process dies: capture and the lease end, durable state stays.
  void killProcess() {
    // No chance to read the final step count.
    capturing = false;
    serviceAlive = false;
    startFresh = false;
    generation = null;
    _lease = null;
    _pendingCommandId = null;
    _engine?._killed = true;
    _engine = null;
    onKilled?.call();
  }

  /// The system starts the service again after the process died, as Android
  /// does moments after a kill or a reboot. It records the route it kept,
  /// but none that had ended by itself.
  void restartService() {
    if (state != 'tracking' && state != 'starting') return;
    beginCapture();
    _engine?._emitState();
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
        NativeProtocolAdapter,
        NativeUserActionAdapter,
        PagedNativeLocationAdapter,
        JournaledFixCountAdapter,
        StagedPermissionAdapter,
        TrackScopedNativeDataAdapter,
        RouteBackupAdapter,
        RouteDatabaseStatusAdapter,
        RouteDatabaseCheckAdapter,
        DeviceReportAdapter,
        ProcessorHoldAdapter,
        StorageReportAdapter,
        NativeJournalDiagnosticsAdapter,
        TrackerSettingsAdapter {
  LeasedFakeTracker(this.device) : engineId = 'engine-${_engines++}' {
    device._engine = this;
  }

  static var _engines = 0;
  final FakeNativeDevice device;
  final String engineId;
  final List<String> commands = <String>[];

  /// Every call by name, answered or not.
  final List<String> calls = <String>[];

  /// Thrown once by the named native call (`pause`, `stop`, `clear`, ...).
  final Map<String, Object> failures = <String, Object>{};

  /// What the named call does once instead of working.
  final Map<String, NativeFault> faults = <String, NativeFault>{};

  /// Asked before every call: what it does instead, if anything.
  NativeFault? Function(String call)? faultFor;

  /// Journal pages wait for this, so a test can act while they are read.
  Future<void>? journalGate;
  int journalPageSize = 100;
  bool _killed = false;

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

  static Future<Never> _never() => Completer<Never>().future;

  Stopwatch? _unanswered;

  /// Real time since a call last got no answer, while the app may still wait
  /// for one.
  Duration? get unansweredFor => _unanswered?.elapsed;

  Future<Never> _noAnswer() {
    _unanswered = Stopwatch()..start();
    return _never();
  }

  /// One call to the phone: [body] is what it does.
  Future<T> _call<T>(String name, FutureOr<T> Function() body) async {
    if (_killed) return _never();
    calls.add(name);
    final failure = failures.remove(name);
    if (failure != null) throw failure;
    switch (faults.remove(name) ?? faultFor?.call(name)) {
      case null:
        return body();
      case NativeFault.refused:
        throw const TrackingNativeException(
          code: 'native_refused',
          message: privateErrorText,
        );
      case NativeFault.failedAfterwards:
        await body();
        throw const TrackingNativeException(
          code: 'native_failed_afterwards',
          message: privateErrorText,
        );
      case NativeFault.unanswered:
        return _noAnswer();
      case NativeFault.answerLost:
        await body();
        return _noAnswer();
      case NativeFault.killedBefore:
        device.killProcess();
        return _never();
      case NativeFault.killedAfterwards:
        await body();
        device.killProcess();
        return _never();
    }
  }

  /// Journals [sample], then delivers it, as both native trackers do.
  void deliver(LocationSample sample) {
    device.journalFix(sample);
    if (!_locations.isClosed) _locations.add(sample);
  }

  /// The route database calls, as `prepare` or `apply` with their arguments.
  final List<String> backupCalls = <String>[];

  /// Where the phone keeps the database, when not at its usual place.
  String? routeDatabase;

  /// Why the database is not where the backup choice wants it.
  String? routeDatabaseProblem;

  /// Whether the daily check finds damage in the open database.
  bool routeDatabaseDamaged = false;

  /// The daily check answers after this.
  Future<void>? routeDatabaseCheck;

  @override
  Future<bool> isRouteDatabaseDamaged(String path) async {
    await routeDatabaseCheck;
    return _call('checkRouteDatabase', () => routeDatabaseDamaged);
  }

  @override
  Future<bool> setAsideRouteDatabase(String path) =>
      _call('setAsideRouteDatabase', () {
        File(path).renameSync('$path.damaged');
        routeDatabaseDamaged = false;
        return true;
      });

  @override
  Future<String> prepareRouteDatabase({
    required String path,
    required bool includeInBackup,
  }) =>
      _call('prepareRouteDatabase', () {
        backupCalls.add('prepare $includeInBackup');
        return routeDatabase ?? path;
      });

  @override
  Future<RouteDatabasePlacement> placeRouteDatabase({
    required String path,
    required bool includeInBackup,
  }) =>
      _call('prepareRouteDatabase', () {
        backupCalls.add('prepare $includeInBackup');
        return RouteDatabasePlacement(
          path: routeDatabase ?? path,
          backupProtected: routeDatabaseProblem == null,
          reason: routeDatabaseProblem,
        );
      });

  @override
  Future<void> applyRouteDatabaseBackup({
    required String path,
    required bool includeInBackup,
  }) =>
      _call('applyRouteDatabaseBackup', () {
        backupCalls.add('apply $includeInBackup $path');
      });

  @override
  Future<Map<String, Object?>> nativeJournalDiagnostic({
    bool performMaintenance = false,
  }) =>
      _call(
        'nativeJournalDiagnostic',
        () => <String, Object?>{
          'healthy': true,
          'opened': true,
          'integrityCheck': 'ok',
          'damagedJournalSetAsideAt':
              device.damagedJournalSetAsideAt?.millisecondsSinceEpoch,
          'stats': <String, Object?>{
            'pendingRows': device.journal.length,
            'unreadableRows': device.unreadableRows,
          },
        },
      );

  /// The uploads the phone stays awake for, and how many there were.
  final Set<int> processorHolds = <int>{};
  var _lastHold = 0;

  @override
  Future<int?> holdProcessor() => _call('holdProcessor', () {
        if (!device.capturing) return null;
        processorHolds.add(_lastHold += 1);
        return _lastHold;
      });

  @override
  Future<void> releaseProcessor(int hold) =>
      _call('releaseProcessor', () => processorHolds.remove(hold));

  @override
  Future<Map<String, Object?>> deviceReport() => _call(
        'deviceReport',
        () => const <String, Object?>{
          'platform': 'test',
          'osVersion': '16',
          'manufacturer': 'Fake',
          'model': 'Phone',
          'lastExitReason': 'user_requested',
          'recordingDays': <Object?>[
            <Object?, Object?>{
              'epochDay': 20000,
              'recordingMs': 3600000,
              'lateDeliveries': 1,
              'lowPowerMs': 600000,
              'place': 'elsewhere',
            },
            'damaged',
          ],
        },
      );

  void _emitState() {
    if (!_killed && !_statuses.isClosed) _statuses.add(device.status());
  }

  /// Sends the phone's current status, as it does on every change.
  void emitStatus() => _emitState();

  Future<void> _command(
    String name,
    String trackId,
    void Function() apply,
  ) =>
      _call(name, () {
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
            expectedRevision: lease.commandRevision,
          );
        }
        try {
          apply();
        } on Object {
          device.fail();
          rethrow;
        }
        commands.add('$name:$trackId');
        if (lease != null) {
          final revision = device.complete();
          _lease = NativeCommandLease(
            trackId: lease.trackId,
            sessionControlToken: lease.sessionControlToken,
            supported: true,
            engineLeaseToken: lease.engineLeaseToken,
            commandRevision: revision,
          );
        }
        // Both phones forget the route before they report idle.
        _emitState();
      });

  /// A native status that still names [trackId], arriving after Dart moved on.
  void emitLateStatus(TrackerLifecycle lifecycle, String trackId) =>
      _statuses.add(TrackerStatus(lifecycle: lifecycle, trackId: trackId));

  void _begin(String trackId, TrackingConfig config) {
    if (!device.locationAllowed) {
      FakeNativeDevice._reject('location_permission_denied');
    }
    if (device.trackId != null &&
        device.trackId != trackId &&
        device.capturing) {
      FakeNativeDevice._reject('tracking_already_active');
    }
    // A second start of the running route changes nothing.
    if (device.capturing && device.trackId == trackId) return;
    device
      ..trackId = trackId
      ..config = config
      ..beginCapture();
  }

  @override
  Future<NativeCommandLease> acquireCommandLease({
    required String trackId,
    required String sessionControlToken,
  }) =>
      _call('acquireCommandLease', () {
        final token = device.acquire(engineId, trackId, sessionControlToken);
        return _lease = NativeCommandLease(
          trackId: trackId,
          sessionControlToken: sessionControlToken,
          supported: true,
          engineLeaseToken: token,
          commandRevision: device.commandRevision,
        );
      });

  @override
  Future<void> releaseCommandLease({required String trackId}) async {
    final lease = _lease;
    if (lease == null || lease.trackId != trackId) return;
    _lease = null;
    await _call(
      'releaseCommandLease',
      () => device.release(engineId, lease.engineLeaseToken),
    );
  }

  @override
  Future<void> start({
    required String trackId,
    required TrackingConfig config,
  }) =>
      _command('start', trackId, () => _begin(trackId, config));

  @override
  Future<void> resume({
    required String trackId,
    required TrackingConfig config,
  }) =>
      _command('resume', trackId, () => _begin(trackId, config));

  @override
  Future<void> pause({required String trackId}) =>
      _command('pause', trackId, () {
        if (device.trackId != trackId) {
          FakeNativeDevice._reject('track_mismatch');
        }
        device
          ..endCapture()
          ..state = 'paused';
      });

  @override
  Future<void> stop({required String trackId, required String reason}) =>
      _command('stop', trackId, () {
        final current = device.trackId;
        if (current != null && current != trackId) {
          FakeNativeDevice._reject('track_mismatch');
        }
        device
          ..endCapture()
          ..state = 'idle'
          ..trackId = null;
      });

  @override
  Future<void> updateConfig({
    required String trackId,
    required TrackingConfig config,
  }) =>
      _command('updateConfig', trackId, () {
        if (device.trackId != trackId) {
          FakeNativeDevice._reject('track_mismatch');
        }
        device.config = config;
      });

  @override
  Future<bool> isRunning() => _call('isRunning', () => device.isTracking);

  @override
  Future<TrackerStatus> runtimeState() =>
      _call('runtimeState', () => device.status());

  @override
  Future<PendingNativeUserAction?> pendingUserAction() =>
      _call('pendingUserAction', () => device.userAction);

  @override
  Future<void> acknowledgePendingUserAction(String actionId) =>
      _call('acknowledgePendingUserAction', () {
        if (device.userAction?.actionId == actionId) device.userAction = null;
      });

  @override
  Future<List<LocationSample>> pendingLocations() =>
      _call('pendingLocations', () => List<LocationSample>.of(device.journal));

  /// Pages by journal position, like the phone's cursor over its sequence.
  @override
  Future<NativePendingLocationPage> pendingLocationPage({
    String? cursor,
    int maxRecords = 100,
    int maxEncodedBytes = 256 * 1024,
  }) =>
      _call('pendingLocationPage', () async {
        final gate = journalGate;
        if (gate != null) await gate;
        final after = cursor == null
            ? -1
            : device.journal.indexWhere((sample) => sample.eventId == cursor);
        // Rows before the cursor were acknowledged meanwhile.
        final rest = device.journal.sublist(
          cursor != null && after < 0 ? 0 : after + 1,
        );
        final events = rest.take(journalPageSize).toList(growable: false);
        final remaining = rest.length - events.length;
        return NativePendingLocationPage(
          events: events,
          nextCursor: events.lastOrNull?.eventId ?? cursor,
          hasMore: remaining > 0,
          encodedBytes: 0,
          remainingCount: remaining,
        );
      });

  @override
  Future<List<JournaledFixCount>> journaledFixCounts(String trackId) => _call(
        'journaledFixCounts',
        () => <JournaledFixCount>[
          for (final MapEntry(:key, :value)
              in (device.journaledFixes[trackId] ?? const <String, int>{})
                  .entries)
            JournaledFixCount(captureGenerationId: key, count: value),
        ],
      );

  @override
  Future<void> acknowledgeLocations(Iterable<String> eventIds) {
    final ids = eventIds.toSet();
    return _call(
      'acknowledgeLocations',
      () => device.journal.removeWhere(
        (sample) => ids.contains(sample.eventId),
      ),
    );
  }

  @override
  Future<int> clearNativeTrackData(String trackId) => _call('clear', () {
        final before = device.journal.length;
        device.journal.removeWhere((sample) => sample.trackId == trackId);
        device.journaledFixes.remove(trackId);
        return before - device.journal.length;
      });

  @override
  Future<TrackingPermissionState> permissions({bool request = false}) =>
      _call('permissions', () => permissionState);

  /// Answers one permission dialog, as `FakeTrackerAdapter` does.
  TrackingPermissionState Function(TrackingReadinessAction action)?
      onPermissionStep;

  @override
  Future<TrackingPermissionState> requestPermissionStep({
    required TrackingReadinessAction action,
    required int expectedReadinessRevision,
  }) =>
      _call(
        'requestPermissionStep',
        () =>
            permissionState = onPermissionStep?.call(action) ?? permissionState,
      );

  @override
  Future<({int? freeBytes, int? exportBytes})> storageReport({
    required String exportDirectoryName,
  }) =>
      _call(
        'storageReport',
        () => (freeBytes: device.freeBytes, exportBytes: device.exportBytes),
      );

  @override
  Future<NativeTrackingProtocol> protocolInfo() => _call(
        'protocolInfo',
        () => NativeTrackingProtocol(
          version: 2,
          capabilityCodes: const <String>[
            NativeTrackingCapabilities.pagedJournal,
            NativeTrackingCapabilities.commandLease,
            NativeTrackingCapabilities.nativeJournalDiagnostics,
            NativeTrackingCapabilities.trackScopedNativeClear,
            NativeTrackingCapabilities.routeBackupControl,
            NativeTrackingCapabilities.routeDatabaseStatus,
            NativeTrackingCapabilities.routeDatabaseCheck,
            NativeTrackingCapabilities.captureBlocker,
            NativeTrackingCapabilities.journaledFixCounts,
            NativeTrackingCapabilities.deviceReport,
            NativeTrackingCapabilities.storageReport,
          ],
        ),
      );

  @override
  Future<TrackingCapabilityReport> capabilities() => _call(
        'capabilities',
        () => const TrackingCapabilityReport(
          platform: 'test',
          backgroundTracking: true,
          activityRecognition: true,
          mockDetection: true,
          pauseResume: true,
          adaptiveSampling: true,
          terminatedRecovery: true,
        ),
      );

  @override
  Stream<LocationSample> get locationStream => _locations.stream;
  @override
  Stream<ActivitySnapshot> get activityStream => _activities.stream;
  @override
  Stream<TrackerStatus> get statusStream => _statuses.stream;
  @override
  Future<void> initialize() => _call('initialize', () {});
  @override
  Future<LocationSample?> lastLocation() =>
      _call('lastLocation', () => device.journal.lastOrNull);
  @override
  Future<bool> openAppSettings() => _call('openAppSettings', () => true);

  /// Settings pages this phone does not have.
  Set<TrackingSettingsDestination> missingSettings =
      const <TrackingSettingsDestination>{};

  @override
  Future<TrackingSettingsResult> openSettings(
    TrackingSettingsDestination destination,
  ) =>
      _call(
        'openSettings',
        () => TrackingSettingsResult(
          destination: destination,
          supported: true,
          opened: !missingSettings.contains(destination),
        ),
      );

  @override
  Future<BatteryOptimizationState> batteryOptimizationState() => _call(
        'batteryOptimizationState',
        () => const BatteryOptimizationState.unsupported(),
      );

  @override
  Future<void> dispose() async {
    final lease = _lease;
    if (lease != null && !_killed) {
      await releaseCommandLease(trackId: lease.trackId);
    }
    await _locations.close();
    await _activities.close();
    await _statuses.close();
  }
}
