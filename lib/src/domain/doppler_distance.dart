import 'dart:math' as math;

import 'fix_quality.dart';
import 'kinematic_policy.dart';
import 'track_geodesy.dart';
import 'track_point.dart';
import 'track_stop.dart';

/// A route's length by the Doppler speeds of its fixes, beside the measured
/// one, and the error to expect of it.
///
/// Every fix is some metres off, so the straight lines between them make a
/// walk longer than it was, the more the slower it is; on a winding ride they
/// cut the corners. The Doppler speed of a fix has neither error. A leg
/// between two route points counts by its speeds where they are good enough
/// and close enough together, and by its straight line otherwise.
///
/// The sums of legs add up with `+`, so a route's can be kept leg by leg.
/// Nothing stores or shows this distance.
final class DopplerDistance {
  /// Nothing travelled, or the given sums.
  const DopplerDistance({
    this.measuredMeters = 0,
    this.dopplerMeters = 0,
    this.straightMeters = 0,
  });

  /// The leg between two consecutive accepted fixes of one segment: [fixes]
  /// are these two with the fixes held between them, in capture order.
  /// [atStop] tells that the held ones belong to a recorded stop: walking
  /// about inside it is no way travelled, so only the straight line counts.
  factory DopplerDistance.leg(List<TrackPoint> fixes, {bool atStop = false}) {
    if (fixes.length < 2) return const DopplerDistance();
    final straight = TrackGeodesy.sphericalHaversineMeters(
      fixes.first.latitude,
      fixes.first.longitude,
      fixes.last.latitude,
      fixes.last.longitude,
    );
    final doppler = atStop ? null : _integrated(fixes);
    return doppler == null
        ? DopplerDistance(measuredMeters: straight, straightMeters: straight)
        : DopplerDistance(measuredMeters: straight, dopplerMeters: doppler);
  }

  /// The whole route of [points], in sequence order, with its [stops].
  factory DopplerDistance.ofRoute(
    Iterable<TrackPoint> points, {
    Iterable<TrackStop> stops = const <TrackStop>[],
  }) {
    final places = stops.toList();
    var total = const DopplerDistance();
    final leg = <TrackPoint>[];
    for (final point in points) {
      if (!point.accepted) {
        if (leg.isNotEmpty &&
            leg.first.segmentId == point.segmentId &&
            _heldReasons.contains(point.rejectionReason)) {
          leg.add(point);
        }
        continue;
      }
      if (leg.isNotEmpty && leg.first.segmentId == point.segmentId) {
        final atStop = leg.skip(1).any(
              (held) => places.any(
                (stop) =>
                    !held.capturedAt.isBefore(stop.startedAt) &&
                    !held.capturedAt.isAfter(stop.endedAt ?? stop.lastSeenAt),
              ),
            );
        total +=
            DopplerDistance.leg(<TrackPoint>[...leg, point], atStop: atStop);
      }
      leg
        ..clear()
        ..add(point);
    }
    return total;
  }

  /// Longest time between two fixes whose speeds tell the way between them.
  static const maximumGap = Duration(seconds: 15);

  /// Largest speed accuracy, as a share of the speed, that is good enough
  /// where it is above [KinematicPolicy.walkingSpeedAccuracy].
  static const double relativeSpeedAccuracy = 0.25;

  /// Speeds below this, in m/s, count as standing still.
  static const double standingMetersPerSecond = 0.5;

  /// Expected error of metres from Doppler speeds, as a share.
  static const double dopplerErrorShare = 0.03;

  /// Expected error of straight metres, as a share.
  static const double straightErrorShare = 0.07;

  /// Straight lines between the accepted fixes: the measured distance.
  final double measuredMeters;

  /// Metres of the legs that count by their Doppler speeds.
  final double dopplerMeters;

  /// Metres of the other legs, by their straight lines.
  final double straightMeters;

  /// The route's length.
  double get meters => dopplerMeters + straightMeters;

  /// The error to expect of [meters]: the larger of its difference from the
  /// measured distance and the shares its two parts are usually off by.
  double get errorMeters => math.max(
        (meters - measuredMeters).abs(),
        dopplerErrorShare * dopplerMeters + straightErrorShare * straightMeters,
      );

  DopplerDistance operator +(DopplerDistance other) => DopplerDistance(
        measuredMeters: measuredMeters + other.measuredMeters,
        dopplerMeters: dopplerMeters + other.dopplerMeters,
        straightMeters: straightMeters + other.straightMeters,
      );

  /// Rejections that doubt a fix's place, not the speed it measured.
  static const _heldReasons = <String>{
    FixQualityIssue.stationaryHold,
    FixQualityIssue.stationaryOutlier,
    KinematicPolicy.kinematicOutlierReason,
  };

  /// The way [fixes] measured by their speeds, or null when one of these is
  /// not good enough or two fixes are too far apart in time.
  static double? _integrated(List<TrackPoint> fixes) {
    double? previous;
    var meters = 0.0;
    for (var index = 0; index < fixes.length; index += 1) {
      final speed = _speedOf(fixes[index]);
      if (speed == null) return null;
      if (previous != null) {
        final gap =
            fixes[index].capturedAt.difference(fixes[index - 1].capturedAt);
        if (gap.isNegative || gap > maximumGap) return null;
        meters += (previous + speed) / 2 * gap.inMicroseconds / 1e6;
      }
      previous = speed;
    }
    return meters;
  }

  static double? _speedOf(TrackPoint fix) {
    final speed = fix.speed;
    final accuracy = fix.speedAccuracy;
    if (speed == null ||
        accuracy == null ||
        !speed.isFinite ||
        !accuracy.isFinite ||
        speed < 0 ||
        accuracy < 0 ||
        accuracy >
            math.max(
              KinematicPolicy.walkingSpeedAccuracy,
              relativeSpeedAccuracy * speed,
            )) {
      return null;
    }
    return speed < standingMetersPerSecond ? 0 : speed;
  }
}
