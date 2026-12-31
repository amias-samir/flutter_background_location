import 'dart:collection';

import 'tracking_privacy.dart';
import 'trip.dart';

/// What the recorded routes take up on this phone.
final class RouteStorageUse {
  const RouteStorageUse({
    required this.databaseBytes,
    required this.damagedCopyBytes,
    this.exportBytes,
    this.freeBytes,
  });

  /// The route database of every account on this phone, with its log.
  final int databaseBytes;

  /// The damaged database a new one replaced; it is deleted after 30 days.
  final int damagedCopyBytes;

  /// The export files in the export folder, or null when the phone did not
  /// say.
  final int? exportBytes;

  /// What the phone has free, or null when it did not say.
  ///
  /// Apple lets an app use this on the phone only: do not send it, or
  /// anything worked out from it, anywhere.
  final int? freeBytes;

  /// Everything the package stores, without the free space.
  int get totalBytes => databaseBytes + damagedCopyBytes + (exportBytes ?? 0);
}

/// Why [TrackingStorageController.deleteRoutesBefore] keeps a route.
abstract final class RouteKeptReasons {
  /// Its Trip can still be continued.
  static const notEnded = 'not_ended';

  /// Not everything of it was uploaded yet.
  static const notUploaded = 'not_uploaded';

  /// It has export files. Delete those first
  /// (`tracking.managedExports`), or the route itself
  /// (`tracking.privacy.deleteRecordedTrack`).
  static const hasExports = 'has_exports';
}

/// A route, or a Trip of several days, with the routes it consists of.
final class RouteCleanupItem {
  RouteCleanupItem({
    required this.trip,
    required Iterable<String> trackIds,
    this.keptBecause,
  }) : trackIds = List<String>.unmodifiable(trackIds);

  final Trip trip;
  final List<String> trackIds;

  /// One of [RouteKeptReasons], or null when it can be deleted.
  final String? keptBecause;
}

/// The routes from before a date, as a preview or as what was deleted.
final class RouteCleanup {
  RouteCleanup({
    required this.before,
    required this.deleted,
    required Iterable<RouteCleanupItem> items,
  })  : routes = UnmodifiableListView<RouteCleanupItem>(<RouteCleanupItem>[
          for (final item in items)
            if (item.keptBecause == null) item,
        ]),
        kept = UnmodifiableListView<RouteCleanupItem>(<RouteCleanupItem>[
          for (final item in items)
            if (item.keptBecause != null) item,
        ]);

  final DateTime before;

  /// Whether [routes] are gone; false in a preview.
  final bool deleted;

  /// What is deleted, the oldest first.
  final List<RouteCleanupItem> routes;

  /// What stays, and why ([RouteCleanupItem.keptBecause]).
  final List<RouteCleanupItem> kept;
}

/// How much the routes take up, and deleting what is no longer needed. The
/// package never deletes a route by itself.
///
/// ```dart
/// final old = DateTime.now().subtract(const Duration(days: 365));
/// final preview = await tracking.storage.previewRoutesBefore(old);
/// // Show preview.routes and preview.kept, then:
/// await tracking.storage.deleteRoutesBefore(old, confirmed: true);
/// ```
abstract interface class TrackingStorageController {
  /// What is stored on this phone, of every account.
  Future<RouteStorageUse> storageUse();

  /// What [deleteRoutesBefore] would delete and keep.
  Future<RouteCleanup> previewRoutesBefore(DateTime date);

  /// Deletes the signed-in person's routes that ended before [date].
  ///
  /// It keeps routes that are not uploaded, when the app uploads routes, that
  /// have export files, or whose Trip can still be continued; the answer
  /// lists them. Without [confirmed] it throws
  /// `destructive_action_not_confirmed`.
  Future<RouteCleanup> deleteRoutesBefore(
    DateTime date, {
    bool confirmed = false,
  });

  /// Deletes everything about the signed-in person from this phone, for a
  /// deleted account: a recording in progress, all routes and Trips, waiting
  /// uploads, export files and what is left of a damaged database. The
  /// routes of other people on this phone stay.
  ///
  /// Files a person moved or shared elsewhere, and exports by versions before
  /// 2.0.0, are not in the package's reach. When the report's status is
  /// `partial`, an artifact says what is left; the package goes on when it is
  /// opened again. Without [confirmed] it throws
  /// `destructive_action_not_confirmed`.
  Future<TrackErasureReport> eraseEverything({bool confirmed = false});
}
