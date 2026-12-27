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

  /// Recalculates [trackId]'s totals when an older version stored them;
  /// returns whether it did.
  Future<bool> refreshOutdatedSummary(String trackId);

  /// What [trackId] still lacks cannot be worked out: until the repository
  /// is opened again, its numbers are no longer marked as pending.
  void stopWaitingFor(String trackId);
}
