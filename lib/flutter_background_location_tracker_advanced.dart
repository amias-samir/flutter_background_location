/// Advanced extension contracts for custom storage, native adapters, export
/// writers, and upload integrations.
///
/// Normal applications should import `flutter_background_location_tracker.dart`,
/// which this library contains. It adds the optional contracts the package's
/// own storage and phone implementations meet beyond those of 1.0.0, and the
/// records they exchange. An app never has to name them.
library;

export 'flutter_background_location_tracker.dart';
export 'src/domain/fix_quality.dart';
export 'src/domain/location_sample.dart';
export 'src/domain/route_review.dart';
export 'src/domain/stop_site.dart' show StopSiteAnchor;
export 'src/domain/track_stop.dart';
export 'src/export/track_export_service.dart';
export 'src/platform/tracker_adapter.dart';
export 'src/storage/track_repository.dart';
export 'src/storage/trip_repository.dart';
export 'src/upload/track_uploader.dart';
