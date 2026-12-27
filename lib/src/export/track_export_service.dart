import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:flutter/services.dart';
import 'package:path/path.dart' as path_util;
import 'package:uuid/uuid.dart';

import '../application/route_geometry_assembler.dart';
import '../domain/activity_snapshot.dart';
import '../domain/derived_geometry.dart';
import '../domain/export_models.dart';
import '../domain/route_geometry.dart';
import '../domain/track.dart';
import '../domain/track_point.dart';
import '../domain/tracking_continuity.dart';
import '../domain/tracking_error.dart';
import '../storage/track_repository.dart';
import 'export_diagnostics.dart';
import 'export_files.dart';
import 'export_folder.dart';
import 'export_stops.dart';
import 'export_summary.dart';
import 'xml_document_builder.dart';

abstract interface class ExportFileWriter {
  Future<String> write({
    required String fileName,
    required String contents,
    String? mimeType,
  });

  Future<void> delete(String path);
}

/// Writes exports to a user-visible folder.
///
/// Android uses MediaStore so files appear in
/// `Download/flutter_background_location` without broad storage permissions.
/// iOS has no shared Downloads folder, so it writes to
/// `Documents/flutter_background_location`, which the Files app shows when the
/// host sets `UIFileSharingEnabled` and `LSSupportsOpeningDocumentsInPlace`.
/// Backups of the phone skip that folder unless [includeInBackup].
final class PublicDownloadsExportWriter implements ExportFileWriter {
  PublicDownloadsExportWriter({
    this.directoryName = 'flutter_background_location',
    this.includeInBackup = false,
    MethodChannel? methodChannel,
  }) : _methodChannel = methodChannel ?? const MethodChannel(_methodsName);

  static const String _methodsName = 'flutter_background_location/methods';

  final String directoryName;
  final bool includeInBackup;
  final MethodChannel _methodChannel;

  @override
  Future<String> write({
    required String fileName,
    required String contents,
    String? mimeType,
  }) async {
    final safeName = sanitizeExportFileName(fileName);
    if (Platform.isAndroid) {
      final path = await callExport<String>(
        _methodChannel,
        'exportToDownloads',
        <String, Object?>{
          'directoryName': directoryName,
          'fileName': safeName,
          'mimeType': mimeType ?? 'application/octet-stream',
          'contents': contents,
        },
      );
      if (path == null || path.isEmpty) {
        throw const TrackingExportException(
          code: 'export_failed',
          message: 'Android export did not return a destination path.',
        );
      }
      return path;
    }

    final directory = await _folder();
    return FileSystemExportWriter(directory.path).write(
      fileName: safeName,
      contents: contents,
      mimeType: mimeType,
    );
  }

  @override
  Future<void> delete(String exportPath) async {
    if (Platform.isAndroid) {
      await callExport<Object?>(
        _methodChannel,
        'deleteDownloadExport',
        <String, Object?>{
          'directoryName': directoryName,
          'fileName': sanitizeExportFileName(path_util.basename(exportPath)),
        },
      );
      return;
    }

    final directory = await _folder();
    await FileSystemExportWriter(directory.path)
        .delete(currentExportPath(exportPath, directory));
  }

  Future<Directory> _folder() => exportFolder(
        directoryName,
        channel: _methodChannel,
        includeInBackup: includeInBackup,
      );
}

final class FileSystemExportWriter implements ExportFileWriter {
  FileSystemExportWriter(this.directoryPath);

  final String directoryPath;

  @override
  Future<String> write({
    required String fileName,
    required String contents,
    String? mimeType,
  }) async {
    final directory = Directory(directoryPath);
    await directory.create(recursive: true);
    await deleteUnfinishedExports(directory);
    final safeName = sanitizeExportFileName(fileName);
    final temporary = File(
      path_util.join(directory.path, '$safeName.${const Uuid().v4()}.tmp'),
    );
    try {
      await temporary.writeAsString(
        contents,
        encoding: utf8,
        flush: true,
      );
      return moveToFreeName(temporary, directory.path, safeName).path;
    } finally {
      if (await temporary.exists()) await temporary.delete();
    }
  }

  @override
  Future<void> delete(String exportPath) async {
    final root = path_util.normalize(path_util.absolute(directoryPath));
    final candidate = path_util.normalize(path_util.absolute(exportPath));
    if (!path_util.isWithin(root, candidate)) {
      throw ArgumentError.value(exportPath, 'path', 'Not an export path');
    }
    final file = File(candidate);
    if (await file.exists()) await file.delete();
  }
}

final class TrackExportService {
  TrackExportService({required this.repository, required this.fileWriter});

  final TrackRepository repository;
  final ExportFileWriter fileWriter;

  /// Writes [trackId] as [format].
  ///
  /// With [bundle], renders that already loaded bundle instead of reading the
  /// raw route, such as derived coordinates an owner-scoped caller loaded for
  /// a derived [TrackExportOptions.geometry].
  Future<TrackExportResult> exportTrack({
    required String trackId,
    required TrackExportFormat format,
    TrackExportOptions options = const TrackExportOptions(),
    String? fileName,
    TrackBundle? bundle,
  }) async {
    final artifact = await renderTrack(
      trackId: trackId,
      format: format,
      options: options,
      bundle: bundle,
    );
    final exportName = resolveExportFileName(
      format: format,
      fallbackFileName: artifact.fileName,
      requestedFileName: fileName,
    );
    final path = await fileWriter.write(
      fileName: exportName,
      contents: artifact.contents,
      mimeType: artifact.mimeType,
    );
    return TrackExportResult(
      trackId: artifact.trackId,
      format: artifact.format,
      fileName: path_util.basename(path),
      mimeType: artifact.mimeType,
      path: path,
      pointCount: artifact.pointCount,
      segmentCount: artifact.segmentCount,
      sourceSegmentCount: artifact.sourceSegmentCount,
      geometryPartCount: artifact.geometryPartCount,
      gapCount: artifact.gapCount,
      inferredConnectorCount: artifact.inferredConnectorCount,
      geometryContinuity: artifact.geometryContinuity,
    );
  }

  /// Renders [trackId] as [format]; see [exportTrack] for [bundle].
  Future<TrackExportArtifact> renderTrack({
    required String trackId,
    required TrackExportFormat format,
    TrackExportOptions options = const TrackExportOptions(),
    TrackBundle? bundle,
  }) async {
    if (options.geometry is DerivedTrackGeometry &&
        options.includeRejectedPoints) {
      throw const TrackingStorageException(
        code: 'derived_geometry_rejected_points_unsupported',
        message: 'Derived exports cannot include rejected raw points.',
      );
    }
    if (options.geometry is DerivedTrackGeometry && bundle == null) {
      throw const TrackingStorageException(
        code: 'derived_geometry_requires_v2_export',
        message: 'Use owner-scoped exportTrackV2 for derived geometry.',
      );
    }
    bundle ??= await repository.loadTrackBundle(trackId);
    if (bundle.track.status != TrackStatus.completed &&
        !options.allowIncompleteTrackSnapshot) {
      throw TrackingStorageException(
        code: 'export_track_incomplete',
        message: 'Only completed routes can be exported by default.',
        trackId: bundle.track.id,
      );
    }
    final continuityRepository = repository is ContinuityTrackRepository
        ? repository as ContinuityTrackRepository
        : null;
    final legacyRepository = repository is LegacyGapEvidenceRepository
        ? repository as LegacyGapEvidenceRepository
        : null;
    final report = const RouteGeometryAssembler().assemble(
      sourceParts: bundle.segments.map(
        (source) => RouteGeometrySourcePart(
          legNumber: 1,
          segment: source.segment,
          points: source.points,
          legacyAutomaticGapEligible: false,
        ),
      ),
      gaps: await continuityRepository?.listContinuityGaps(trackId) ??
          const <TrackingContinuityGap>[],
      continuity: options.geometryContinuity,
    );
    final safeLegacyAfterIds =
        await legacyRepository?.safeLegacyAutomaticAfterSegmentIds(trackId) ??
            const <String>{};
    final resolvedReport = safeLegacyAfterIds.isEmpty
        ? report
        : const RouteGeometryAssembler().assemble(
            sourceParts: bundle.segments.map(
              (source) => RouteGeometrySourcePart(
                legNumber: 1,
                segment: source.segment,
                points: source.points,
                legacyAutomaticGapEligible:
                    safeLegacyAfterIds.contains(source.segment.id),
              ),
            ),
            gaps: await continuityRepository?.listContinuityGaps(trackId) ??
                const <TrackingContinuityGap>[],
            continuity: options.geometryContinuity,
          );
    return renderAssembledAsync(
      bundle: bundle,
      format: format,
      options: options,
      report: resolvedReport,
    );
  }

  /// Encodes a caller-assembled route while reusing the canonical formatters.
  ///
  /// This is primarily used by combined multi-day Trip export. The supplied
  /// [report] is presentation geometry; [bundle] remains immutable evidence.
  TrackExportArtifact renderAssembledBundle({
    required TrackBundle bundle,
    required TrackExportFormat format,
    required TrackExportOptions options,
    required RouteGeometryReport report,
  }) =>
      _render(bundle, format, options, report);

  /// Like [renderAssembledBundle], but a long route (2,000 points or more)
  /// is encoded on a background isolate, so building a large document does
  /// not hold up the UI. The result is identical either way; reading the
  /// route and writing the file stay with the caller.
  static Future<TrackExportArtifact> renderAssembledAsync({
    required TrackBundle bundle,
    required TrackExportFormat format,
    required TrackExportOptions options,
    required RouteGeometryReport report,
  }) async {
    final points = bundle.segments.fold<int>(
      0,
      (total, segment) => total + segment.points.length,
    );
    if (points < _backgroundRenderPointThreshold) {
      return _render(bundle, format, options, report);
    }
    return Isolate.run(() => _render(bundle, format, options, report));
  }

  static const _backgroundRenderPointThreshold = 2000;

  static TrackExportArtifact _render(
    TrackBundle bundle,
    TrackExportFormat format,
    TrackExportOptions options,
    RouteGeometryReport report,
  ) =>
      switch (format) {
        TrackExportFormat.geoJson => _geoJson(bundle, options, report),
        TrackExportFormat.kml => _kml(bundle, options, report),
        TrackExportFormat.gpx => _gpx(bundle, options, report),
      };

  Future<void> deleteExport(TrackExportResult result) =>
      fileWriter.delete(result.path);

  static TrackExportArtifact _geoJson(
    TrackBundle bundle,
    TrackExportOptions options,
    RouteGeometryReport report,
  ) {
    final selectedSegmentPoints = _selectedSegments(bundle, options);
    final segmentPoints = report.parts
        .map((part) => part.points.where(_hasValidCoordinate).toList())
        .toList(growable: false);
    final lines = segmentPoints
        .where((points) => points.length >= 2)
        .map(
          (points) => points
              .map(
                (point) => <double>[
                  point.longitude,
                  point.latitude,
                  if (point.altitude?.isFinite ?? false) point.altitude!,
                ],
              )
              .toList(growable: false),
        )
        .toList(growable: false);
    final features = <Map<String, Object?>>[
      <String, Object?>{
        'type': 'Feature',
        'properties': _trackProperties(bundle, options, report),
        'geometry': _geoJsonRouteGeometry(lines),
      },
    ];
    for (final connector in report.inferredConnectors) {
      features.add(<String, Object?>{
        'type': 'Feature',
        'properties': <String, Object?>{
          'featureType': 'inferredConnector',
          'beforePointId': connector.beforePointId,
          'afterPointId': connector.afterPointId,
          'cause': connector.cause.name,
          'durationMs': connector.duration.inMilliseconds,
          'straightLineDistanceMeters': connector.straightLineDistanceMeters,
          'excludedFromMeasuredDistance': true,
        },
        'geometry': null,
      });
    }
    if (options.includeStops) {
      for (final stop in bundle.stops) {
        features.add(
          stopGeoJsonFeature(stop, (time) => _formatTime(time, options)),
        );
      }
    }
    if (options.includeGeoJsonPointFeatures) {
      for (final points in selectedSegmentPoints) {
        for (final point in points) {
          final hasCoordinate = _hasValidCoordinate(point);
          features.add(<String, Object?>{
            'type': 'Feature',
            'properties': _pointProperties(point, options),
            'geometry': hasCoordinate
                ? <String, Object?>{
                    'type': 'Point',
                    'coordinates': <double>[
                      point.longitude,
                      point.latitude,
                      if (point.altitude?.isFinite ?? false) point.altitude!,
                    ],
                  }
                : null,
          });
        }
      }
    }
    final contents = const JsonEncoder.withIndent('  ').convert(
      <String, Object?>{'type': 'FeatureCollection', 'features': features},
    );
    return _artifact(
      bundle,
      TrackExportFormat.geoJson,
      'application/geo+json',
      'geojson',
      contents,
      selectedSegmentPoints,
      report,
    );
  }

  static Map<String, Object?>? _geoJsonRouteGeometry(
    List<List<List<double>>> lines,
  ) {
    if (lines.isEmpty) return null;
    if (lines.length == 1) {
      return <String, Object?>{
        'type': 'LineString',
        'coordinates': lines.single,
      };
    }
    return <String, Object?>{
      'type': 'MultiLineString',
      'coordinates': lines,
    };
  }

  static TrackExportArtifact _kml(
    TrackBundle bundle,
    TrackExportOptions options,
    RouteGeometryReport report,
  ) {
    final selectedSegmentPoints = _selectedSegments(bundle, options);
    final segmentPoints = report.parts
        .map((part) => part.points.where(_hasValidCoordinate).toList())
        .toList(growable: false);
    final builder = XmlDocumentBuilder();
    builder.processing('xml', 'version="1.0" encoding="UTF-8"');
    builder.element(
      'kml',
      attributes: <String, String>{
        'xmlns': 'http://www.opengis.net/kml/2.2',
      },
      nest: () {
        builder.element('Document', nest: () {
          builder.element('name', nest: _trackName(bundle.track));
          builder.element('ExtendedData', nest: () {
            builder.element(
              'Data',
              attributes: const <String, String>{'name': 'geometrySource'},
              nest: () =>
                  builder.element('value', nest: _geometrySource(options)),
            );
            builder.element(
              'Data',
              attributes: const <String, String>{'name': 'geometryContinuity'},
              nest: () => builder.element(
                'value',
                nest: report.continuity.name,
              ),
            );
            for (final MapEntry(:key, :value) in routeSummaryFields(
              bundle.summary,
              evidence: exportsEvidence(bundle.track),
            ).entries) {
              builder.element(
                'Data',
                attributes: <String, String>{'name': key},
                nest: () => builder.element('value', nest: '$value'),
              );
            }
          });
          for (var index = 0; index < segmentPoints.length; index += 1) {
            final points = segmentPoints[index];
            if (points.length >= 2) {
              builder.element('Placemark', nest: () {
                builder.element('name', nest: 'Segment ${index + 1}');
                _kmlExtendedData(builder, index + 1, points);
                builder.element('LineString', nest: () {
                  builder.element('tessellate', nest: '1');
                  builder.element(
                    'coordinates',
                    nest: points.map(_kmlCoordinate).join('\n'),
                  );
                });
              });
            } else if (points.length == 1) {
              final point = points.single;
              builder.element('Placemark', nest: () {
                builder.element('name', nest: 'Segment ${index + 1} point');
                _kmlExtendedData(builder, index + 1, points);
                builder.element('Point', nest: () {
                  builder.element('coordinates', nest: _kmlCoordinate(point));
                });
              });
            }
          }
          for (final connector in report.inferredConnectors) {
            builder.element('Placemark', nest: () {
              builder.element('name', nest: 'Inferred route connector');
              builder.element('ExtendedData', nest: () {
                for (final entry in <String, String>{
                  'cause': connector.cause.name,
                  'beforePointId': connector.beforePointId,
                  'afterPointId': connector.afterPointId,
                  'durationMs': connector.duration.inMilliseconds.toString(),
                  'straightLineDistanceMeters':
                      connector.straightLineDistanceMeters.toString(),
                  'excludedFromMeasuredDistance': 'true',
                }.entries) {
                  builder.element(
                    'Data',
                    attributes: <String, String>{'name': entry.key},
                    nest: () => builder.element('value', nest: entry.value),
                  );
                }
              });
            });
          }
          if (options.includeStops) {
            for (final stop in bundle.stops) {
              final fields =
                  stopExportFields(stop, (time) => _formatTime(time, options));
              builder.element('Placemark', nest: () {
                builder.element('name', nest: 'Stop');
                builder.element('description', nest: stopDescription(stop));
                builder.element('TimeSpan', nest: () {
                  builder.element('begin', nest: fields['startedAt']);
                  if (fields['endedAt'] case final endedAt?) {
                    builder.element('end', nest: endedAt);
                  }
                });
                builder.element('ExtendedData', nest: () {
                  for (final MapEntry(:key, :value) in fields.entries) {
                    builder.element(
                      'Data',
                      attributes: <String, String>{'name': key},
                      nest: () => builder.element('value', nest: '$value'),
                    );
                  }
                });
                builder.element('Point', nest: () {
                  builder.element(
                    'coordinates',
                    nest: '${_coordinate(stop.longitude)},'
                        '${_coordinate(stop.latitude)}',
                  );
                });
              });
            }
          }
        });
      },
    );
    final contents = builder.buildDocument().toXmlString(pretty: true);
    return _artifact(
      bundle,
      TrackExportFormat.kml,
      'application/vnd.google-earth.kml+xml',
      'kml',
      contents,
      selectedSegmentPoints,
      report,
    );
  }

  static TrackExportArtifact _gpx(
    TrackBundle bundle,
    TrackExportOptions options,
    RouteGeometryReport report,
  ) {
    final selectedSegmentPoints = _selectedSegments(bundle, options);
    final segmentPoints = report.parts
        .map((part) => part.points.where(_hasValidCoordinate).toList())
        .toList(growable: false);
    final builder = XmlDocumentBuilder();
    builder.processing('xml', 'version="1.0" encoding="UTF-8"');
    builder.element(
      'gpx',
      attributes: <String, String>{
        // Namespaces first: every version of the xml package keeps this order.
        'xmlns': 'http://www.topografix.com/GPX/1/1',
        'xmlns:fbl':
            'https://github.com/flutter-background-location/extensions/1',
        'xmlns:xsi': 'http://www.w3.org/2001/XMLSchema-instance',
        'version': '1.1',
        'creator': 'flutter_background_location',
        'xsi:schemaLocation': 'http://www.topografix.com/GPX/1/1 '
            'http://www.topografix.com/GPX/1/1/gpx.xsd',
      },
      nest: () {
        builder.element('metadata', nest: () {
          builder.element('name', nest: _trackName(bundle.track));
          builder.element(
            'time',
            nest: _formatTime(bundle.track.startedAt, options),
          );
          builder.element('desc', nest: report.continuity.name);
          final summary = routeSummaryFields(
            bundle.summary,
            evidence: exportsEvidence(bundle.track),
          );
          if (summary.isNotEmpty) {
            builder.element('extensions', nest: () {
              for (final MapEntry(:key, :value) in summary.entries) {
                builder.element('fbl:$key', nest: '$value');
              }
            });
          }
        });
        if (options.includeStops) {
          // GPX 1.1 orders waypoints before tracks.
          for (final stop in bundle.stops) {
            final fields =
                stopExportFields(stop, (time) => _formatTime(time, options));
            builder.element(
              'wpt',
              attributes: <String, String>{
                'lat': _coordinate(stop.latitude),
                'lon': _coordinate(stop.longitude),
              },
              nest: () {
                builder.element('time', nest: fields['startedAt']);
                builder.element('name', nest: 'Stop');
                builder.element('desc', nest: stopDescription(stop));
                builder.element('type', nest: 'stop');
                builder.element('extensions', nest: () {
                  for (final MapEntry(:key, :value) in fields.entries) {
                    if (key == 'featureType') continue;
                    builder.element('fbl:$key', nest: '$value');
                  }
                });
              },
            );
          }
        }
        builder.element('trk', nest: () {
          builder.element('name', nest: _trackName(bundle.track));
          if (report.inferredConnectors.isNotEmpty) {
            builder.element('extensions', nest: () {
              builder.element(
                'fbl:geometryContinuity',
                nest: report.continuity.name,
              );
              for (final connector in exportsEvidence(bundle.track)
                  ? report.inferredConnectors
                  : const <InferredRouteConnector>[]) {
                builder.element('fbl:gap', attributes: <String, String>{
                  'cause': connector.cause.name,
                  'beforePointId': connector.beforePointId,
                  'afterPointId': connector.afterPointId,
                  'durationMs': connector.duration.inMilliseconds.toString(),
                  'straightLineDistanceMeters':
                      connector.straightLineDistanceMeters.toString(),
                  'excludedFromMeasuredDistance': 'true',
                });
              }
            });
          }
          for (final points in segmentPoints) {
            builder.element('trkseg', nest: () {
              for (final point in points) {
                builder.element(
                  'trkpt',
                  attributes: <String, String>{
                    'lat': _coordinate(point.latitude),
                    'lon': _coordinate(point.longitude),
                  },
                  nest: () {
                    if (point.altitude?.isFinite ?? false) {
                      builder.element('ele', nest: point.altitude.toString());
                    }
                    builder.element(
                      'time',
                      nest: _formatTime(point.capturedAt, options),
                    );
                    if (options.includePointProperties) {
                      builder.element('extensions', nest: () {
                        builder.element(
                          'fbl:sequence',
                          nest: point.sequence.toString(),
                        );
                        builder.element(
                          'fbl:mockAssessment',
                          nest: point.mockAssessment.name,
                        );
                        if (options.includeActivityMetadata) {
                          builder.element(
                            'fbl:activity',
                            nest: point.activityType.value,
                          );
                          builder.element(
                            'fbl:activityConfidence',
                            nest: point.activityConfidence.toString(),
                          );
                        }
                        if (options.includeDiagnosticProperties) {
                          for (final MapEntry(:key, :value)
                              in diagnosticPointProperties(point).entries) {
                            builder.element('fbl:$key', nest: '$value');
                          }
                        }
                      });
                    }
                  },
                );
              }
            });
          }
        });
      },
    );
    final contents = builder.buildDocument().toXmlString(pretty: true);
    return _artifact(
      bundle,
      TrackExportFormat.gpx,
      'application/gpx+xml',
      'gpx',
      contents,
      selectedSegmentPoints,
      report,
    );
  }

  static List<List<TrackPoint>> _selectedSegments(
    TrackBundle bundle,
    TrackExportOptions options,
  ) =>
      bundle.segments
          .map(
            (segment) => segment.points
                .where(
                    (point) => point.accepted || options.includeRejectedPoints)
                .toList(growable: false),
          )
          .toList(growable: false);

  static bool _hasValidCoordinate(TrackPoint point) =>
      point.latitude.isFinite &&
      point.longitude.isFinite &&
      point.latitude >= -90 &&
      point.latitude <= 90 &&
      point.longitude >= -180 &&
      point.longitude <= 180;

  static Map<String, Object?> _trackProperties(
    TrackBundle bundle,
    TrackExportOptions options,
    RouteGeometryReport report,
  ) {
    final track = bundle.track;
    final evidence = exportsEvidence(track);
    return <String, Object?>{
      'trackId': track.id,
      'routeId': track.routeId,
      'startedAt': track.startedAt.toUtc().toIso8601String(),
      'completedAt': track.endedAt?.toUtc().toIso8601String(),
      'status': track.status.name,
      'segmentCount': track.segmentCount,
      'acceptedPointCount': track.acceptedPointCount,
      if (evidence) 'rejectedPointCount': track.rejectedPointCount,
      'distanceMeters': _distanceMeters(bundle, options),
      'geometrySource': _geometrySource(options),
      'geometryContinuity': report.continuity.name,
      'sourceSegmentCount': report.sourceSegmentCount,
      'geometryPartCount': report.geometryPartCount,
      if (evidence) 'gapCount': report.gapCount,
      'inferredConnectorCount': report.inferredConnectorCount,
      'hasInferredConnectors': report.hasInferredConnectors,
      ...routeSummaryFields(bundle.summary, evidence: evidence),
    };
  }

  /// `raw`, or `derived:<run-id>` for a derived-geometry export.
  static String _geometrySource(TrackExportOptions options) =>
      switch (options.geometry) {
        DerivedTrackGeometry(:final runId) => 'derived:$runId',
        _ => 'raw',
      };

  /// The measured distance, or the derived geometry's own length.
  static double _distanceMeters(
    TrackBundle bundle,
    TrackExportOptions options,
  ) =>
      options.geometry is DerivedTrackGeometry
          ? acceptedPathMeters(bundle)
          : bundle.track.totalDistanceMeters;

  static Map<String, Object?> _pointProperties(
    TrackPoint point,
    TrackExportOptions options,
  ) =>
      <String, Object?>{
        'trackId': point.trackId,
        'segmentId': point.segmentId,
        'sequence': point.sequence,
        'capturedAt': _formatTime(point.capturedAt, options),
        'accuracy': point.horizontalAccuracy?.isFinite ?? false
            ? point.horizontalAccuracy
            : null,
        'mockAssessment': point.mockAssessment.name,
        'mockEvidence': point.mockEvidence,
        'accepted': point.accepted,
        'qualityFlags': point.qualityFlags,
        if (point.rejectionReason != null)
          'rejectionReason': point.rejectionReason,
        if (options.includeActivityMetadata) ...<String, Object?>{
          'activity': point.activityType.value,
          'activityConfidence': point.activityConfidence,
          'motionState': point.motionState.name,
        },
        if (options.includeDiagnosticProperties)
          ...diagnosticPointProperties(point),
      };

  static void _kmlExtendedData(
    XmlDocumentBuilder builder,
    int segmentNumber,
    List<TrackPoint> points,
  ) {
    builder.element('ExtendedData', nest: () {
      for (final entry in <String, String>{
        'segmentNumber': segmentNumber.toString(),
        'pointCount': points.length.toString(),
      }.entries) {
        builder.element(
          'Data',
          attributes: <String, String>{'name': entry.key},
          nest: () => builder.element('value', nest: entry.value),
        );
      }
    });
  }

  static String _kmlCoordinate(TrackPoint point) =>
      '${_coordinate(point.longitude)},${_coordinate(point.latitude)},'
      '${point.altitude?.isFinite ?? false ? point.altitude : 0}';

  static String _coordinate(double value) => value.toStringAsFixed(7);

  static String _formatTime(DateTime value, TrackExportOptions options) {
    if (options.useUtcTimestamps) return value.toUtc().toIso8601String();
    final local = value.toLocal();
    final offset = local.timeZoneOffset;
    final sign = offset.isNegative ? '-' : '+';
    final minutes = offset.inMinutes.abs();
    final hoursPart = (minutes ~/ 60).toString().padLeft(2, '0');
    final minutesPart = (minutes % 60).toString().padLeft(2, '0');
    return '${local.toIso8601String()}$sign$hoursPart:$minutesPart';
  }

  static TrackExportArtifact _artifact(
    TrackBundle bundle,
    TrackExportFormat format,
    String mimeType,
    String extension,
    String contents,
    List<List<TrackPoint>> segments,
    RouteGeometryReport report,
  ) {
    final name = defaultRouteExportName(bundle.track, extension);
    return TrackExportArtifact(
      trackId: bundle.track.id,
      format: format,
      fileName: name,
      mimeType: mimeType,
      contents: contents,
      pointCount: segments.fold<int>(0, (sum, points) => sum + points.length),
      segmentCount: segments.length,
      sourceSegmentCount: report.sourceSegmentCount,
      geometryPartCount: report.geometryPartCount,
      gapCount: report.gapCount,
      inferredConnectorCount: report.inferredConnectorCount,
      geometryContinuity: report.continuity,
    );
  }

  static String _trackName(Track track) =>
      track.routeId == null ? 'Track ${track.id}' : 'Route ${track.routeId}';
}

/// Default export name, using the route identifier when one is available.
String defaultRouteExportName(Track track, String extension) {
  final routeName = track.routeId?.trim();
  final base =
      routeName == null || routeName.isEmpty ? 'track_${track.id}' : routeName;
  final safe = base.replaceAll(RegExp(r'[\\/:*?"<>|\x00-\x1F]'), '_');
  try {
    return '${sanitizeExportFileName(safe)}.$extension';
  } on ArgumentError {
    return '${sanitizeExportFileName('track_${track.id}')}.$extension';
  }
}

String resolveExportFileName({
  required TrackExportFormat format,
  required String fallbackFileName,
  String? requestedFileName,
}) {
  final extension = _extensionForFormat(format);
  final fallback = sanitizeExportFileName(fallbackFileName);
  final requested = requestedFileName?.trim();
  if (requested == null || requested.isEmpty) return fallback;

  final safe = sanitizeExportFileName(requested);
  final currentExtension = path_util.extension(safe);
  if (currentExtension.toLowerCase() == extension) return safe;
  if (currentExtension.isEmpty) return '$safe$extension';
  return '${path_util.basenameWithoutExtension(safe)}$extension';
}

String sanitizeExportFileName(String fileName) {
  final sanitized = path_util
      .basename(fileName)
      .replaceAll(RegExp(r'[\\/:*?"<>|\x00-\x1F]'), '_')
      .trim()
      .replaceAll(RegExp(r'^[. ]+|[. ]+$'), '');
  if (sanitized.isEmpty || sanitized == '.' || sanitized == '..') {
    throw ArgumentError.value(fileName, 'fileName', 'Unsafe export file name');
  }
  return sanitized;
}

String _extensionForFormat(TrackExportFormat format) => switch (format) {
      TrackExportFormat.geoJson => '.geojson',
      TrackExportFormat.kml => '.kml',
      TrackExportFormat.gpx => '.gpx',
    };
