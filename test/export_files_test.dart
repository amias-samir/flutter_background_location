import 'dart:io';

import 'package:flutter_background_location_tracker/flutter_background_location_tracker.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as path;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';

import 'native_session_fake.dart';
import 'test_support.dart';

const _owner = TrackingOwner(userId: 'user', organizationId: 'org');

final class _Folders extends PathProviderPlatform {
  _Folders(this.root);

  final Directory root;

  @override
  Future<String?> getTemporaryPath() async => path.join(root.path, 'cache');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory root;
  late RepositoryHarness harness;
  late TrackingTripController tracking;
  late String tripId;

  List<String> filesIn(String folder) {
    final directory = Directory(path.join(root.path, folder));
    if (!directory.existsSync()) return const <String>[];
    return <String>[
      for (final file in directory.listSync(recursive: true).whereType<File>())
        path.basename(file.path),
    ];
  }

  setUp(() async {
    root = await Directory.systemTemp.createTemp('export_files_test');
    addTearDown(() => root.delete(recursive: true));
    final phoneFolders = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _Folders(root);
    addTearDown(() => PathProviderPlatform.instance = phoneFolders);
    harness = RepositoryHarness();
    await harness.initialize();
    tracking = await TrackingClient.openWithTrips(
      owner: _owner,
      repository: harness.repository,
      trackerAdapter: LeasedFakeTracker(FakeNativeDevice()),
      exportFileWriter: FileSystemExportWriter(path.join(root.path, 'exports')),
      clock: () => harness.now,
    );
    addTearDown(tracking.dispose);
    tripId = (await tracking.startTrip(const TripStartRequest(routeId: 'way')))
        .trip
        .id;
    await tracking.completeTrip(tripId);
  });

  test('a route and a Trip are shared from the cache alone', () async {
    final copies = <PreparedTrackShareFile>[
      await tracking.exportFiles.prepareTrackForSharing(
        trackId: tripId,
        format: TrackExportFormat.gpx,
        fileName: 'my way',
      ),
      await tracking.exportFiles.prepareTripForSharing(
        tripId: tripId,
        format: TrackExportFormat.geoJson,
        fileName: 'my way',
      ),
    ];
    expect(copies.first.displayName, endsWith('.gpx'));
    expect(copies.last.displayName, endsWith('.geojson'));
    expect(await File(copies.first.path).readAsString(), contains('<gpx'));
    expect(
      await File(copies.last.path).readAsString(),
      contains('FeatureCollection'),
    );
    expect(filesIn('exports'), isEmpty);

    for (final copy in copies) {
      await copy.delete();
    }
    expect(filesIn('cache'), isEmpty);
  });

  test('exports of a route and of a Trip can be deleted', () async {
    final route = await tracking.exportTrack(
      trackId: tripId,
      format: TrackExportFormat.gpx,
    );
    final trip = await tracking.exportTrip(
      tripId: tripId,
      format: TrackExportFormat.kml,
    );
    expect(filesIn('exports'), hasLength(2));

    await tracking.exportFiles.deleteExport(route);
    await tracking.exportFiles.deleteTripExport(trip);
    expect(filesIn('exports'), isEmpty);
  });

  test('files written at the same time never replace each other', () async {
    final other = (await tracking.startTrip(
      const TripStartRequest(routeId: 'other'),
    ))
        .trip
        .id;
    await tracking.completeTrip(other);

    // The two days of a Trip share one name, so their files do as well.
    final copies = await Future.wait(<Future<PreparedTrackShareFile>>[
      for (final id in <String>[tripId, other])
        tracking.exportFiles.prepareTrackForSharing(
          trackId: id,
          format: TrackExportFormat.geoJson,
          fileName: 'day',
        ),
    ]);
    final exports = await Future.wait(<Future<TrackExportResult>>[
      for (final id in <String>[tripId, other])
        tracking.exportTrack(
          trackId: id,
          format: TrackExportFormat.geoJson,
          fileName: 'day',
        ),
    ]);
    for (final paths in <List<String>>[
      <String>[for (final copy in copies) copy.path],
      <String>[for (final export in exports) export.path],
    ]) {
      expect(paths.toSet(), hasLength(2));
      expect(await File(paths.first).readAsString(), contains(tripId));
      expect(await File(paths.last).readAsString(), contains(other));
    }
    expect(filesIn('exports'), <Matcher>[
      endsWith('.geojson'),
      endsWith('.geojson'),
    ]);
  });

  test("another account's export is not deleted", () async {
    final route = await tracking.exportTrack(
      trackId: tripId,
      format: TrackExportFormat.gpx,
    );
    final trip = await tracking.exportTrip(
      tripId: tripId,
      format: TrackExportFormat.kml,
    );
    await tracking.switchOwner(
      const TrackingOwner(userId: 'other', organizationId: 'org'),
    );
    for (final delete in <Future<void> Function()>[
      () => tracking.exportFiles.deleteExport(route),
      () => tracking.exportFiles.deleteTripExport(trip),
    ]) {
      await expectLater(delete(), throwsA(isA<TrackingOwnershipException>()));
    }
    expect(filesIn('exports'), hasLength(2));

    // The files of a route that is gone can still be cleared away.
    await tracking.switchOwner(_owner);
    await tracking.deleteTrip(tripId);
    await tracking.exportFiles.deleteExport(route);
    await tracking.exportFiles.deleteTripExport(trip);
    expect(filesIn('exports'), isEmpty);
  });

  test("another account's route is not shared", () async {
    await tracking.switchOwner(
      const TrackingOwner(userId: 'other', organizationId: 'org'),
    );
    for (final share in <Future<Object> Function()>[
      () => tracking.exportFiles.prepareTrackForSharing(
            trackId: tripId,
            format: TrackExportFormat.gpx,
          ),
      () => tracking.exportFiles.prepareTripForSharing(
            tripId: tripId,
            format: TrackExportFormat.gpx,
          ),
    ]) {
      await expectLater(share(), throwsA(isA<TrackingOwnershipException>()));
    }
    expect(filesIn('cache'), isEmpty);
  });
}
