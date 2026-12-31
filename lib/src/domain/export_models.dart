import 'derived_geometry.dart';
import 'route_geometry.dart';
import 'trip.dart';

enum TrackExportFormat { geoJson, kml, gpx }

final class TrackExportOptions {
  const TrackExportOptions({
    this.includePointProperties = true,
    this.includeRejectedPoints = false,
    this.includeActivityMetadata = true,
    this.useUtcTimestamps = true,
    this.allowIncompleteTrackSnapshot = false,
    this.includeGeoJsonPointFeatures = false,
    this.includeDiagnosticProperties = false,
    this.includeStops = true,
    this.geometry = const TrackGeometrySelection.raw(),
    this.geometryContinuity = RouteGeometryContinuity.preserveEvidenceSegments,
  });

  final bool includePointProperties;
  final bool includeRejectedPoints;
  final bool includeActivityMetadata;
  final bool useUtcTimestamps;
  final bool allowIncompleteTrackSnapshot;
  final bool includeGeoJsonPointFeatures;

  /// Adds coordinate-free diagnostic fields to GeoJSON point features and GPX
  /// `fbl:` extensions: vertical accuracy, Doppler speed and heading with
  /// their accuracies, provider, native sampling profile, activity source,
  /// raw type, evidence state and age, native receipt delay, and quality
  /// policy version. Off by default, so default exports are unchanged.
  final bool includeDiagnosticProperties;

  /// Writes the route's recorded stops: GeoJSON Point features with
  /// `featureType: stop`, GPX waypoints and KML placemarks, each with its
  /// start, end and duration. On by default; routes without stop records
  /// export exactly as before.
  final bool includeStops;

  /// Coordinates to export. Raw evidence is the default; derived geometry is
  /// selected only by its immutable run identifier.
  final TrackGeometrySelection geometry;

  /// Presentation topology. Raw evidence boundaries remain the default.
  final RouteGeometryContinuity geometryContinuity;
}

final class TrackExportResult {
  const TrackExportResult({
    required this.trackId,
    required this.format,
    required this.fileName,
    required this.mimeType,
    required this.path,
    required this.pointCount,
    required this.segmentCount,
    this.gapCount = 0,
    this.inferredConnectorCount = 0,
    this.geometryContinuity = RouteGeometryContinuity.preserveEvidenceSegments,
    int? sourceSegmentCount,
    int? geometryPartCount,
  })  : sourceSegmentCount = sourceSegmentCount ?? segmentCount,
        geometryPartCount = geometryPartCount ?? segmentCount;

  final String trackId;
  final TrackExportFormat format;
  final String fileName;
  final String mimeType;
  final String path;
  final int pointCount;
  final int segmentCount;
  final int sourceSegmentCount;
  final int geometryPartCount;
  final int gapCount;
  final int inferredConnectorCount;
  final RouteGeometryContinuity geometryContinuity;
}

final class TrackExportArtifact {
  const TrackExportArtifact({
    required this.trackId,
    required this.format,
    required this.fileName,
    required this.mimeType,
    required this.contents,
    required this.pointCount,
    required this.segmentCount,
    this.gapCount = 0,
    this.inferredConnectorCount = 0,
    this.geometryContinuity = RouteGeometryContinuity.preserveEvidenceSegments,
    int? sourceSegmentCount,
    int? geometryPartCount,
  })  : sourceSegmentCount = sourceSegmentCount ?? segmentCount,
        geometryPartCount = geometryPartCount ?? segmentCount;

  final String trackId;
  final TrackExportFormat format;
  final String fileName;
  final String mimeType;
  final String contents;
  final int pointCount;
  final int segmentCount;
  final int sourceSegmentCount;
  final int geometryPartCount;
  final int gapCount;
  final int inferredConnectorCount;
  final RouteGeometryContinuity geometryContinuity;

  TrackExportResult toResult(String path) => TrackExportResult(
        trackId: trackId,
        format: format,
        fileName: fileName,
        mimeType: mimeType,
        path: path,
        pointCount: pointCount,
        segmentCount: segmentCount,
        sourceSegmentCount: sourceSegmentCount,
        geometryPartCount: geometryPartCount,
        gapCount: gapCount,
        inferredConnectorCount: inferredConnectorCount,
        geometryContinuity: geometryContinuity,
      );
}

/// Request for a bounded V2 export operation.
final class TrackExportRequest {
  const TrackExportRequest({
    required this.trackId,
    required this.format,
    this.fileName,
    this.options = const TrackExportOptions(),
  });

  final String trackId;
  final TrackExportFormat format;
  final String? fileName;
  final TrackExportOptions options;
}

/// A committed V2 destination with one durable access handle.
final class TrackExportDestination {
  factory TrackExportDestination({
    required String displayName,
    required String mimeType,
    Uri? contentUri,
    String? localFilePath,
    String? displayPath,
    required bool userVisible,
  }) {
    if (displayName.trim().isEmpty || mimeType.trim().isEmpty) {
      throw ArgumentError('Export destination metadata cannot be empty.');
    }
    if ((contentUri == null) == (localFilePath == null)) {
      throw ArgumentError(
        'Exactly one durable content URI or local path is required.',
      );
    }
    if (localFilePath?.trim().isEmpty ?? false) {
      throw ArgumentError.value(localFilePath, 'localFilePath');
    }
    if (contentUri != null && !contentUri.hasScheme) {
      throw ArgumentError.value(contentUri, 'contentUri');
    }
    return TrackExportDestination._(
      displayName: displayName,
      mimeType: mimeType,
      contentUri: contentUri,
      localFilePath: localFilePath,
      displayPath: displayPath,
      userVisible: userVisible,
    );
  }

  const TrackExportDestination._({
    required this.displayName,
    required this.mimeType,
    required this.contentUri,
    required this.localFilePath,
    required this.displayPath,
    required this.userVisible,
  });

  final String displayName;
  final String mimeType;
  final Uri? contentUri;
  final String? localFilePath;

  /// Informational user-facing location. Never open this value as a file.
  final String? displayPath;
  final bool userVisible;

  factory TrackExportDestination.fromMap(Map<Object?, Object?> map) {
    final displayName = map['displayName'] as String?;
    final mimeType = map['mimeType'] as String?;
    final rawContentUri = map['contentUri'] as String?;
    final rawLocalFilePath = map['localFilePath'] as String?;
    final localFilePath = rawLocalFilePath == null || rawLocalFilePath.isEmpty
        ? null
        : rawLocalFilePath;
    final contentUri = rawContentUri == null || rawContentUri.isEmpty
        ? null
        : Uri.tryParse(rawContentUri);
    if (displayName == null ||
        displayName.isEmpty ||
        mimeType == null ||
        mimeType.isEmpty ||
        (contentUri == null) == (localFilePath == null)) {
      throw const FormatException(
        'Export destination requires metadata and exactly one access handle.',
      );
    }
    return TrackExportDestination(
      displayName: displayName,
      mimeType: mimeType,
      contentUri: contentUri,
      localFilePath: localFilePath,
      displayPath: map['displayPath'] as String?,
      userVisible: map['userVisible'] as bool? ?? false,
    );
  }
}

/// Progress emitted between bounded export chunks.
final class TrackExportProgress {
  const TrackExportProgress({
    required this.pointsWritten,
    required this.bytesWritten,
  });

  final int pointsWritten;
  final int bytesWritten;
}

/// Result of a V2 export with a share-safe destination abstraction.
final class TrackExportResultV2 {
  const TrackExportResultV2({
    required this.managedExportId,
    required this.trackId,
    required this.format,
    required this.destination,
    required this.byteLength,
    required this.pointCount,
    required this.segmentCount,
    this.gapCount = 0,
    this.inferredConnectorCount = 0,
    this.geometryContinuity = RouteGeometryContinuity.preserveEvidenceSegments,
    int? sourceSegmentCount,
    int? geometryPartCount,
  })  : sourceSegmentCount = sourceSegmentCount ?? segmentCount,
        geometryPartCount = geometryPartCount ?? segmentCount;

  /// Owner-scoped canonical inventory identifier for this artifact.
  final String managedExportId;
  final String trackId;
  final TrackExportFormat format;
  final TrackExportDestination destination;
  final int byteLength;
  final int pointCount;
  final int segmentCount;
  final int sourceSegmentCount;
  final int geometryPartCount;
  final int gapCount;
  final int inferredConnectorCount;
  final RouteGeometryContinuity geometryContinuity;
}

/// Cancellable V2 export handle.
abstract interface class TrackExportOperation {
  Stream<TrackExportProgress> get progress;
  Future<TrackExportResultV2> get result;
  Future<void> cancel();
}

/// A local cache copy prepared for a host sharing package.
abstract interface class PreparedTrackShareFile {
  String get path;
  String get mimeType;
  String get displayName;
  Future<void> delete();
}

/// Optional facade capability for V2 export and share preparation.
abstract interface class TrackingExportController {
  Future<TrackExportOperation> exportTrackV2(TrackExportRequest request);

  Future<PreparedTrackShareFile> prepareExportForSharing(
    TrackExportResultV2 result,
  );
}

/// Files for a share sheet, and removing files `exportTrack` and
/// `exportTrip` wrote.
abstract interface class TrackingExportFilesController {
  /// Writes a route into the app's cache, ready for the host's sharing
  /// package. Nothing is left in the phone's downloads; delete the file once
  /// it is shared.
  Future<PreparedTrackShareFile> prepareTrackForSharing({
    required String trackId,
    required TrackExportFormat format,
    TrackExportOptions options = const TrackExportOptions(),
    String? fileName,
  });

  /// [prepareTrackForSharing] for a whole Trip.
  Future<PreparedTrackShareFile> prepareTripForSharing({
    required String tripId,
    required TrackExportFormat format,
    TrackExportOptions options = const TrackExportOptions(),
    String? fileName,
    MultiDayRoutePresentation? routePresentationOverride,
  });

  /// Deletes the file `exportTrack` wrote. Android finds it by its name, so
  /// delete a [result] once: a newer export may have the same name by then.
  Future<void> deleteExport(TrackExportResult result);

  /// Deletes the file `exportTrip` wrote; see [deleteExport].
  Future<void> deleteTripExport(TripExportResult result);
}

/// Owner-scoped package-managed export visible to cleanup/privacy workflows.
final class ManagedTrackExport {
  const ManagedTrackExport({
    required this.id,
    required this.trackId,
    required this.format,
    required this.state,
    required this.destination,
    required this.createdAt,
    this.deletedAt,
  });

  final String id;
  final String trackId;
  final TrackExportFormat format;
  final String state;
  final TrackExportDestination? destination;
  final DateTime createdAt;
  final DateTime? deletedAt;
}

final class ManagedExportDeletionReport {
  const ManagedExportDeletionReport({
    required this.exportId,
    required this.status,
    required this.artifactRemoved,
  });

  final String exportId;
  final String status;
  final bool artifactRemoved;
}

abstract interface class TrackingManagedExportController {
  Future<List<ManagedTrackExport>> listManagedExports(String trackId);

  Future<ManagedExportDeletionReport> deleteManagedExport(String exportId);
}
