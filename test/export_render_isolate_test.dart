import 'package:flutter_background_location_tracker/flutter_background_location_tracker.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:xml/xml.dart';

import 'test_support.dart';

// FLT-26: a long route is encoded and cleaned on a background isolate; both must
// give exactly what the same work gives inline, and exports still parse.

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('a long route renders identically on a background isolate', () async {
    final harness = RepositoryHarness();
    await harness.initialize();
    final trackId = await harness.createActiveTrack(trackId: 'long');
    for (var i = 0; i < 2100; i += 1) {
      await harness.append(
        trackId: trackId,
        latitude: 10 + i * 0.00005,
        longitude: 20 + (i.isEven ? 0.00001 : -0.00001),
        capturedAt: harness.now.add(Duration(seconds: 5 * i)),
      );
    }
    await harness.repository.completeTrack(trackId, reason: 'finished');
    final bundle = await harness.repository.loadTrackBundle(trackId);
    final report = const RouteGeometryAssembler().assemble(
      sourceParts: bundle.segments.map(
        (source) => RouteGeometrySourcePart(
          legNumber: 1,
          segment: source.segment,
          points: source.points,
        ),
      ),
      continuity: RouteGeometryContinuity.preserveEvidenceSegments,
    );
    final service = TrackExportService(
      repository: harness.repository,
      fileWriter: _NoWriter(),
    );
    const options = TrackExportOptions();
    for (final format in TrackExportFormat.values) {
      final inline = service.renderAssembledBundle(
        bundle: bundle,
        format: format,
        options: options,
        report: report,
      );
      final background = await TrackExportService.renderAssembledAsync(
        bundle: bundle,
        format: format,
        options: options,
        report: report,
      );
      expect(background.contents, inline.contents, reason: format.name);
      expect(background.fileName, inline.fileName);
      expect(background.mimeType, inline.mimeType);
      if (format != TrackExportFormat.geoJson) {
        // Independent parse: the dropped re-parse was only a check.
        expect(() => XmlDocument.parse(background.contents), returnsNormally);
      }
    }
    await harness.repository.close();
  });

  test('a long segment is cleaned page by page as at once', () async {
    final harness = RepositoryHarness();
    await harness.initialize();
    final trackId = await harness.createActiveTrack(trackId: 'long');
    for (var i = 0; i < 2100; i += 1) {
      // Half an hour in one place in the middle of a walk.
      final walked = i < 800
          ? i
          : i < 1160
              ? 800
              : i - 360;
      await harness.append(
        trackId: trackId,
        latitude: 10 + walked * 0.00005,
        longitude: 20 + (i.isEven ? 0.00001 : -0.00001),
        capturedAt: harness.now.add(Duration(seconds: 5 * i)),
      );
    }
    final track = (await harness.repository.getTrack(trackId))!;
    final owner = TrackingOwner(
      userId: track.userId,
      organizationId: track.organizationId,
    );
    final raw = (await harness.repository.loadTrackBundle(trackId))
        .segments
        .single
        .points;

    // Cleaned coordinates are stored to a billionth of a degree.
    (int, int) stored(double latitude, double longitude) =>
        ((latitude * 1e9).round(), (longitude * 1e9).round());
    Future<List<(int, int)>> clean(
      String algorithm,
      int pageSize,
    ) async {
      final run =
          await DerivedGeometryService(harness.repository, pageSize: pageSize)
              .derive(
        owner: owner,
        trackId: trackId,
        request: DerivedGeometryRequest(algorithm: algorithm),
      );
      final cleaned =
          await harness.repository.derivedCoordinatesForSourcePoints(
        owner: owner,
        trackId: trackId,
        runId: run.id,
        sourcePointIds: raw.map((point) => point.id),
      );
      return <(int, int)>[
        for (final point in raw)
          stored(cleaned[point.id]!.latitude, cleaned[point.id]!.longitude),
      ];
    }

    expect(
      await clean(DerivedGeometryAlgorithm.uncertaintyWeightedSmoothing, 300),
      <(int, int)>[
        for (final point
            in const UncertaintyWeightedRouteSmoother().smooth(raw))
          stored(point.latitude, point.longitude),
      ],
    );
    final withStops =
        await clean(DerivedGeometryAlgorithm.stopAwareRouteCleaning, 300);
    expect(
      withStops,
      await clean(DerivedGeometryAlgorithm.stopAwareRouteCleaning, 1000),
    );
    expect(withStops.sublist(820, 1140).toSet(), hasLength(1));
    await harness.repository.close();
  });
}

final class _NoWriter implements ExportFileWriter {
  @override
  Future<void> delete(String path) async {}

  @override
  Future<String> write({
    required String fileName,
    required String contents,
    String? mimeType,
  }) async =>
      fileName;
}
