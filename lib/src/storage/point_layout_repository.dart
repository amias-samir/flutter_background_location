/// How the points of finished routes move to the layout of route database
/// schema 21 after an update of the package. Internal, not exported.
///
/// Reads return the same values before, during and after it.
abstract interface class PointLayoutRepository {
  /// Finished routes of any owner with points in an older layout, the oldest
  /// first, at most a few at once.
  Future<List<String>> tracksAwaitingPacking();

  /// Moves [trackId]'s points and derived views, a bounded number per
  /// transaction. [betweenSteps] is awaited before each of them, so whatever
  /// the caller finds more urgent goes first; an error it throws ends the
  /// work, which goes on from there the next time.
  Future<void> packTrack(
    String trackId, {
    Future<void> Function()? betweenSteps,
  });
}
