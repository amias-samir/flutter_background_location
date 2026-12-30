import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/services.dart';
import 'package:flutter_background_location_tracker/flutter_background_location_tracker.dart';
import 'package:material_ui/material_ui.dart';

/// Measures how fast the package is on the phone in your hand, with made-up
/// routes in a database of their own. It asks for no permission, records
/// nothing and leaves the app's own routes alone.
///
/// ```shell
/// flutter build apk --profile -t integration_test/benchmark_app.dart
/// adb install -r build/app/outputs/flutter-apk/app-profile.apk
/// ```
///
/// Don't use `flutter run` on a phone with routes: it can remove the app. On
/// an iPhone run the target from Xcode. The numbers appear on the screen, in
/// the log (`benchmark:`) and in `benchmark.json` beside the app's files.
/// `dart run tool/quality/benchmark_result.dart SERIAL` reads an Android
/// phone's log and fails when a number is over its limit.
Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  final benchmark = _Benchmark();
  runApp(_Page(benchmark));
  // Let the first frame out, so its time is not measured.
  await Future<void>.delayed(const Duration(seconds: 1));
  await benchmark.run();
}

const _owner = TrackingOwner(userId: 'benchmark', organizationId: 'benchmark');
const _database = 'flutter_background_location_benchmark.sqlite';

/// One number, and the most it may be. [least] turns the limit around.
typedef _Result = ({String name, double value, String unit, double limit});

final class _Benchmark extends ChangeNotifier {
  final results = <_Result>[];
  String doing = 'Preparing…';
  String? error;
  bool finished = false;

  late final _phone = _JournalPhone();
  final _stalls = _Stalls();

  /// The numbers that are over their limit.
  int get over => results.where((result) => result.value > result.limit).length;

  Future<void> run() async {
    // Where the reader of the log begins: the app may have run before.
    debugPrint('benchmark: Started');
    try {
      _removeFiles();
      await _measure();
    } on Object catch (thrown) {
      error = '$thrown';
    } finally {
      _removeFiles();
      _stalls.stop();
    }
    finished = true;
    doing = error != null
        ? 'Failed: $error'
        : over == 0
        ? 'Finished'
        : 'Finished, $over over the limit';
    final report = <String, Object?>{
      'mode': const bool.fromEnvironment('dart.vm.product')
          ? 'release'
          : const bool.fromEnvironment('dart.vm.profile')
          ? 'profile'
          : 'debug',
      'system': Platform.operatingSystem,
      'error': error,
      'passed': error == null && over == 0,
      'results': <Object?>[
        for (final result in results)
          <String, Object?>{
            'name': result.name,
            'value': result.value,
            'unit': result.unit,
            'limit': result.limit,
            'passed': result.value <= result.limit,
          },
      ],
    };
    final folder = Directory('${Directory.systemTemp.parent.path}/files');
    if (folder.existsSync()) {
      File(
        '${folder.path}/benchmark.json',
      ).writeAsStringSync(jsonEncode(report), flush: true);
    }
    for (final result in results) {
      debugPrint(
        'benchmark: ${result.value <= result.limit ? 'ok  ' : 'OVER'} '
        '${result.name}: ${result.value} ${result.unit}, '
        'limit ${result.limit}',
      );
    }
    debugPrint('benchmark: $doing');
    notifyListeners();
  }

  void _now(String what) {
    doing = what;
    debugPrint('benchmark: $what');
    notifyListeners();
  }

  void _add(String name, num value, String unit, double limit) {
    results.add((
      name: name,
      value: (value * 10).round() / 10,
      unit: unit,
      limit: limit,
    ));
    notifyListeners();
  }

  Future<TrackingTripController> _open() => TrackingClient.openWithTrips(
    owner: _owner,
    configuration: const TrackingConfiguration(databaseName: _database),
    trackerAdapter: _phone..revive(),
    clock: _phone.now,
  );

  Future<void> _measure() async {
    _now('Recording 100 short routes');
    var tracking = await _open();
    final starting = Stopwatch(), completing = Stopwatch();
    for (var route = 0; route < 100; route += 1) {
      starting.start();
      await tracking.startNewTrack(const TrackStartRequest(owner: _owner));
      starting.stop();
      _phone.record(60);
      // Stores what the phone holds first.
      completing.start();
      await tracking.completeCurrentTrack();
      completing.stop();
    }
    _add('Starting a route', starting.elapsedMilliseconds / 100, 'ms', 300);
    _add('Ending a route', completing.elapsedMilliseconds / 100, 'ms', 500);

    _now('Opening with 5,000 waiting fixes');
    final trip = await tracking.startTrip(const TripStartRequest());
    // The system ended the app here, and the phone went on recording. The
    // session above is left as it is: nobody closes it in that case either.
    _phone.record(5000);
    _stalls.start();
    final opening = Stopwatch()..start();
    tracking = await _open();
    _add('Opening the app', opening.elapsedMilliseconds, 'ms', 1000);
    while (_phone.waiting > 0) {
      if (opening.elapsed > const Duration(minutes: 2)) {
        throw StateError('${_phone.waiting} fixes were not stored.');
      }
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    _add(
      'Until 5,000 fixes are stored',
      opening.elapsedMilliseconds,
      'ms',
      6e3,
    );
    _add('Longest pause of the screen', _stalls.stop(), 'ms', 100);

    _now('Reading the history and a map');
    _stalls.start();
    final history = Stopwatch()..start();
    final page = await tracking.listTrackPage(TrackQuery(limit: 50));
    for (final track in page.items) {
      await tracking.summaries.routeSummary(track.id);
    }
    _add('First page of the history', history.elapsedMilliseconds, 'ms', 1000);
    final drawing = Stopwatch()..start();
    final map = await tracking.maps.loadTripMap(trip.trip.id);
    _add('Map of a long day', drawing.elapsedMilliseconds, 'ms', 500);
    _add('Longest pause of the screen', _stalls.stop(), 'ms', 100);
    if (page.items.length != 50 || map.geometry.parts.isEmpty) {
      throw StateError('The history or the map is incomplete.');
    }
    await tracking.completeCurrentTrack();

    _now('Storing a route of 100,000 fixes');
    final long = await tracking.startNewTrack(
      const TrackStartRequest(owner: _owner),
    );
    final storing = Stopwatch();
    for (var part = 1; part <= 4; part += 1) {
      // As many as the phone keeps at most.
      _phone.record(25000);
      storing.start();
      await tracking.pauseCurrentTrack();
      storing.stop();
      if (part < 4) await tracking.resumeCurrentTrack();
    }
    _add('Storing 1,000 fixes', storing.elapsedMilliseconds / 100, 'ms', 1000);
    await tracking.completeCurrentTrack();

    _now('Exporting the route of 100,000 fixes');
    final before = ProcessInfo.currentRss;
    var most = before;
    final watch = Timer.periodic(const Duration(milliseconds: 20), (_) {
      most = math.max(most, ProcessInfo.currentRss);
    });
    _stalls.start();
    final exporting = Stopwatch()..start();
    try {
      final operation = await tracking.exports.exportTrackV2(
        TrackExportRequest(
          trackId: long.track.id,
          format: TrackExportFormat.gpx,
        ),
      );
      final file = await operation.result;
      _add('Exporting 100,000 fixes', exporting.elapsedMilliseconds, 'ms', 6e4);
      _add('Longest pause of the screen', _stalls.stop(), 'ms', 100);
      await tracking.managedExports.deleteManagedExport(file.managedExportId);
    } finally {
      watch.cancel();
    }
    _add('Memory for that export', (most - before) / (1 << 20), 'MB', 100);
    await tracking.dispose();
  }

  void _removeFiles() {
    final app = Directory.systemTemp.parent.path;
    for (final folder in <String>['$app/databases', '$app/Documents']) {
      for (final end in <String>['', '-wal', '-shm', '-journal']) {
        final file = File('$folder/$_database$end');
        if (file.existsSync()) file.deleteSync();
      }
    }
  }
}

/// How long the app's own code kept the screen from being drawn.
final class _Stalls {
  static const _every = Duration(milliseconds: 4);
  Timer? _timer;
  final _watch = Stopwatch();
  int _longest = 0;

  void start() {
    _longest = 0;
    _watch
      ..reset()
      ..start();
    _timer = Timer.periodic(_every, (_) {
      _longest = math.max(_longest, _watch.elapsedMicroseconds);
      _watch.reset();
    });
  }

  double stop() {
    _timer?.cancel();
    _timer = null;
    return _longest / 1000;
  }
}

/// A phone that has recorded while the app was closed. Its fixes come in the
/// same pages and the same encoding as from the package's own native code.
final class _JournalPhone
    implements TrackerAdapter, PagedNativeLocationAdapter {
  static const _codec = StandardMethodCodec();
  static const _metersPerDegree = 111195.0;

  final _random = math.Random(20261227);
  final _journal = <(String, ByteData)>[];
  int _first = 0;
  int _made = 0;
  int _generation = 0;
  String? _trackId;
  bool _running = false;
  DateTime _at = DateTime.utc(2026, 1, 1, 6);

  double _x = 0, _y = 0, _heading = 0;
  int _steps = 0;

  late StreamController<LocationSample> _locations;
  late StreamController<ActivitySnapshot> _activities;
  late StreamController<TrackerStatus> _statuses;

  int get waiting => _journal.length - _first;
  DateTime now() => _at;

  void revive() {
    _locations = StreamController<LocationSample>.broadcast();
    _activities = StreamController<ActivitySnapshot>.broadcast();
    _statuses = StreamController<TrackerStatus>.broadcast();
  }

  /// Rides, walks and stops, one after the other, with the noise of a GPS.
  void record(int fixes) {
    for (var fix = 0; fix < fixes; fix += 1) {
      final part = fix ~/ 40 % 3;
      final speed = part == 0
          ? 10.0
          : part == 1
          ? 1.4
          : 0.0;
      final seconds = speed == 0 ? 20 : 5;
      if (fix % 40 == 0) _heading += _random.nextDouble() * 2;
      _at = _at.add(Duration(seconds: seconds));
      _x += speed * seconds * math.cos(_heading);
      _y += speed * seconds * math.sin(_heading);
      if (part == 1) _steps += 9;
      final id = 'benchmark-${_made += 1}';
      final milliseconds = _at.millisecondsSinceEpoch;
      final reading = <String, Object?>{
        'type': const <String>['inVehicle', 'walking', 'stationary'][part],
        'confidence': 85 + _random.nextInt(15),
        'timestamp': milliseconds - 1500,
        'evidenceState': 'fresh',
        'source': 'android_activity_recognition',
        'rawType': const <String>['in_vehicle', 'walking', 'still'][part],
      };
      _journal.add((
        id,
        _codec.encodeSuccessEnvelope(<String, Object?>{
          'eventId': id,
          'trackId': _trackId,
          'lat': 10 + (_y + _noise(3)) / _metersPerDegree,
          'lon': 20 + (_x + _noise(3)) / _metersPerDegree,
          'altitude': 1300 + _noise(2),
          'accuracy': 3 + _random.nextDouble() * 4,
          'verticalAccuracy': 2.5,
          'speed': math.max(0, speed + _noise(0.2)),
          'speedAccuracy': 0.4,
          'heading': (_heading * 180 / math.pi) % 360,
          'headingAccuracy': 6.0,
          'timestamp': milliseconds,
          'provider': 'fused',
          'isMocked': false,
          'mockDetectionAvailable': true,
          'nativeReceivedAt': milliseconds + 120,
          'providerTimeDeltaMsAtReceipt': 120,
          'monotonicFixNanos': milliseconds * 1000000,
          'monotonicReceivedNanos': milliseconds * 1000000 + 120000000,
          'monotonicDomainId': 'boot',
          'captureGenerationId': 'generation-$_generation',
          'nativeLifecycle': 'tracking',
          'samplingProfile': speed == 0 ? 'stationary' : 'moving',
          'motionState': speed == 0 ? 'stationary' : 'moving',
          'stepCount': _steps,
          'activityReadings': <Object?>[reading],
          for (final MapEntry(:key, :value) in reading.entries)
            'activity${key[0].toUpperCase()}${key.substring(1)}': value,
        }),
      ));
    }
    _at = _at.add(const Duration(seconds: 2));
  }

  double _noise(double sigma) =>
      sigma *
      math.sqrt(-2 * math.log(1 - _random.nextDouble())) *
      math.cos(2 * math.pi * _random.nextDouble());

  @override
  Future<NativePendingLocationPage> pendingLocationPage({
    String? cursor,
    int maxRecords = 100,
    int maxEncodedBytes = 256 * 1024,
  }) async {
    final start = math.max(_first, cursor == null ? 0 : int.parse(cursor));
    final end = math.min(_journal.length, start + maxRecords);
    return NativePendingLocationPage(
      events: <LocationSample>[
        for (final (_, bytes) in _journal.getRange(start, end))
          LocationSample.fromMap(
            _codec.decodeEnvelope(bytes) as Map<Object?, Object?>,
          ),
      ],
      nextCursor: '$end',
      hasMore: end < _journal.length,
      encodedBytes: 0,
      remainingCount: _journal.length - end,
    );
  }

  @override
  Future<List<LocationSample>> pendingLocations() async =>
      (await pendingLocationPage(maxRecords: waiting)).events;

  @override
  Future<void> acknowledgeLocations(Iterable<String> eventIds) async {
    final stored = eventIds.toSet();
    while (_first < _journal.length && stored.contains(_journal[_first].$1)) {
      _first += 1;
    }
    if (_first < _journal.length) return;
    _journal.clear();
    _first = 0;
  }

  @override
  Stream<LocationSample> get locationStream => _locations.stream;
  @override
  Stream<ActivitySnapshot> get activityStream => _activities.stream;
  @override
  Stream<TrackerStatus> get statusStream => _statuses.stream;

  @override
  Future<void> initialize() async {}

  @override
  Future<TrackingCapabilityReport> capabilities() async =>
      const TrackingCapabilityReport(
        platform: 'benchmark',
        backgroundTracking: true,
        activityRecognition: true,
        mockDetection: true,
        pauseResume: true,
        adaptiveSampling: true,
        terminatedRecovery: false,
      );

  @override
  Future<TrackingPermissionState> permissions({bool request = false}) async =>
      const TrackingPermissionState(
        platform: 'benchmark',
        location: LocationPermissionLevel.always,
        locationServiceEnabled: true,
        preciseLocation: true,
        activityRecognitionGranted: true,
        notificationGranted: true,
      );

  @override
  Future<void> start({
    required String trackId,
    required TrackingConfig config,
  }) async {
    _trackId = trackId;
    _running = true;
    _generation += 1;
    _steps = 0;
  }

  @override
  Future<void> resume({
    required String trackId,
    required TrackingConfig config,
  }) => start(trackId: trackId, config: config);

  @override
  Future<void> pause({required String trackId}) async => _running = false;

  @override
  Future<void> stop({required String trackId, required String reason}) async {
    _trackId = null;
    _running = false;
  }

  @override
  Future<void> updateConfig({
    required String trackId,
    required TrackingConfig config,
  }) async {}

  @override
  Future<bool> isRunning() async => _running;

  @override
  Future<TrackerStatus> runtimeState() async => TrackerStatus(
    lifecycle: _running ? TrackerLifecycle.tracking : TrackerLifecycle.idle,
    trackId: _trackId,
    stepCount: _running ? _steps : null,
    captureGenerationId: _running ? 'generation-$_generation' : null,
  );

  @override
  Future<LocationSample?> lastLocation() async => null;

  @override
  Future<bool> openAppSettings() async => false;

  @override
  Future<void> dispose() async {
    await _locations.close();
    await _activities.close();
    await _statuses.close();
  }
}

final class _Page extends StatelessWidget {
  const _Page(this.benchmark);

  final _Benchmark benchmark;

  @override
  Widget build(BuildContext context) => MaterialApp(
    home: ListenableBuilder(
      listenable: benchmark,
      builder: (context, _) => Scaffold(
        appBar: AppBar(title: const Text('Benchmark')),
        body: ListView(
          children: <Widget>[
            ListTile(
              title: Text(benchmark.doing),
              trailing: benchmark.finished
                  ? null
                  : const CircularProgressIndicator(),
            ),
            for (final result in benchmark.results)
              ListTile(
                leading: Icon(
                  result.value <= result.limit ? Icons.check : Icons.close,
                ),
                title: Text(result.name),
                subtitle: Text('At most ${result.limit} ${result.unit}'),
                trailing: Text('${result.value} ${result.unit}'),
              ),
          ],
        ),
      ),
    ),
  );
}
