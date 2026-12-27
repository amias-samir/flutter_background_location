/// How the totals of finished routes are brought up to date after an update
/// of the package. Internal, not exported.
///
/// Reads return what is stored, marked pending, and never wait for this.
abstract interface class SummaryUpkeepRepository {
  /// Awaited before each route the repository brings up to date by itself
  /// after it opened, so that whatever the caller finds more urgent goes
  /// first. Set before opening.
  set beforeBackgroundRefresh(Future<void> Function()? turn);

  /// Completes when the repository has brought all routes up to date that
  /// were outdated when it opened.
  Future<void> get backgroundSummaryRefresh;

  /// Whether finished routes can lack points, because they are still being
  /// read from a damaged database. Nothing may be derived from them, exported
  /// or uploaded meanwhile.
  bool get routesIncomplete;

  /// Completes when [routesIncomplete] ends (true), or has to wait for the
  /// next opening (false).
  Future<bool> get routesRestored;

  /// Whether the damaged database could not be read to its end this time, so
  /// that routes or fixes are missing until the next opening.
  bool get routesWaitForOpening;

  /// Whether fixes of [trackId] are still in the damaged database.
  Future<bool> lacksFixes(String trackId);

  /// Recalculates [trackId]'s totals when an older version stored them;
  /// returns whether it did.
  Future<bool> refreshOutdatedSummary(String trackId);

  /// What [trackId] still lacks cannot be worked out: until the repository
  /// is opened again, its numbers are no longer marked as pending.
  void stopWaitingFor(String trackId);
}
