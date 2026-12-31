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
import 'watched_files.dart';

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

  /// The routes a command of the test may delete with their fixes.
  final Set<String> deletable = <String>{};

  /// The host's server. Every start of the app that names no other uploads
  /// to it.
  LabUploader? uploader;

  /// Whether the app leaves the route database to the package, as nearly
  /// every host does: the phone says where it lies, checks it for damage and
  /// keeps it out of backups.
  bool packageKeepsDatabase = false;

  LabApp? _app;
  Completer<void> _killed = Completer<void>();
  final List<_LabTimer> _timers = <_LabTimer>[];

  /// What the app and the phone ask the system about files.
  final WatchedFiles _files = WatchedFiles();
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
        () => lab._files.run(() => body(lab)),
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
      ownRouteRepository = null;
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
    device.beforeRouteDatabaseMoves = () async {
      final reader = _reader;
      _reader = null;
      await reader?.close();
    };
    device.whenAndroidClosesRouteDatabase = app.database._closeForDamage;
    app.database._killProcess = kill;
    prepare?.call(app);
    if (packageKeepsDatabase) {
      // Only its folder is asked for; the phone names the file.
      databaseFactoryOrNull ??= databaseFactoryFfiNoIsolate;
      app.tracker.routeDatabase = app.repository.path;
      ownRouteRepository = (_) => app.repository;
    }
    app.controller = await TrackingClient.openWithTrips(
      owner: owner,
      configuration: configuration,
      uploader: uploader ?? this.uploader,
      trackerAdapter: app.tracker,
      repository: packageKeepsDatabase ? null : app.repository,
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

  /// How long the phone takes at most over a pause or stop it accepted.
  static const _stopTime = Duration(seconds: 4);

  /// Moves the clock on by [duration], running every timer on its way.
  Future<void> elapse(Duration duration) async {
    final end = now.add(duration);
    await settle();
    if (duration >= _stopTime) device.finishStopping();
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
    if (duration >= _stopTime) device.finishStopping();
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
      // A look of the test's own, for what nothing counts: a folder, or a
      // file that somebody else reads.
      await WatchedFiles.unwatched(databasePath).exists();
      final app = _app;
      if (app == null) return;
      final activity =
          app.database._calls + app.tracker.calls.length + _files.asked;
      // A file is read on a thread of its own, however many turns that takes
      // on a busy computer.
      final busy = app.database._running > 0 || _files.running > 0;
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
    // The phone moved a damaged database away and the app made no new one.
    if (_reader == null && !File(databasePath).existsSync()) {
      return const <Map<String, Object?>>[];
    }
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

  /// Whether the route database has its tables. It has none between a
  /// damaged one that was moved away and the next opening that works.
  Future<bool> get hasRouteTables async => (await query(
        "SELECT name FROM sqlite_master WHERE name = 'quarantined_native_events'",
      ))
          .isNotEmpty;

  /// The fixes in the damaged databases the phone moved away, as long as the
  /// app still has to read them into the new one. A copy that was read to the
  /// end (its mark is gone) keeps nothing: what is not in the new database
  /// by then is lost.
  Future<Set<(Object?, Object?)>> _fixesSetAside() async {
    final fixes = <(Object?, Object?)>{};
    final folder = File(databasePath).parent;
    for (final mark in folder.listSync()) {
      if (!mark.path.startsWith('$databasePath.damaged') ||
          !mark.path.endsWith('.unread')) {
        continue;
      }
      final copy = mark.path.substring(0, mark.path.length - '.unread'.length);
      if (!File(copy).existsSync()) continue;
      final reader = await databaseFactoryFfiNoIsolate.openDatabase(
        copy,
        options: OpenDatabaseOptions(singleInstance: false, readOnly: true),
      );
      try {
        for (final row in await reader.rawQuery(
          'SELECT native_event_id AS id, track_id FROM track_points',
        )) {
          fixes.add((row['id'], row['track_id']));
        }
      } finally {
        await reader.close();
      }
    }
    return fixes;
  }

  /// The recorded fixes that are neither stored in their own route, set
  /// aside, still in a damaged database that is being read, nor still in the
  /// phone's journal. Those of a route that was deleted as the test wanted
  /// are not lost.
  Future<List<String>> lostFixes() async {
    final tables = await hasRouteTables;
    final routes = <Object?>{
      if (tables)
        for (final row in await query('SELECT id FROM tracks')) row['id'],
    };
    final aside = await _fixesSetAside();
    recorded.removeWhere(
      (fix, route) =>
          deletable.contains(route) &&
          !routes.contains(route) &&
          !aside.contains((fix, route)),
    );
    final kept = <(Object?, Object?)>{
      ...aside,
      if (tables)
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

  /// The points stored as uploaded that the host's server never took.
  Future<List<String>> uploadedUnasked() async {
    final server = uploader;
    if (server == null) return const <String>[];
    return <String>[
      for (final row in await query(
        "SELECT track_id, sequence FROM track_points WHERE sync_state = "
        "'synced' ORDER BY track_id, sequence",
      ))
        if (!server.taken.contains((row['track_id'], row['sequence'])))
          '${row['track_id']}/${row['sequence']}',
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
  final Map<int, String> _paths = <int, String>{};

  /// The connections Android's handler closed when it deleted their file.
  final Set<int> _closedForDamage = <int>{};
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

  /// Android's handler closes the app's connection to the database at
  /// [path] before it deletes the file: every statement fails until the app
  /// opens a database again. The real connection stays as it is, on the file
  /// without a name.
  void _closeForDamage(String path) {
    _closedForDamage.addAll(<int>[
      for (final id in _open)
        if (_paths[id] == path) id,
    ]);
    _inTransaction = false;
  }

  Future<Object?> _step(String method, Object? arguments) async {
    final values = arguments is Map ? arguments : const <Object?, Object?>{};
    final sql = values['sql'] as String? ?? '';
    if (_closedForDamage.contains(values['id']) && method != 'closeDatabase') {
      // As sqflite passes on what Android says, with the file's place in it.
      throw SqfliteDatabaseException(
        '$privateErrorText attempt to re-open an already-closed object',
        null,
      );
    }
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
      final id = answer is Map ? answer['id'] as int : answer! as int;
      _open.add(id);
      _paths[id] = values['path'] as String? ?? '';
    } else if (method == 'closeDatabase') {
      _open.remove(values['id']);
      _paths.remove(values['id']);
      _closedForDamage.remove(values['id']);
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

  /// The host's code throws, with a text that must not be kept.
  var fails = false;
  final List<TrackUploadBatch> batches = <TrackUploadBatch>[];
  final List<String> completed = <String>[];

  /// Every point the server took, as route and sequence.
  final Set<(Object?, Object?)> taken = <(Object?, Object?)>{};

  @override
  Future<TrackUploadAcknowledgement> uploadPoints(
    TrackUploadBatch batch,
  ) async {
    onUpload?.call();
    batches.add(batch);
    await _answer();
    taken.addAll(<(Object?, Object?)>[
      for (final point in batch.points) (batch.trackId, point.sequence),
    ]);
    return TrackUploadAcknowledgement(
      acceptedThroughSequence: batch.lastSequence,
    );
  }

  @override
  Future<void> completeTrack(Track track) async {
    await _answer();
    completed.add(track.id);
  }

  Future<void> _answer() async {
    if (hangs) await Completer<void>().future;
    if (fails) throw StateError(privateErrorText);
  }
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
