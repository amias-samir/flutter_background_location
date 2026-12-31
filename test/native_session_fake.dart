import 'dart:async';
import 'dart:io';

import 'package:flutter_background_location_tracker/flutter_background_location_tracker_advanced.dart';
import 'package:flutter_background_location_tracker/src/application/native_calls.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'damaged_copies.dart';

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

  /// A start or resume: Android does not let the service start, so nothing
  /// records and the phone's session is left `failed`. Any other call is
  /// [refused].
  refusedAsFailed,

  /// A start or resume: the phone accepts, and its service fails a moment
  /// later. Any other call works.
  failsLater,

  /// A pause or stop: the phone accepts and goes on recording for a little
  /// longer than the app waits. Any other call works.
  slow,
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

  /// Whether the Stop of the notification is named "End day": the phone
  /// learns it with the settings and keeps it with them.
  bool stopEndsDay = false;

  /// How often the phone still answers that it records after it accepted a
  /// pause or stop. Android goes on recording for up to 4 seconds then: it
  /// fetches the fixes Play services hold back and reads the last steps.
  /// 0 ends the recording inside the call, as an iPhone does.
  int stopTakes = 1;

  /// Runs every time the phone is asked while it still closes a recording,
  /// with the number of questions before this one.
  void Function(int asked)? whileStopping;

  /// The pauses and stops the phone carried out because it was told to, as
  /// `pause:<route>` and `stop:<route>`.
  final List<String> carriedOut = <String>[];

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

  /// The pause or stop the phone accepted and has not carried out yet, and
  /// how often it still answers that it records.
  ({bool pause, int left, int asked})? _stopping;

  /// Whether the service of an accepted start is still on its way.
  bool _serviceComes = false;

  /// Whether a pause or stop was accepted that the phone still works on.
  bool get isStopping => _stopping != null;
  String? _pendingCommandId;
  bool _pendingReplayed = false;
  var _leases = 0;
  var _generations = 0;
  var _fixes = 0;
  LeasedFakeTracker? _engine;

  /// Runs when the app process dies.
  void Function()? onKilled;

  /// The days the phone counted for the support report, as it lists them.
  /// Nothing in them says who recorded. A test may add what a phone should
  /// never send.
  final List<Object?> recordingDays = <Object?>[];

  /// Every route the phone still names: in its preference files (the session,
  /// the last steps, a tap in the notification) and in its journal.
  Set<String> get namedRoutes => <String>{
        if (trackId case final id?) id,
        if (userAction case final action?) action.trackId,
        if (stepFinal?.trackId case final id?) id,
        for (final fix in journal)
          if (fix.trackId case final id?) id,
        ...journaledFixes.keys,
        if (_lease case final lease?) lease.trackId,
      };

  void _countRecording(DateTime at) {
    final day = at.millisecondsSinceEpoch ~/ Duration.millisecondsPerDay;
    for (final counted in recordingDays) {
      if (counted is Map && counted['epochDay'] == day) {
        counted['recordingMs'] = (counted['recordingMs'] as int) + 5000;
        return;
      }
    }
    recordingDays.add(<Object?, Object?>{'epochDay': day, 'recordingMs': 5000});
  }

  /// Called before the phone moves the route database away. Whoever else has
  /// the file open closes it, as nobody has on a real phone.
  Future<void> Function()? beforeRouteDatabaseMoves;

  /// Called when Android deletes the route database at that path: its handler
  /// closes the app's connection first, so every statement fails from then
  /// on.
  void Function(String path)? whenAndroidClosesRouteDatabase;

  /// Whether Android deleted the route database and nothing of it was kept.
  /// The phone remembers it across a restart of the app.
  bool routeDatabaseLost = false;

  bool get hasLease => _lease != null;

  bool get _waits =>
      blocker != null && blocker != CaptureBlocker.batterySaverStopsLocation;

  /// The states in which the phone is to record: Kotlin's `trackingEnabled`.
  /// A pause or stop it still works on has not changed that yet.
  static const _enabled = <String>{
    'starting',
    'tracking',
    'stationary',
    'stopping',
    'interrupted',
  };

  /// What `getState` answers and what the status stream sends.
  TrackerStatus status() {
    final answer = nativeStatusOf(
      captureAlive: capturing,
      waitingForAccess: _waits,
      serviceAlive: serviceAlive,
      trackingEnabled: _enabled.contains(state),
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
        trackingEnabled: _enabled.contains(state),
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

  /// A start or resume is accepted. The phone reports `starting` at once and
  /// records only once its service runs ([serviceStarted]), a moment after
  /// the answer.
  void requestStart() {
    if (_stopping != null) {
      // A start cancels a pause or stop that still waits.
      _stopping = null;
      endCapture();
    }
    state = 'starting';
    startFresh = true;
    serviceAlive = false;
    capturing = false;
    _serviceComes = true;
  }

  /// The service of the accepted start runs: capture begins.
  void serviceStarted() {
    if (!_serviceComes) return;
    _serviceComes = false;
    beginCapture();
    _engine?._emitState();
  }

  /// Android refuses the service of the accepted start, or it fails as it
  /// starts: nothing records and the session is `failed`.
  void serviceFailed() {
    _serviceComes = false;
    capturing = false;
    serviceAlive = false;
    startFresh = false;
    generation = null;
    state = 'failed';
    _engine?._emitState();
  }

  /// A pause or stop is accepted. A phone that records goes on with it for
  /// [takes] more questions ([stopTakes] unless given); one that does not is
  /// done at once. One that is stopping already goes on with that: a pause
  /// changes nothing, a stop makes a waiting pause a stop.
  void requestStop({required bool pause, int? takes}) {
    _serviceComes = false;
    final waiting = _stopping;
    if (waiting != null) {
      _stopping = (
        pause: waiting.pause && pause,
        left: waiting.left,
        asked: waiting.asked,
      );
      return;
    }
    final left = capturing ? takes ?? stopTakes : 0;
    _stopping = (pause: pause, left: left, asked: 0);
    if (left <= 0) return finishStopping(report: false);
    state = 'stopping';
  }

  /// Somebody asks whether the phone records; one that is stopping gets a
  /// step further.
  void _asked() {
    final stopping = _stopping;
    if (stopping == null) return;
    if (stopping.left <= 0) return finishStopping();
    _stopping = (
      pause: stopping.pause,
      left: stopping.left - 1,
      asked: stopping.asked + 1,
    );
    whileStopping?.call(stopping.asked);
  }

  /// The phone has its last fixes and steps and carries out the pause or
  /// stop it had accepted, and [report]s it.
  void finishStopping({bool report = true}) {
    final stopping = _stopping;
    if (stopping == null) return;
    _stopping = null;
    endCapture();
    carriedOut.add('${stopping.pause ? 'pause' : 'stop'}:$trackId');
    if (stopping.pause) {
      state = 'paused';
    } else {
      state = 'idle';
      trackId = null;
    }
    if (report) _engine?._emitState();
  }

  /// Capture begins, in a new generation, or waits for a [blocker].
  void beginCapture() {
    _serviceComes = false;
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
    serviceStarted();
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
    _countRecording(capturedAt);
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
    _stopping = null;
    _serviceComes = false;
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
    _stopping = null;
    _serviceComes = false;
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
    // The service of an accepted start dies with the app, and nobody carries
    // out a pause or stop that still waited: the session stays as it was.
    _serviceComes = false;
    _stopping = null;
    _lease = null;
    _pendingCommandId = null;
    _engine?._killed = true;
    // Its open files close with it: what Android deleted is gone for good.
    _engine?._letGoOfRouteDatabase();
    _engine = null;
    onKilled?.call();
  }

  /// The system starts the service again after the process died, as Android
  /// does moments after a kill or a reboot. It records the route it kept,
  /// but none that had ended by itself.
  void restartService() {
    // Android does not start a service again that was ending a recording.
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
        RecordingDaysAdapter,
        ProcessorHoldAdapter,
        StopMeaningAdapter,
        StorageReportAdapter,
        NativeJournalDiagnosticsAdapter,
        TrackerSettingsAdapter {
  LeasedFakeTracker(this.device) : engineId = 'engine-${_engines++}' {
    device._engine = this;
    // This phone needs no time, only questions, to end a recording.
    nativeStopLook = Duration.zero;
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
    // The app waits 10 or 20 seconds for an answer. No pause or stop the
    // phone accepted takes that long.
    final limit = nativeCallLimit;
    if (limit != null) Timer(limit * 0.5, device.finishStopping);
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
      case NativeFault.refusedAsFailed:
        if (name != 'start' && name != 'resume') {
          throw const TrackingNativeException(
            code: 'native_refused',
            message: privateErrorText,
          );
        }
        _commandFault = NativeFault.refusedAsFailed;
        return body();
      case NativeFault.failsLater:
        if (name == 'start' || name == 'resume') {
          _commandFault = NativeFault.failsLater;
        }
        return body();
      case NativeFault.slow:
        if (name == 'pause' || name == 'stop') {
          _commandFault = NativeFault.slow;
        }
        return body();
    }
  }

  /// What the command that runs now does besides working.
  NativeFault? _commandFault;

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

  /// The database the phone keeps open since the app opened it, against the
  /// day Android deletes it, and the log it had at that moment.
  RandomAccessFile? _keptRouteDatabase;
  RandomAccessFile? _keptRouteDatabaseLog;
  String? _keptRouteDatabasePath;
  bool _routeDatabaseDeleted = false;

  /// Whether the phone fails to write out what Android deleted, as when it
  /// is full.
  bool routeDatabaseRescueFails = false;

  /// Android comes across a damaged page and deletes the route database with
  /// its log. The phone writes out at once what it kept open, and tells the
  /// app. The files are real, so the open ones stay on the disk as they do on
  /// a phone, and SQLite does not fold the log into a database whose name is
  /// gone: the phone has to keep both.
  Future<void> androidDeletesRouteDatabase() async {
    final path = _keptRouteDatabasePath;
    if (path == null) throw StateError('The app has no database open.');
    await device.beforeRouteDatabaseMoves?.call();
    device.whenAndroidClosesRouteDatabase?.call(path);
    // The phone follows the log through every change of its name; the one
    // of this moment is the same file.
    final log = File('$path-wal');
    _keptRouteDatabaseLog = log.existsSync() ? log.openSync() : null;
    for (final suffix in const <String>['', '-wal', '-shm', '-journal']) {
      final file = File('$path$suffix');
      if (file.existsSync()) file.deleteSync();
    }
    _routeDatabaseDeleted = true;
    // Remembered first: an app that ends now hears it at its next start.
    device.routeDatabaseLost = true;
    await _rescueRouteDatabase(path);
    if (!_statuses.isClosed) {
      _statuses.addError(
        const TrackingNativeException(
          code: 'route_database_deleted',
          message: 'Android deleted the route database.',
        ),
      );
    }
  }

  /// [opened]: the app has it open. Before that the phone keeps the file it
  /// placed, because the opening reads pages too.
  void _keepRouteDatabase(String path, {bool opened = true}) {
    // Opened anew each time: the file of that name may be another by now.
    _letGoOfRouteDatabase();
    final file = File(path);
    if (!file.existsSync()) return;
    _keptRouteDatabase = file.openSync();
    _keptRouteDatabasePath = path;
    // The app has the new one open and heard about the last.
    if (opened) device.routeDatabaseLost = false;
  }

  /// The app closes its database: what is deleted from now on, it deleted
  /// itself, and the phone keeps nothing of it.
  @override
  Future<void> routeDatabaseClosing(String path) =>
      _call('routeDatabaseClosing', () {
        if (_keptRouteDatabasePath == path && !_routeDatabaseDeleted) {
          _letGoOfRouteDatabase();
        }
      });

  void _letGoOfRouteDatabase() {
    _keptRouteDatabase?.closeSync();
    _keptRouteDatabaseLog?.closeSync();
    _keptRouteDatabase = null;
    _keptRouteDatabaseLog = null;
    _keptRouteDatabasePath = null;
    _routeDatabaseDeleted = false;
  }

  /// Writes out the deleted database as the damaged copy; false when there
  /// is none, or it cannot be written.
  Future<bool> _rescueRouteDatabase(String path) async {
    final kept = _keptRouteDatabase;
    if (!_routeDatabaseDeleted || kept == null) return false;
    if (routeDatabaseRescueFails) return false;
    final copy = '$path.damaged';
    final log = _keptRouteDatabaseLog;
    keepOlderDamagedCopies(path);
    // Before the copy, as the phone does: nobody has read it.
    File('$copy.unread').createSync();
    File(copy).writeAsBytesSync(_all(kept));
    if (log != null) File('$copy-wal').writeAsBytesSync(_all(log));
    _letGoOfRouteDatabase();
    device.routeDatabaseLost = false;
    // Dart reads the copy without a log, so the phone folds it in.
    try {
      final settled = await databaseFactoryFfiNoIsolate.openDatabase(
        copy,
        options: OpenDatabaseOptions(singleInstance: false),
      );
      await settled.rawQuery('PRAGMA wal_checkpoint(TRUNCATE)');
      await settled.rawQuery('PRAGMA journal_mode = DELETE');
      await settled.close();
    } on Object {
      // Too damaged for SQLite: its pages can still be read one by one.
    }
    return true;
  }

  static List<int> _all(RandomAccessFile file) {
    file.setPositionSync(0);
    return file.readSync(file.lengthSync());
  }

  @override
  Future<bool> setAsideRouteDatabase(String path) =>
      _call('setAsideRouteDatabase', () async {
        await device.beforeRouteDatabaseMoves?.call();
        if (await _rescueRouteDatabase(path)) return true;
        // Deleted and not kept: its place is free.
        if (!File(path).existsSync()) return true;
        // As the phone does: the log goes along, and what only indexes it is
        // made again.
        final index = File('$path-shm');
        if (index.existsSync()) index.deleteSync();
        keepOlderDamagedCopies(path);
        for (final log in const <String>['-wal', '-journal']) {
          final file = File('$path$log');
          if (file.existsSync()) file.renameSync('$path.damaged$log');
        }
        File('$path.damaged.unread').createSync();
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
        final lost = device.routeDatabaseLost;
        _keepRouteDatabase(routeDatabase ?? path, opened: false);
        return RouteDatabasePlacement(
          path: routeDatabase ?? path,
          backupProtected: routeDatabaseProblem == null,
          reason: routeDatabaseProblem,
          routesLost: lost,
        );
      });

  @override
  Future<void> applyRouteDatabaseBackup({
    required String path,
    required bool includeInBackup,
  }) =>
      _call('applyRouteDatabaseBackup', () {
        backupCalls.add('apply $includeInBackup $path');
        _keepRouteDatabase(path);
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
        () => <String, Object?>{
          'platform': 'test',
          'osVersion': '16',
          'manufacturer': 'Fake',
          'model': 'Phone',
          'lastExitReason': 'user_requested',
          'recordingDays': List<Object?>.of(device.recordingDays),
        },
      );

  @override
  Future<void> clearRecordingDays() =>
      _call('clearRecordingDays', device.recordingDays.clear);

  void _emitState() {
    if (!_killed && !_statuses.isClosed) _statuses.add(device.status());
  }

  /// Sends the phone's current status, as it does on every change.
  void emitStatus() => _emitState();

  Future<void> _command(
    String name,
    String trackId,
    void Function(NativeFault? fault) apply,
  ) =>
      _call(name, () {
        final fault = _commandFault;
        _commandFault = null;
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
          apply(fault);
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

  /// Starts or resumes as Android does: the session is `starting` when the
  /// phone answers, and its service records a moment later.
  void _begin(String trackId, TrackingConfig config, NativeFault? fault) {
    if (!device.locationAllowed) {
      FakeNativeDevice._reject('location_permission_denied');
    }
    if (device.trackId != null &&
        device.trackId != trackId &&
        device.isTracking) {
      FakeNativeDevice._reject('tracking_already_active');
    }
    // A second start of the running route changes nothing.
    if (device.capturing && !device.isStopping && device.trackId == trackId) {
      return;
    }
    device
      ..trackId = trackId
      ..config = config
      ..stopEndsDay = trackId == _dayTrackId
      ..requestStart();
    _emitState();
    if (fault == NativeFault.refusedAsFailed) {
      device.serviceFailed();
      throw const TrackingNativeException(
        code: 'foreground_service_start_failed',
        message: privateErrorText,
      );
    }
    Timer.run(() {
      if (_killed) return;
      if (fault == NativeFault.failsLater) {
        device.serviceFailed();
      } else {
        device.serviceStarted();
      }
    });
  }

  /// A phone that is [NativeFault.slow] to stop is done a second after the
  /// app gave up waiting.
  static const _slowStopTakes = nativeStopLooks + 20;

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

  // As the real adapter: known to this engine only, sent with the settings.
  String? _dayTrackId;

  @override
  void noteStopMeaning(String trackId, {required bool endsDay}) {
    if (endsDay) {
      _dayTrackId = trackId;
    } else if (_dayTrackId == trackId) {
      _dayTrackId = null;
    }
  }

  @override
  Future<void> start({
    required String trackId,
    required TrackingConfig config,
  }) =>
      _command('start', trackId, (fault) => _begin(trackId, config, fault));

  @override
  Future<void> resume({
    required String trackId,
    required TrackingConfig config,
  }) =>
      _command('resume', trackId, (fault) => _begin(trackId, config, fault));

  @override
  Future<void> pause({required String trackId}) =>
      _command('pause', trackId, (fault) {
        if (device.trackId != trackId) {
          FakeNativeDevice._reject('track_mismatch');
        }
        device.requestStop(
          pause: true,
          takes: fault == NativeFault.slow ? _slowStopTakes : null,
        );
      });

  @override
  Future<void> stop({required String trackId, required String reason}) =>
      _command('stop', trackId, (fault) {
        final current = device.trackId;
        if (current != null && current != trackId) {
          FakeNativeDevice._reject('track_mismatch');
        }
        device.requestStop(
          pause: false,
          takes: fault == NativeFault.slow ? _slowStopTakes : null,
        );
      });

  @override
  Future<void> updateConfig({
    required String trackId,
    required TrackingConfig config,
  }) =>
      _command('updateConfig', trackId, (_) {
        if (device.trackId != trackId) {
          FakeNativeDevice._reject('track_mismatch');
        }
        device
          ..config = config
          ..stopEndsDay = trackId == _dayTrackId;
      });

  @override
  Future<bool> isRunning() => _call('isRunning', () {
        device._asked();
        return device.isTracking;
      });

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
        // As Android forgets the last steps of a route that is erased.
        if (device.stepFinal?.trackId == trackId) device.stepFinal = null;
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
            NativeTrackingCapabilities.routeDatabaseClosing,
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
