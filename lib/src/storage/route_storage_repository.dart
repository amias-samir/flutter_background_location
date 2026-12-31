import '../domain/route_storage.dart';
import '../domain/tracking_start.dart';

/// What the stored routes take up, and deleting them together. Internal, not
/// exported.
abstract interface class RouteStorageRepository {
  /// The database with its log, and the damaged one it replaced.
  Future<({int database, int damagedCopy})> storageBytes();

  /// The Trips of [owner] that began before [before], or all of them, each
  /// with why it has to stay. [uploads] says that the host uploads routes.
  Future<List<RouteCleanupItem>> cleanupItems(
    TrackingOwner owner, {
    required bool uploads,
    DateTime? before,
  });

  /// Remembers a file an export wrote outside the inventory of managed
  /// exports, so that it can be deleted with everything of [owner].
  Future<void> rememberExportFile(TrackingOwner owner, String path);

  Future<void> forgetExportFile(String path);

  Future<List<String>> exportFiles(TrackingOwner owner);

  /// Of [days], counted from 1970 in UTC, those on which [owner] has a route
  /// and nobody else has one. A route that has not ended counts until now.
  Future<Set<int>> daysOnlyOf(TrackingOwner owner, Iterable<int> days);

  /// How often the upload in [owner]'s outbox that failed most in a row was
  /// tried; 0 when none is failing.
  Future<int> failedUploadAttempts(TrackingOwner owner);

  /// Deletes every route and Trip of [owner], one Trip per transaction, and
  /// notes that [removeTraces] has to follow.
  Future<void> eraseOwner(TrackingOwner owner);

  /// Notes that [removeTraces] has to run, also when the app is killed
  /// before it does.
  Future<void> noteTraces();

  /// Removes what deleted routes left in the files: the damaged database, and
  /// free pages and the log of this one. Returns false when that has to wait
  /// for the next opening.
  Future<bool> removeTraces();
}
