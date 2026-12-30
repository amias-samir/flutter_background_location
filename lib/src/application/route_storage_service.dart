import 'package:path_provider/path_provider.dart';
import 'package:uuid/uuid.dart';

import '../domain/export_models.dart';
import '../domain/route_storage.dart';
import '../domain/tracking_error.dart';
import '../domain/tracking_privacy.dart';
import '../domain/tracking_start.dart';
import '../export/share_folder.dart';
import '../export/track_export_service.dart';
import '../platform/tracker_adapter.dart';
import '../storage/route_storage_repository.dart';
import '../storage/track_repository.dart';
import '../storage/trip_repository.dart';
import 'native_calls.dart';

/// Deletes many routes of one person at once. Internal.
///
/// The caller has stopped a recording first.
final class RouteStorageService {
  const RouteStorageService({
    required this.repository,
    required this.tracker,
    required this.owner,
    this.managedExports,
    this.exportWriter,
    this.deleteUnfinishedExports,
  });

  final TrackRepository repository;
  final TrackerAdapter tracker;
  final TrackingOwner owner;
  final TrackingManagedExportController? managedExports;
  final ExportFileWriter? exportWriter;
  final Future<void> Function()? deleteUnfinishedExports;

  RouteStorageRepository get store {
    final store = repository;
    if (store is RouteStorageRepository) return store as RouteStorageRepository;
    throw const TrackingStorageException(
      code: 'capability_unsupported',
      message: 'This repository does not manage its storage.',
    );
  }

  static void requireConfirmed(bool confirmed) {
    if (confirmed) return;
    throw const TrackingConflictException(
      code: 'destructive_action_not_confirmed',
      message: 'Deleting routes requires explicit confirmation.',
    );
  }

  /// Deletes [item]'s Trip; returns it as it is now when it has to stay
  /// after all, because somebody continued it since it was listed.
  Future<RouteCleanupItem> delete(RouteCleanupItem item) async {
    try {
      await (repository as TripRepository)
          .deleteTripForOwner(owner, item.trip.id);
    } on TrackingTripException catch (error) {
      if (error.code != 'trip_not_terminal') rethrow;
      return RouteCleanupItem(
        trip: item.trip,
        trackIds: item.trackIds,
        keptBecause: RouteKeptReasons.notEnded,
      );
    }
    return item;
  }

  /// Removes what the phone's journal still has of [trackIds].
  Future<void> clearNativeData(Iterable<String> trackIds) async {
    final adapter = tracker as Object;
    if (adapter is! TrackScopedNativeDataAdapter) return;
    for (final trackId in trackIds) {
      await askPhone(() => adapter.clearNativeTrackData(trackId));
    }
  }

  /// Erases everything [owner] has on this phone. Files come first, because
  /// only the database knows them; a run that was cut off can be repeated.
  /// An export that would not end ([exportsEnded]) leaves the job unfinished:
  /// repeating it removes that file too.
  Future<TrackErasureReport> eraseEverything({
    bool exportsEnded = true,
  }) async {
    final trackIds = <String>[
      for (final item in await store.cleanupItems(owner, uploads: false))
        ...item.trackIds,
    ];
    var (removed, failed) = await _deleteExports(trackIds);
    if (!exportsEnded) failed += 1;
    try {
      await clearNativeData(trackIds);
      // The days of the support report say when this person recorded.
      final adapter = tracker as Object;
      if (adapter is RecordingDaysAdapter) {
        await askPhone(adapter.clearRecordingDays);
      }
    } on Object {
      throw const TrackingNativeException(
        code: 'native_clear_failed',
        message: 'Native route evidence could not be cleared.',
      );
    }
    await store.eraseOwner(owner);
    try {
      await const ShareFolder(getTemporaryDirectory).clear();
    } on Object {
      // The system empties the cache folder by itself.
    }
    final clean = await store.removeTraces();
    const gone = TrackArtifactActionStatuses.removed;
    return TrackErasureReport(
      operationId: const Uuid().v4(),
      status: failed == 0 && clean ? 'completed' : 'partial',
      artifacts: <TrackArtifactActionResult>[
        TrackArtifactActionResult(
          artifact: TrackArtifactKinds.canonicalRoute,
          status: gone,
          code: 'count_${trackIds.length}',
        ),
        const TrackArtifactActionResult(
          artifact: TrackArtifactKinds.nativeJournal,
          status: gone,
        ),
        const TrackArtifactActionResult(
          artifact: TrackArtifactKinds.uploadOutbox,
          status: gone,
        ),
        TrackArtifactActionResult(
          artifact: TrackArtifactKinds.managedExport,
          status: failed == 0 ? gone : TrackArtifactActionStatuses.failed,
          code: 'count_${failed == 0 ? removed : failed}',
        ),
        TrackArtifactActionResult(
          artifact: TrackArtifactKinds.damagedCopy,
          status: clean ? gone : TrackArtifactActionStatuses.retained,
        ),
        const TrackArtifactActionResult(
          artifact: TrackArtifactKinds.externalCopies,
          status: TrackArtifactActionStatuses.unmanaged,
        ),
      ],
    );
  }

  Future<(int removed, int failed)> _deleteExports(
    List<String> trackIds,
  ) async {
    var removed = 0;
    var failed = 0;
    Future<bool> attempt(Future<Object?> Function() delete) async {
      try {
        await delete();
        removed += 1;
        return true;
      } on Object {
        failed += 1;
        return false;
      }
    }

    if (managedExports case final exports?) {
      for (final trackId in trackIds) {
        for (final export in await exports.listManagedExports(trackId)) {
          if (export.state != ManagedExportState.committed.name) continue;
          if (await attempt(() => exports.deleteManagedExport(export.id))) {
            continue;
          }
          // Its route takes the entry along; the next erase needs the name.
          if (export.destination case final file?) {
            await store.rememberExportFile(
              owner,
              file.localFilePath ?? file.displayName,
            );
          }
        }
      }
    }
    if (exportWriter case final writer?) {
      for (final path in await store.exportFiles(owner)) {
        if (await attempt(() => writer.delete(path))) {
          await store.forgetExportFile(path);
        }
      }
    }
    try {
      await deleteUnfinishedExports?.call();
    } on Object {
      failed += 1;
    }
    return (removed, failed);
  }
}
