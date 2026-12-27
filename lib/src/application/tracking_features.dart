import '../domain/export_models.dart';
import '../domain/route_storage.dart';
import '../domain/track_stop.dart';
import '../domain/tracking_configuration_epoch.dart';
import '../domain/tracking_health.dart';
import '../domain/tracking_privacy.dart';
import 'derived_geometry_service.dart';
import 'route_detail_service.dart';
import 'route_map_service.dart';
import 'tracking_client.dart';

/// Everything an opened controller offers beyond recording, by name.
///
/// ```dart
/// final summary = await tracking.summaries.routeSummary(trackId);
/// final map = await tracking.maps.loadTripMap(tripId);
/// ```
///
/// Controllers from [TrackingClient.open] and [TrackingClient.openWithTrips]
/// have all of them. A controller of your own that lacks one throws an
/// [UnsupportedError] naming the interface to implement.
extension TrackingFeatures on Tracking {
  /// Distance, times, stops and steps of routes and Trips.
  TrackingSummaryController get summaries => _feature();

  /// Routes and Trips ready to draw on a map.
  TrackingMapController get maps => _feature();

  /// Where the user stayed.
  TrackingStopController get stops => _feature();

  /// Exports with progress and cancellation, and files to share.
  TrackingExportController get exports => _feature();

  /// Files for a share sheet, and removing files an export wrote.
  TrackingExportFilesController get exportFiles => _feature();

  /// The export files the package keeps for a route.
  TrackingManagedExportController get managedExports => _feature();

  /// Aborting, deleting and erasing routes.
  TrackingPrivacyController get privacy => _feature();

  /// How much the routes take up, deleting old ones, and erasing everything
  /// of a person.
  TrackingStorageController get storage => _feature();

  /// Health, the setup doctor and the support report, without coordinates.
  TrackingDiagnosticsController get diagnostics => _feature();

  /// Counts and accuracy of what was recorded, without coordinates.
  TrackingQualityController get quality => _feature();

  /// Cleaned and smoothed views of a route.
  TrackingGeometryController get geometry => _feature();

  /// New settings for the route that is being recorded.
  TrackingConfigurationController get liveConfig => _feature();

  T _feature<T extends Object>() {
    final Object controller = this;
    if (controller is T) return controller;
    throw UnsupportedError(
      '$runtimeType does not implement $T. Controllers from '
      'TrackingClient.open() do.',
    );
  }
}
