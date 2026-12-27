import '../domain/track.dart';

/// Optional capability: fixes that reach the app after their route was
/// closed, and how many of the phone's fixes are stored.
///
/// The phone can record on without the app, for example when Android starts
/// the recording again after a reboot. Such fixes belong to the route they
/// were recorded for, also when that route is paused or interrupted by now.
abstract interface class LateFixRepository {
  /// Reopens [trackId], a paused or interrupted route, with a new segment
  /// that begins at [startedAt], the time of its first late fix. The time in
  /// between is not part of the recording.
  Future<Track> reopenForLateFixes(
    String trackId, {
    required DateTime startedAt,
  });

  /// Closes the route again as it was [before]. Its last segment ends at its
  /// newest fix; without any fix it is removed.
  Future<void> closeAfterLateFixes(Track before);

  /// How many fixes the phone delivered for [trackId] are stored, as points
  /// or quarantined, per capture generation.
  Future<Map<String, int>> storedFixCounts(String trackId);
}
