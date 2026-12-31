import '../domain/tracking_config.dart';

/// When the points stored since the last upload are sent: one rule with one
/// clock, because every upload wakes the phone's radio for seconds.
///
/// While somebody looks at the app, `batchPointCount` points or `batchMaxAge`,
/// whichever comes first; each upload starts both over. While nobody does,
/// every [hiddenInterval], unless the host chose values of its own.
final class UploadCadence {
  UploadCadence({
    required this.trackId,
    required TrackingConfig config,
    required DateTime startedAt,
  })  : _pointCount = config.batchPointCount,
        _maxAge = config.batchMaxAge,
        _hostChose = config.batchPointCount != defaultPointCount ||
            config.batchMaxAge != defaultMaxAge,
        _since = startedAt;

  static const defaultPointCount = 25;
  static const defaultMaxAge = Duration(minutes: 2);
  static const hiddenInterval = Duration(minutes: 5);

  final String trackId;
  final int _pointCount;
  final Duration _maxAge;
  final bool _hostChose;
  DateTime _since;

  // Points from before may be left over.
  int _waiting = 1;

  void add(int points) => _waiting += points;

  bool get hasWaiting => _waiting > 0;

  /// How long the waiting points still have; null when there are none.
  Duration? dueIn(DateTime now, {required bool hidden}) {
    if (_waiting <= 0) return null;
    final rarely = hidden && !_hostChose;
    if (!rarely && _waiting >= _pointCount) return Duration.zero;
    final interval = rarely ? hiddenInterval : _maxAge;
    // The phone's clock was set back.
    if (now.isBefore(_since)) _since = now;
    final left = interval - now.difference(_since);
    return left.isNegative ? Duration.zero : left;
  }

  void sent(DateTime now) {
    _waiting = 0;
    _since = now;
  }
}
