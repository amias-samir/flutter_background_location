import '../domain/location_sample.dart';

/// Live fixes that wait while older ones are being stored.
///
/// Later fixes must never be stored before earlier ones: the earlier ones
/// would be rejected as old. The phone keeps every fix in its journal until
/// it is acknowledged, so when this is full nothing is lost: the journal is
/// read once more.
final class HeldFixes {
  static const limit = 2000;

  final List<LocationSample> _fixes = <LocationSample>[];
  bool _complete = true;

  bool get isEmpty => _fixes.isEmpty && _complete;

  void add(LocationSample sample) {
    if (_fixes.length >= limit) {
      _complete = false;
    } else {
      _fixes.add(sample);
    }
  }

  /// Puts [samples], which could not be stored, before the ones held since.
  void putBack(Iterable<LocationSample> samples) {
    _fixes.insertAll(0, samples);
    if (_fixes.length > limit) {
      _fixes.removeRange(limit, _fixes.length);
      _complete = false;
    }
  }

  /// The held fixes in the order they arrived, and whether none was dropped.
  (List<LocationSample>, {bool complete}) take() {
    final fixes = List<LocationSample>.of(_fixes);
    final complete = _complete;
    _fixes.clear();
    _complete = true;
    return (fixes, complete: complete);
  }
}
