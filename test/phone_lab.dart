import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_background_location_tracker/flutter_background_location_tracker.dart';
import 'package:flutter_background_location_tracker/src/application/native_calls.dart';
import 'package:flutter_background_location_tracker/src/storage/sqlite_track_repository.dart';
import 'package:sqflite_common/src/exception.dart'; // ignore: implementation_imports
import 'package:sqflite_common/src/mixin/factory.dart'; // ignore: implementation_imports
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'native_session_fake.dart';

/// What a write to the route database does instead of working.
enum DatabaseFault {
  /// The phone is full, and nothing is written.
  refused,

  /// The app process dies before the write.
  killedBefore,

  /// It is written, then the app process dies.
  killedAfterwards,
}

/// One phone with its files through app starts, kills and faults.
///
/// [run] gives the test a clock of its own: timers of a second or more wait
/// for [elapse], everything shorter runs as usual. The app was opened before,
/// unless it is a new install.
final class PhoneLab {
  PhoneLab._(this._folder);

  final Directory _folder;
  final FakeNativeDevice device = FakeNativeDevice();
  DateTime now = DateTime.utc(2026, 7, 20, 8);

  static const firstOwner =
      TrackingOwner(userId: 'user-1', organizationId: 'org-1');
  static const secondOwner =
      TrackingOwner(userId: 'user-2', organizationId: 'org-1');

  /// Every fix the phone recorded, with the route it was recorded for.
  final Map<String, String> recorded = <String, String>{};

  LabApp? _app;
  Completer<void> _killed = Completer<void>();
  final List<_LabTimer> _timers = <_LabTimer>[];
  var _ids = 0;
  var _processes = 0;

  static Future<void> run(
    Future<void> Function(PhoneLab lab) body, {
    bool newInstall = false,
  }) async {
    sqfliteFfiInit();
    final lab = PhoneLab._(await Directory.systemTemp.createTemp('fbl-phone-'));
    if (!newInstall) {
      final database = await (_emptyDatabase ??= _createDatabase());
      await File(lab.databasePath).writeAsBytes(database);
    }
    nativeCallLimit = _callLimit;
    try {
      await runZoned(
        () => body(lab),
        zoneSpecification: ZoneSpecification(
          print: (self, parent, zone, line) {
            lab._printed.add(line);
            parent.print(zone, line);
          },
          createTimer: (self, parent, zone, duration, callback) {
            final app = lab._app;
            if (duration >= _short) {
              return _LabTimer(lab, duration, (_) => callback());
            }
            // Code of a process that died never runs again.
            return parent.createTimer(zone, duration, () {
              if (app == null || app == lab._app) callback();
            });
          },
          createPeriodicTimer: (self, parent, zone, duration, callback) =>
              duration < _short
                  ? parent.createPeriodicTimer(zone, duration, callback)
                  : _LabTimer(lab, duration, callback, periodic: true),
        ),
      );
    } finally {
      lab.kill();
      await lab._reader?.close();
      nativeCallLimit = null;
      await lab._folder.delete(recursive: true);
    }
  }

  static const _short = Duration(seconds: 1);

  static Future<Uint8List>? _emptyDatabase;

  /// The route database as the first opening of the app leaves it. Creating
  /// it takes longer than most tests, so they share one.
  static Future<Uint8List> _createDatabase() async {
    final folder = await Directory.systemTemp.createTemp('fbl-phone-');
    try {
      final path = '${folder.path}/route.sqlite';
      final repository = SqliteTrackRepository(
        path: path,
        databaseFactoryOverride: databaseFactoryFfiNoIsolate,
        singleInstance: false,
      );
      await repository.initialize();
      await repository.close();
      return await File(path).readAsBytes();
    } finally {
      await folder.delete(recursive: true);
    }
  }

  String get databasePath => '${_folder.path}/route.sqlite';

  LabApp get app => _app!;
  bool get isAppRunning => _app != null;
  TrackingTripController get tracking => app.controller;
  TrackingSessionSnapshot get session => tracking.currentSession;

  /// Starts the app, after ending the one that runs. The phone's service may
  /// have started again before.
  Future<LabApp> open({
    TrackingOwner owner = firstOwner,
    TrackingConfiguration configuration = const TrackingConfiguration(),
    TrackUploader? uploader,
    void Function(LabApp app)? prepare,
  }) async {
    if (_app != null) kill();
    final app = _app = LabApp._(this);
    device.onKilled = _onKilled;
    app.database._killProcess = kill;
    prepare?.call(app);
    app.controller = await TrackingClient.openWithTrips(
      owner: owner,
      configuration: configuration,
      uploader: uploader,
      trackerAdapter: app.tracker,
      repository: app.repository,
      exportFileWriter: _MemoryWriter(),
      clock: () => now,
    );
    app.isOpen = true;
    return app;
  }

  /// The app process dies.
  void kill() => device.killProcess();

  /// Completes when the app process dies next.
  Future<void> get killed => _killed.future;

  void _onKilled() {
    final app = _app;
    if (app == null) return;
    _app = null;
    app.database._die();
    for (final timer in _timers.toList()) {
      timer.cancel();
    }
    final killed = _killed;
    _killed = Completer<void>();
    killed.complete();
  }

  /// The phone records a fix a moment after the last one, and moves on.
  LocationSample recordFix({
    double? latitude,
    double? speed,
    double accuracy = 5,
  }) {
    now = now.add(const Duration(seconds: 5));
    final fix = device.recordFix(
      now,
      latitude: latitude ?? 27.7 + recorded.length * 0.0001,
      accuracy: accuracy,
      speed: speed,
    );
    recorded[fix.eventId!] = fix.trackId!;
    return fix;
  }

  /// Moves the clock on by [duration], running every timer on its way.
  Future<void> elapse(Duration duration) async {
    final end = now.add(duration);
    await settle();
    while (true) {
      _LabTimer? next;
      for (final timer in _timers) {
        if (timer._at.isAfter(end)) continue;
        if (next == null || timer._at.isBefore(next._at)) next = timer;
      }
      if (next == null) break;
      if (next._at.isAfter(now)) now = next._at;
      next._fire();
      await settle();
    }
    now = end;
    await settle();
  }

  /// The phone sleeps for [duration]: its clock goes on, the app's timers do
  /// not.
  Future<void> sleep(Duration duration) async {
    await settle();
    now = now.add(duration);
    for (final timer in _timers) {
      timer._at = timer._at.add(duration);
    }
  }

  static const _callLimit = Duration(milliseconds: 30);

  /// Waits until neither the database nor the phone has anything to do and
  /// the app waits for no answer, nor for a file.
  Future<void> settle() async {
    var quiet = 0;
    var before = -1;
    while (quiet < 6) {
      final unanswered = _app?.tracker.unansweredFor;
      final waiting = unanswered != null && unanswered < _callLimit * 1.2;
      await _pause(waiting ? _callLimit * 1.2 - unanswered : Duration.zero);
      // Nothing tells when the app looks at a file. This look is answered
      // after the app's, however busy the computer is.
      await File(databasePath).exists();
      final app = _app;
      if (app == null) return;
      final activity = app.database._calls + app.tracker.calls.length;
      final busy = app.database._running > 0;
      quiet = busy || waiting || activity != before ? 0 : quiet + 1;
      before = activity;
    }
  }

  /// Waits for [condition], for work that waits for an answer.
  Future<void> until(FutureOr<bool> Function() condition) async {
    for (var attempt = 0; attempt < 2000; attempt += 1) {
      if (await condition()) return;
      await _pause(const Duration(milliseconds: 1));
    }
    throw StateError('Condition was not reached.');
  }

  /// Lets the app run for [duration] of real time. The wait itself is the
  /// test's, so it goes on when the app process dies meanwhile.
  static Future<void> _pause(Duration duration) =>
      Zone.root.run(() => Future<void>.delayed(duration));

  Database? _reader;

  /// Reads the route database directly.
  Future<List<Map<String, Object?>>> query(
    String sql, [
    List<Object?>? arguments,
  ]) async {
    final reader = _reader ??= await databaseFactoryFfiNoIsolate.openDatabase(
      databasePath,
      options: OpenDatabaseOptions(singleInstance: false, readOnly: true),
    );
    return reader.rawQuery(sql, arguments);
  }

  final List<String> _printed = <String>[];

  /// The columns of the route database that contain [text].
  Future<List<String>> placesOf(String text) async {
    final tables = _tables ??= <String>[
      for (final row in await query(
        "SELECT name FROM sqlite_master WHERE type = 'table'",
      ))
        row['name']! as String,
    ];
    return <String>[
      for (final table in tables)
        for (final row in await query('SELECT * FROM $table'))
          for (final MapEntry(:key, :value) in row.entries)
            if (value is String && value.contains(text)) '$table.$key',
    ];
  }

  /// Where the text of an injected error can be read: in a stored row, on the
  /// screen, in the support report or in the log. Must stay empty.
  Future<List<String>> privateTextSeen() async {
    bool shows(Object? value) => value is String && value.contains('PRIVATE');
    final seen = <String>[
      ...await placesOf('PRIVATE'),
      if (_printed.any(shows)) 'the log',
    ];
    if (_app == null || !app.isOpen) return seen;
    final report =
        await (tracking as TrackingDiagnosticsController).createSupportReport();
    return <String>[
      ...seen,
      if (shows(session.status.message)) 'the status',
      for (final issue in report.health.issues)
        if (shows(issue.message)) 'the health issue ${issue.code}',
      if (shows(report.toRedactedMap().toString())) 'the support report',
    ];
  }

  static List<String>? _tables;

  /// The recorded fixes that are neither stored in their own route, set
  /// aside, nor still in the phone's journal.
  Future<List<String>> lostFixes() async {
    final kept = <(Object?, Object?)>{
      for (final row in await query(
        'SELECT native_event_id AS id, track_id FROM track_points '
        'UNION ALL SELECT event_id, track_id FROM quarantined_native_events',
      ))
        (row['id'], row['track_id']),
      for (final fix in device.journal) (fix.eventId, fix.trackId),
    };
    return <String>[
      for (final MapEntry(:key, :value) in recorded.entries)
        if (!kept.contains((key, value))) key,
    ];
  }

  String _nextId() => 'id-${_ids++}';
}

/// One app process on a [PhoneLab]'s phone.
final class LabApp {
  LabApp._(PhoneLab lab)
      : tracker = LeasedFakeTracker(lab.device),
        database = LabDatabase._() {
    // sqflite locks a path while it opens it, and would keep the lock of a
    // process that died. Every process gets another name for the same file.
    final name = '${lab._folder.path}/process-${lab._processes++}';
    Link(name).createSync(lab._folder.path);
    repository = SqliteTrackRepository(
      path: '$name/route.sqlite',
      databaseFactoryOverride: database._factory,
      clock: () => lab.now,
      idGenerator: lab._nextId,
      singleInstance: false,
    );
  }

  final LeasedFakeTracker tracker;
  final LabDatabase database;
  late final SqliteTrackRepository repository;
  late final TrackingTripController controller;

  /// Whether opening succeeded.
  bool isOpen = false;
}

/// The route database as one app process sees it. A process that died gets no
/// more answers, and its open transaction is rolled back.
final class LabDatabase {
  LabDatabase._();

  late final DatabaseFactory _factory =
      buildDatabaseFactory(invokeMethod: _invoke);

  /// Every write in order: one for a whole transaction.
  final List<String> writes = <String>[];

  /// Asked for every write: what it does instead, if anything.
  DatabaseFault? Function(String write)? faultFor;

  /// While set, every write fails with this SQLite result code.
  int? failure;

  final Set<int> _open = <int>{};
  bool _dead = false;
  var _calls = 0;
  var _running = 0;
  bool _inTransaction = false;
  bool _transactionWrites = false;
  DatabaseFault? _transactionFault;

  static final _write = RegExp(
    r'^\s*(INSERT|UPDATE|DELETE|REPLACE|CREATE|DROP|ALTER)\b',
    caseSensitive: false,
  );

  static Future<Object?> _real(String method, [Object? arguments]) =>
      (databaseFactoryFfiNoIsolate as SqfliteInvokeHandler)
          .invokeMethod<Object?>(method, arguments);

  static Future<Never> _never() => Completer<Never>().future;

  Future<Object?> _invoke(String method, [Object? arguments]) async {
    if (_dead) return _never();
    _calls += 1;
    _running += 1;
    try {
      final answer = await _step(method, arguments);
      return _dead ? await _never() : answer;
    } finally {
      _running -= 1;
    }
  }

  Future<Object?> _step(String method, Object? arguments) async {
    final values = arguments is Map ? arguments : const <Object?, Object?>{};
    final sql = values['sql'] as String? ?? '';
    if (sql.startsWith('BEGIN')) {
      _inTransaction = true;
      _transactionWrites = false;
      _transactionFault = null;
    } else if (sql.startsWith('ROLLBACK')) {
      _inTransaction = false;
    } else if (sql.startsWith('COMMIT')) {
      final answer = await _real(method, arguments);
      _inTransaction = false;
      if (_transactionFault == DatabaseFault.killedAfterwards) _kill();
      return answer;
    } else if (method == 'batch' || _write.hasMatch(sql)) {
      final first = !_inTransaction || !_transactionWrites;
      if (first) {
        _transactionWrites = true;
        final name = method == 'batch'
            ? 'batch'
            : sql.trim().split(RegExp(r'\s+')).take(3).join(' ');
        writes.add(name);
        final code = failure;
        if (code != null) _fail(code);
        switch (faultFor?.call(name)) {
          case null:
            break;
          case DatabaseFault.refused:
            _fail(13);
          case DatabaseFault.killedBefore:
            _kill();
            return null;
          case DatabaseFault.killedAfterwards:
            if (_inTransaction) {
              _transactionFault = DatabaseFault.killedAfterwards;
            } else {
              final answer = await _real(method, arguments);
              _kill();
              return answer;
            }
        }
      }
    }
    final answer = await _real(method, arguments);
    if (method == 'openDatabase') {
      _open.add(answer is Map ? answer['id'] as int : answer! as int);
    } else if (method == 'closeDatabase') {
      _open.remove(values['id']);
    }
    return answer;
  }

  static Never _fail(int code) => throw SqfliteDatabaseException(
        '$privateErrorText (code $code)',
        null,
        resultCode: code,
      );

  void Function()? _killProcess;
  void _kill() => _killProcess!();

  void _die() {
    _dead = true;
    for (final id in _open.toList()) {
      unawaited(_real('closeDatabase', <String, Object?>{'id': id}));
    }
    _open.clear();
  }
}

final class _LabTimer implements Timer {
  _LabTimer(this._lab, this._duration, this._callback, {this.periodic = false})
      : _at = _lab.now.add(_duration) {
    _lab._timers.add(this);
  }

  final PhoneLab _lab;
  final Duration _duration;
  final void Function(Timer timer) _callback;
  final bool periodic;
  final Zone _zone = Zone.current;
  DateTime _at;
  var _tick = 0;

  void _fire() {
    _tick += 1;
    if (periodic) {
      _at = _at.add(_duration);
    } else {
      _lab._timers.remove(this);
    }
    _zone.runUnary(_callback, this);
  }

  @override
  void cancel() => _lab._timers.remove(this);

  @override
  bool get isActive => _lab._timers.contains(this);

  @override
  int get tick => _tick;
}

/// A host's server that takes everything.
final class LabUploader implements TrackUploader {
  LabUploader({this.onUpload});

  final void Function()? onUpload;

  /// The server never answers.
  var hangs = false;
  final List<TrackUploadBatch> batches = <TrackUploadBatch>[];
  final List<String> completed = <String>[];

  @override
  Future<TrackUploadAcknowledgement> uploadPoints(
    TrackUploadBatch batch,
  ) async {
    onUpload?.call();
    batches.add(batch);
    if (hangs) await Completer<void>().future;
    return TrackUploadAcknowledgement(
      acceptedThroughSequence: batch.lastSequence,
    );
  }

  @override
  Future<void> completeTrack(Track track) async => completed.add(track.id);
}

final class _MemoryWriter implements ExportFileWriter {
  @override
  Future<void> delete(String path) async {}

  @override
  Future<String> write({
    required String fileName,
    required String contents,
    String? mimeType,
  }) async =>
      '/exports/$fileName';
}
