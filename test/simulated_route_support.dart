import 'dart:math' as math;

import 'package:flutter_background_location_tracker/src/application/continuity_gap_detector.dart';
import 'package:flutter_background_location_tracker/src/application/route_decision_engine.dart';
import 'package:flutter_background_location_tracker/src/domain/activity_snapshot.dart';
import 'package:flutter_background_location_tracker/src/domain/location_sample.dart';
import 'package:flutter_background_location_tracker/src/domain/track_geodesy.dart';
import 'package:flutter_background_location_tracker/src/domain/track_point.dart';
import 'package:flutter_background_location_tracker/src/domain/track_stop.dart';
import 'package:flutter_background_location_tracker/src/domain/track_stop_places.dart';
import 'package:flutter_background_location_tracker/src/domain/tracker_status.dart';
import 'package:flutter_background_location_tracker/src/domain/tracking_config.dart';
import 'package:flutter_background_location_tracker/src/domain/tracking_continuity.dart';

// Trips with a known truth, for accuracy tests: where the person really was
// each second, what a phone reported about it, and what the package recorded
// from that. Everything is generated from a seed; no real trace is involved.

const double simulatedLatitude = 0.5;
const double simulatedLongitude = 0.5;
const double _metersPerDegree =
    TrackGeodesy.meanEarthRadiusMeters * math.pi / 180;
final double _metersPerLongitudeDegree =
    _metersPerDegree * math.cos(simulatedLatitude * math.pi / 180);
final DateTime simulatedStart = DateTime.utc(2026, 12, 25, 3);

/// Metres east and north of the synthetic origin.
typedef Place = ({double east, double north});

double latitudeOf(double north) => simulatedLatitude + north / _metersPerDegree;
double longitudeOf(double east) =>
    simulatedLongitude + east / _metersPerLongitudeDegree;
Place placeOf(double latitude, double longitude) => (
      east: (longitude - simulatedLongitude) * _metersPerLongitudeDegree,
      north: (latitude - simulatedLatitude) * _metersPerDegree,
    );
double metersBetween(Place a, Place b) => math.sqrt(
      math.pow(a.east - b.east, 2) + math.pow(a.north - b.north, 2),
    );
double secondsOf(DateTime at) =>
    at.difference(simulatedStart).inMilliseconds / 1000;

double gaussian(math.Random random) {
  final u1 = math.max(random.nextDouble(), 1e-12);
  return math.sqrt(-2 * math.log(u1)) *
      math.cos(2 * math.pi * random.nextDouble());
}

double median(Iterable<double> values) => quantile(values, 0.5);

double quantile(Iterable<double> values, double share) {
  final sorted = values.toList()..sort();
  if (sorted.isEmpty) return double.nan;
  final position = share * (sorted.length - 1);
  final low = position.floor();
  final high = position.ceil();
  return sorted[low] + (sorted[high] - sorted[low]) * (position - low);
}

/// Decides a route fix by fix as `TrackingClient` and its repository do:
/// decision, gap, segment split, stop record, distance. With [restartEvery],
/// the engine is rebuilt from the stored tail before every such fix, as after
/// a process death.
final class RouteRecorder {
  RouteRecorder({
    this.config = const TrackingConfig(),
    DateTime? startedAt,
    this.restartEvery,
    this.contextAcceptedPoints = 30,
  }) : _segmentStartedAt = startedAt;

  final TrackingConfig config;
  final int? restartEvery;

  /// Accepted fixes a restart reads back, as `decisionTail` does.
  final int contextAcceptedPoints;

  final List<TrackPoint> points = <TrackPoint>[];
  final List<DecisionStep> steps = <DecisionStep>[];
  final List<TrackStop> stops = <TrackStop>[];

  /// Gap decisions by the id of the point that ended the gap.
  final Map<String, TrackingContinuityDecision> gaps =
      <String, TrackingContinuityDecision>{};
  int visibleGaps = 0;
  double distanceMeters = 0;

  /// Splits the package decided, not those [beginSegment] made.
  final List<TrackingGapCause> splits = <TrackingGapCause>[];
  int segmentNumber = 1;

  RouteDecisionEngine? _engine;
  DateTime? _segmentStartedAt;
  TrackPoint? _lastAccepted;
  TrackPoint? _lastAcceptedInSegment;

  String get _segmentId => 'segment-$segmentNumber';

  TrackStop? get openStop =>
      stops.isNotEmpty && stops.last.isOpen ? stops.last : null;

  Iterable<TrackPoint> get accepted => points.where((point) => point.accepted);

  /// Starts a segment as a pause and resume does.
  void beginSegment(DateTime startedAt) {
    complete();
    segmentNumber += 1;
    _segmentStartedAt = startedAt;
    _lastAcceptedInSegment = null;
    _engine = null;
  }

  /// Forgets everything but the stored rows.
  void restart() => _engine = null;

  RouteDecisionEngine _currentEngine() {
    final current = _engine;
    if (current != null) return current;
    final engine = RouteDecisionEngine(config);
    final inSegment =
        points.where((point) => point.segmentId == _segmentId).toList();
    if (inSegment.isNotEmpty) {
      final since =
          _lastAcceptedInSegment?.capturedAt.subtract(engine.lookBack);
      var context = 0;
      var from = 0;
      for (var index = inSegment.length - 1; index >= 0; index -= 1) {
        if (!inSegment[index].accepted) continue;
        context += 1;
        if (context >= contextAcceptedPoints &&
            !inSegment[index].capturedAt.isAfter(since!)) {
          from = index;
          break;
        }
      }
      engine.restore(
        tail: inSegment
            .sublist(from)
            .map(RouteDecisionInputs.restoredFix)
            .toList(),
        segmentId: _segmentId,
        segmentStartedAt: _segmentStartedAt,
        openStop: openStop,
        lastClosedStop: stops
            .where((stop) => !stop.isOpen && stop.segmentId == _segmentId)
            .lastOrNull,
      );
    }
    return _engine = engine;
  }

  TrackPoint add(LocationSample sample) {
    final every = restartEvery;
    if (every != null && points.isNotEmpty && points.length % every == 0) {
      restart();
    }
    final engine = _currentEngine();
    final previousRaw = points.isEmpty ? null : points.last;
    final step = engine.decide(
      sample,
      segmentId: _segmentId,
      segmentStartedAt: _segmentStartedAt,
      readings: sample.activityReadings,
      anchor: _lastAcceptedInSegment,
      syncAnchor: true,
    );
    final previous = _lastAcceptedInSegment ?? _lastAccepted;
    final gap = ContinuityGapDetector.detect(
      config: config,
      trackId: sample.trackId ?? 'track',
      sample: sample,
      quality: step.decision,
      previousAccepted: previous,
      previousRaw: previousRaw,
      currentSegmentId: _segmentId,
      continuityPolicyVersion: 4,
      policyEpoch: null,
      fallbackLifecycle: TrackerLifecycle.tracking,
      fallbackSamplingProfile: SamplingProfile.moving,
      stayExplainsGap: step.stayExplainsGap,
      clockMovedBack: step.clockMovedBack,
      impossibleJump: step.impossibleJump,
      captureBlockedBy: step.captureBlockedBy,
      heldAtPlace: step.heldAtPlace,
    );
    final accepted = step.decision.acceptedForGeometry;
    final split = accepted &&
        gap?.treatment == TrackingGapTreatment.startNewSegment &&
        previous?.segmentId == _segmentId;
    if (split) {
      splits.add(gap!.cause);
      segmentNumber += 1;
      _segmentStartedAt = sample.capturedAt;
      _lastAcceptedInSegment = null;
      _engine = null;
    }
    final point = _stored(sample, step, points.length + 1);
    points.add(point);
    steps.add(step);
    if (!split) engine.commit(step, point);
    if (accepted) {
      final inSegment = _lastAcceptedInSegment;
      final chord = previous == null ? 0.0 : _meters(previous, point);
      if (inSegment != null &&
          !(gap?.excludeConnectorFromMeasuredDistance ?? false)) {
        distanceMeters += chord;
      }
      if (gap != null && previous != null) {
        gaps[point.id] = gap;
        if (TrackingContinuityGap.visibleFor(
          cause: gap.cause,
          providerGap: point.capturedAt.difference(previous.capturedAt),
          straightLineDistanceMeters: chord,
        )) {
          visibleGaps += 1;
        }
      }
      _lastAccepted = point;
      _lastAcceptedInSegment = point;
    }
    _storeStop(step.stopChange, point);
    return point;
  }

  /// Ends the recording, as Pause and Complete do.
  void complete() {
    final open = openStop;
    if (open != null) stops.last = _copy(open, endedAt: open.lastSeenAt);
  }

  void _storeStop(TrackStopChange? change, TrackPoint point) {
    switch (change) {
      case null:
        break;
      case TrackStopOpen():
        _storeStay(
          TrackStop(
            id: 'stop-${stops.length + 1}',
            trackId: 'track',
            segmentId: point.segmentId,
            kind: change.kind,
            latitude: change.latitude,
            longitude: change.longitude,
            centreSigmaMeters: change.centreSigmaMeters,
            radiusMeters: change.radiusMeters,
            startedAt: change.startedAt,
            lastSeenAt: point.capturedAt,
            evidenceCount: change.priorEvidenceCount + 1,
            qualityPolicyVersion: change.qualityPolicyVersion,
            firstSequence: change.firstSequence ?? point.sequence,
            lastSequence: point.sequence,
            arrivalPointId: change.arrivalPointId,
          ),
        );
      case TrackStopRecord():
        _storeStay(
          TrackStop(
            id: 'stop-${stops.length + 1}',
            trackId: 'track',
            segmentId: point.segmentId,
            kind: change.kind,
            latitude: change.latitude,
            longitude: change.longitude,
            centreSigmaMeters: change.centreSigmaMeters,
            radiusMeters: change.radiusMeters,
            startedAt: change.startedAt,
            lastSeenAt: change.lastSeenAt,
            endedAt: change.endedAt ?? point.capturedAt,
            evidenceCount: change.evidenceCount,
            qualityPolicyVersion: change.qualityPolicyVersion,
            firstSequence: change.firstSequence,
            lastSequence: change.lastSequence,
            arrivalPointId: change.arrivalPointId,
            departurePointId: point.id,
          ),
        );
      case TrackStopExtend():
        final open = openStop;
        if (open == null) return;
        stops.last = _copy(
          open,
          lastSeenAt: point.capturedAt,
          lastSequence: point.sequence,
          evidenceCount: open.evidenceCount + 1,
        );
      case TrackStopClose():
        final open = openStop;
        if (open == null) return;
        stops.last = _copy(
          open,
          endedAt: change.departure
              ? change.endedAt ?? point.capturedAt
              : open.lastSeenAt,
          departurePointId: change.departure ? point.id : null,
        );
    }
  }

  /// One stored row per visit, as the repository keeps them.
  void _storeStay(TrackStop stay) {
    final open = openStop;
    if (open != null) stops.last = _copy(open, endedAt: open.lastSeenAt);
    final place = stops.isEmpty ? null : stops.last;
    if (place == null || !TrackStopPlaces.continues(place, stay)) {
      stops.add(stay);
      return;
    }
    final merged = TrackStopPlaces.combine(<TrackStop>[place, stay]);
    stops.last = stay.isOpen ? _copy(merged, reopened: true) : merged;
  }

  static TrackStop _copy(
    TrackStop stop, {
    DateTime? lastSeenAt,
    DateTime? endedAt,
    int? lastSequence,
    int? evidenceCount,
    String? departurePointId,
    bool reopened = false,
  }) =>
      TrackStop(
        id: stop.id,
        trackId: stop.trackId,
        segmentId: stop.segmentId,
        kind: stop.kind,
        latitude: stop.latitude,
        longitude: stop.longitude,
        centreSigmaMeters: stop.centreSigmaMeters,
        radiusMeters: stop.radiusMeters,
        startedAt: stop.startedAt,
        lastSeenAt: lastSeenAt ?? stop.lastSeenAt,
        endedAt: reopened ? null : endedAt ?? stop.endedAt,
        evidenceCount: evidenceCount ?? stop.evidenceCount,
        qualityPolicyVersion: stop.qualityPolicyVersion,
        firstSequence: stop.firstSequence,
        lastSequence: lastSequence ?? stop.lastSequence,
        arrivalPointId: stop.arrivalPointId,
        departurePointId:
            reopened ? null : departurePointId ?? stop.departurePointId,
      );

  /// [sample] as the repository stores it: the attached reading is aged at
  /// the fix, so a reading that was never available reads as stale.
  TrackPoint _stored(LocationSample sample, DecisionStep step, int sequence) {
    final activity =
        (sample.capturedActivity ?? const ActivitySnapshot.unknown())
            .evaluatedAt(sample.capturedAt, config.activityFreshnessThreshold);
    return TrackPoint(
      id: 'point-$sequence',
      trackId: 'track',
      segmentId: _segmentId,
      sequence: sequence,
      latitude: sample.latitude,
      longitude: sample.longitude,
      altitude: sample.altitude,
      horizontalAccuracy: sample.horizontalAccuracy,
      verticalAccuracy: sample.verticalAccuracy,
      speed: sample.speed,
      speedAccuracy: sample.speedAccuracy,
      heading: sample.heading,
      headingAccuracy: sample.headingAccuracy,
      capturedAt: sample.capturedAt,
      persistedAt: sample.capturedAt,
      activityType: activity.type,
      activityConfidence: activity.confidence,
      activitySource: activity.source,
      activityRawType: activity.rawType,
      activityEvidenceState: activity.evidenceState,
      activityAge: activity.age,
      activityRecordedAt: activity.recordedAt,
      activityReadings: sample.activityReadings,
      motionState: MotionState.unknown,
      provider: sample.provider,
      isMocked: sample.isMocked,
      mockDetectionAvailable: sample.mockDetectionAvailable,
      nativeEventId: sample.eventId,
      nativeReceivedAt: sample.nativeReceivedAt,
      providerTimeDeltaMsAtReceipt: sample.providerTimeDeltaMsAtReceipt,
      monotonicDomainId: sample.monotonicDomainId,
      captureGenerationId: sample.captureGenerationId,
      nativeLifecycle: sample.nativeLifecycle,
      samplingProfile: sample.samplingProfile,
      stepCount: sample.stepCount,
      accepted: step.decision.acceptedForGeometry,
      qualityFlags: RouteDecisionInputs.flagsOf(step.decision, sample),
      rejectionReason: step.decision.rejectionReason,
      qualityPolicyVersion: 5,
    );
  }

  static double _meters(TrackPoint from, TrackPoint to) =>
      TrackGeodesy.sphericalHaversineMeters(
        from.latitude,
        from.longitude,
        to.latitude,
        to.longitude,
      );
}

/// A wait at one place: [seconds] long, after [atMeters] of the way.
typedef SimulatedWait = ({double atMeters, int seconds});

/// Where a person really was, second by second: a winding way at [speed]
/// metres per second with [waits] on it.
final class SimulatedTrip {
  SimulatedTrip(
    int seed, {
    required double length,
    required this.speed,
    double shortestLeg = 40,
    double longestLeg = 140,
    List<SimulatedWait> waits = const <SimulatedWait>[],
  }) {
    final random = math.Random(seed);
    var corner = (east: 0.0, north: 0.0);
    var heading = random.nextDouble() * 2 * math.pi;
    var built = 0.0;
    _corners.add(corner);
    while (built < length) {
      final leg =
          shortestLeg + random.nextDouble() * (longestLeg - shortestLeg);
      corner = (
        east: corner.east + leg * math.sin(heading),
        north: corner.north + leg * math.cos(heading),
      );
      _corners.add(corner);
      built += leg;
      // A bend of 35 to 90 degrees either way.
      heading +=
          (random.nextBool() ? 1 : -1) * (0.6 + random.nextDouble() * 0.97);
    }
    final pending = waits.toList()
      ..sort((a, b) => a.atMeters.compareTo(b.atMeters));
    var travelled = 0.0;
    void at(double meters, {required bool moving}) {
      places.add(_along(meters));
      travelledAt.add(meters);
      this.moving.add(moving);
    }

    at(0, moving: true);
    while (travelled < length) {
      travelled = math.min(length, travelled + speed);
      at(travelled, moving: true);
      if (pending.isNotEmpty && travelled >= pending.first.atMeters) {
        final wait = pending.removeAt(0);
        this.waits.add((from: places.length - 1, seconds: wait.seconds));
        for (var second = 0; second < wait.seconds; second += 1) {
          at(travelled, moving: false);
        }
      }
    }
  }

  final double speed;
  final List<Place> _corners = <Place>[];

  /// One entry per second.
  final List<Place> places = <Place>[];
  final List<double> travelledAt = <double>[];
  final List<bool> moving = <bool>[];

  /// The waits, by the second they began.
  final List<({int from, int seconds})> waits = <({int from, int seconds})>[];

  int get seconds => places.length;
  double get length => travelledAt.last;

  Place _along(double meters) {
    var left = meters;
    for (var index = 1; index < _corners.length; index += 1) {
      final from = _corners[index - 1];
      final to = _corners[index];
      final leg = metersBetween(from, to);
      if (left <= leg || index == _corners.length - 1) {
        final share = leg == 0 ? 0 : left / leg;
        return (
          east: from.east + (to.east - from.east) * share,
          north: from.north + (to.north - from.north) * share,
        );
      }
      left -= leg;
    }
    return _corners.last;
  }

  /// Course in degrees at [second], for turn capture.
  double courseAt(int second) {
    final to = math.min(second + 1, places.length - 1);
    final from = math.max(0, to - 1);
    return math.atan2(
          places[to].east - places[from].east,
          places[to].north - places[from].north,
        ) *
        180 /
        math.pi;
  }
}

/// What the phone's activity source tells about the trip.
enum SimulatedEvidence {
  /// Activity Recognition with the permission: readings every few seconds
  /// that follow the movement 10 to 40 s late, a third of them unknown.
  readings,

  /// Android without the permission: the one "unavailable" reading Android
  /// sends as capture starts, attached to every fix.
  refused,

  /// An iPhone without the permission: no reading at all.
  none,
}

/// What the phone receives while the person waits indoors.
enum SimulatedReception {
  /// Good fixes that wander about the place.
  good,

  /// Only fixes too inaccurate to keep.
  poor,

  /// No fixes.
  silent,
}

/// How often the phone reports a position while it believes it is at a stop.
enum SimulatedStopSampling {
  /// One fix every [SimulatedPhone.waitIntervalSeconds], wherever it lies.
  steady,

  /// As an Android phone samples a stop of a High or Precised route
  /// (sampling policy 3), which is what decides how well a stop is timed:
  ///
  /// - the stop's rate begins after 30 s of still readings;
  /// - a fix is reported only 15 s and 10 m after the last one, so on a table
  ///   none comes at all;
  /// - from 10 minutes on the satellites are off: a fix 60 s and 50 m after
  ///   the last one, and only a coarse one without a speed, from Wi-Fi at
  ///   the place (25 to 60 m) and from cell towers on the way (400 to
  ///   1,200 m);
  /// - the phone learns that it left from a moving reading, or from a fix
  ///   that got through and lies away or has a speed. It then needs 5 to 30 s
  ///   to wake up and record at the moving rate again;
  /// - a route that ends at the stop gets one last fix
  ///   ([SimulatedPhone.finalFix]).
  android,
}

/// How a phone reports a trip.
final class SimulatedPhone {
  const SimulatedPhone({
    this.noise = 3,
    this.noiseSeconds = 30,
    this.waitNoise,
    this.waitNoiseSeconds = 30,
    this.speedAccuracy = 0.4,
    this.evidence = SimulatedEvidence.readings,
    this.vehicle = false,
    this.reception = SimulatedReception.good,
    this.intervalSeconds = 5,
    this.waitIntervalSeconds = 20,
    this.speedBias = 1,
    this.stopSampling = SimulatedStopSampling.steady,
    this.finalFix = true,
    this.misreports = false,
  });

  /// Per-axis position error in metres, and how long it stays correlated.
  final double noise;
  final double noiseSeconds;

  /// The same while waiting; [noise] by default.
  final double? waitNoise;
  final double waitNoiseSeconds;

  /// Median reported speed accuracy, in m/s.
  final double speedAccuracy;
  final SimulatedEvidence evidence;
  final bool vehicle;
  final SimulatedReception reception;
  final int intervalSeconds;

  /// Interval once still readings have lasted 90 s.
  final int waitIntervalSeconds;

  /// What the phone's Doppler speed reads per true metre per second.
  final double speedBias;

  final SimulatedStopSampling stopSampling;

  /// Whether a route that ends at a stop gets a last fix, as the package asks
  /// for one before a pause or stop ends the capture. Only with
  /// [SimulatedStopSampling.android]; the other way has a fix every few
  /// seconds anyway.
  final bool finalFix;

  /// A phone that knows less than it claims while it waits: its position
  /// drifts 30 to 80 m from the place over minutes, it calls that 3 to 5
  /// times more accurate than it is, and its speed follows the drift.
  final bool misreports;

  static const _androidSource = 'android_activity_recognition';

  /// The reading Android attaches to every fix without the permission.
  static ActivitySnapshot refusedReading(DateTime at) =>
      ActivitySnapshot.fromMap(<Object?, Object?>{
        'type': 'unknown',
        'rawType': 'permissionUnavailable',
        'confidence': 0,
        'timestamp': at.millisecondsSinceEpoch,
        'available': false,
        'source': _androidSource,
        'evidenceState': 'unavailable',
        'isStationary': false,
        'isWalking': false,
        'isRunning': false,
        'isCycling': false,
        'isAutomotive': false,
      });

  /// The fixes the phone records of [trip].
  List<LocationSample> report(SimulatedTrip trip, int seed) {
    final random = math.Random(seed * 7919 + 17);
    final fixes = <LocationSample>[];
    final moving = noise;
    final waiting = waitNoise ?? noise;
    var error = (
      east: gaussian(random) * moving,
      north: gaussian(random) * moving,
    );
    final readings = _readings(trip, random);
    var nextReading = 0;
    ActivitySnapshot? latest;
    final pending = <ActivitySnapshot>[];
    int? lastFixAt;
    double? referenceCourse;
    int? stillSince;
    final android = stopSampling == SimulatedStopSampling.android;
    // The stop's rate (android): since when, where its last fix lay, and
    // when the phone has woken up after the first hint that it left.
    int? atStopSince;
    Place? stopReference;
    Place? lastReported;
    int? wakeAt;
    var wakeDelay = 0;
    // Draws of their own, so that what was simulated before stays as it was.
    final more = math.Random(seed * 104729 + 7);
    // The drift of a phone that misreports: from the place, where it arrived,
    // it wanders 30 to 80 m off within some minutes and slowly on from there.
    final driftMeters = 30 + more.nextDouble() * 50;
    final driftEast = 600 + more.nextDouble() * 900;
    final driftNorth = 600 + more.nextDouble() * 900;
    final driftPhase = more.nextDouble() * 2 * math.pi;
    Place driftAt(int second) {
      final wait = trip.waits
          .where((wait) => second >= wait.from)
          .map((wait) => second - wait.from)
          .fold<int?>(null, (least, since) {
        return least == null || since < least ? since : least;
      });
      final grown = wait == null ? 0.0 : math.min(1.0, wait / 180);
      return (
        east: grown *
            driftMeters *
            math.sin(2 * math.pi * second / driftEast + driftPhase),
        north: grown *
            driftMeters *
            math.cos(2 * math.pi * second / driftNorth + 2 * driftPhase),
      );
    }

    LocationSample fix(
      int second,
      Place reported, {
      required double horizontalAccuracy,
      required double? speed,
      required double? speedAccuracy,
      required bool precise,
      required bool atStop,
    }) {
      final at = simulatedStart.add(
        Duration(milliseconds: second * 1000 + random.nextInt(300)),
      );
      final sample = LocationSample(
        latitude: latitudeOf(reported.north),
        longitude: longitudeOf(reported.east),
        capturedAt: at,
        horizontalAccuracy: horizontalAccuracy,
        verticalAccuracy: precise ? 3 : null,
        speed: speed,
        speedAccuracy: speedAccuracy,
        provider: 'fused',
        eventId: 'fix-${fixes.length}',
        trackId: 'track',
        capturedActivity: latest?.evaluated(at),
        activityReadings: List<ActivitySnapshot>.of(pending),
        nativeReceivedAt: at.add(const Duration(milliseconds: 200)),
        providerTimeDeltaMsAtReceipt: 200,
        captureGenerationId: 'generation',
        monotonicDomainId: 'boot',
        nativeLifecycle: TrackerLifecycle.tracking,
        samplingProfile:
            atStop ? SamplingProfile.stationary : SamplingProfile.moving,
        mockDetectionAvailable: true,
      );
      pending.clear();
      lastFixAt = second;
      lastReported = reported;
      return sample;
    }

    for (var second = 0; second < trip.seconds; second += 1) {
      final isMoving = trip.moving[second];
      final sigma = isMoving ? moving : waiting;
      final rho = math.exp(-1 / (isMoving ? noiseSeconds : waitNoiseSeconds));
      final innovation = sigma * math.sqrt(1 - rho * rho);
      error = (
        east: rho * error.east + innovation * gaussian(random),
        north: rho * error.north + innovation * gaussian(random),
      );
      while (nextReading < readings.length &&
          secondsOf(readings[nextReading].recordedAt!) <= second) {
        latest = readings[nextReading];
        pending.add(latest);
        nextReading += 1;
        if (latest.type == TrackingActivityType.stationary) {
          stillSince ??= second;
        } else if (latest.type.indicatesMovement) {
          stillSince = null;
          // The first hint that the stop is over.
          if (atStopSince != null) wakeAt ??= second + wakeDelay;
        }
      }
      if (android) {
        final since = stillSince;
        if (atStopSince == null) {
          if (since != null && second - since >= 30) {
            atStopSince = second;
            stopReference = lastReported;
            wakeAt = null;
            wakeDelay = 5 + more.nextInt(26);
          }
        } else if (wakeAt case final awake? when second >= awake) {
          atStopSince = null;
          wakeAt = null;
          // Another stop takes new still readings.
          stillSince = null;
        }
      }
      final accuracy =
          speedAccuracy * math.exp(0.4 * gaussian(random)).clamp(0.4, 3);
      final speed = isMoving ? trip.speed : 0.0;
      final measured = speedBias *
          math.sqrt(
            math.pow(speed + gaussian(random) * accuracy * 0.35, 2) +
                math.pow(gaussian(random) * accuracy * 0.35, 2),
          );
      final course = trip.courseAt(second) + gaussian(random) * 4;
      final indoors = !isMoving && _insideWait(trip, second);
      final reported = math.max(
        2.0,
        (0.7 + random.nextDouble() * 0.6) * 1.6 * sigma,
      );
      final poorAccuracy = 25 + random.nextDouble() * 35;
      final poorEast = gaussian(random) * 15;
      final poorNorth = gaussian(random) * 15;
      // Without satellites: a position from Wi-Fi at the place, and from
      // cell towers on the way, which is hundreds of metres off.
      final coarseAccuracy = isMoving
          ? 400 + more.nextDouble() * 800
          : 25 + more.nextDouble() * 35;
      final coarseEast = gaussian(more) * coarseAccuracy / (isMoving ? 3 : 2);
      final coarseNorth = gaussian(more) * coarseAccuracy / (isMoving ? 3 : 2);
      final drifting = misreports && !isMoving;
      final drift = driftAt(second);
      final before = driftAt(second - 1);
      final driftSpeed = math.sqrt(
        math.pow(drift.east - before.east, 2) +
            math.pow(drift.north - before.north, 2),
      );
      final claimed = 3 + more.nextDouble() * 2;
      if (indoors && reception == SimulatedReception.silent) continue;
      final stopSince = atStopSince;
      final settled = android
          ? stopSince != null
          : stillSince != null && second - stillSince >= 90;
      final lowPower = stopSince != null && second - stopSince >= 600;
      final interval = !settled
          ? intervalSeconds
          : !android
              ? waitIntervalSeconds
              : lowPower
                  ? 60
                  : 15;
      final last = lastFixAt;
      final turned = trip.speed >= 3 &&
          isMoving &&
          referenceCourse != null &&
          _angle(course, referenceCourse).abs() >= 45;
      if (last != null && second - last < interval && !turned) continue;
      final poor = indoors && reception == SimulatedReception.poor;
      final place = trip.places[second];
      final Place here = lowPower
          ? (east: place.east + coarseEast, north: place.north + coarseNorth)
          : drifting
              ? (
                  east: place.east + drift.east + error.east / 3,
                  north: place.north + drift.north + error.north / 3,
                )
              : (
                  east: place.east + error.east + (poor ? poorEast : 0),
                  north: place.north + error.north + (poor ? poorNorth : 0),
                );
      if (android && stopSince != null) {
        // The phone hands over nothing that lies where the last fix lay.
        final from = lastReported;
        final moved =
            from == null ? double.infinity : metersBetween(here, from);
        if (moved < (lowPower ? 50 : 10)) continue;
        final reference = stopReference;
        final away = reference != null &&
            metersBetween(here, reference) >
                (lowPower ? 50 + coarseAccuracy : 30);
        final hasSpeed = !lowPower && !poor && measured >= 1;
        if (away || hasSpeed) wakeAt ??= second + wakeDelay;
      }
      final offBy = math.sqrt(
        math.pow(here.east - place.east, 2) +
            math.pow(here.north - place.north, 2),
      );
      fixes.add(
        fix(
          second,
          here,
          horizontalAccuracy: lowPower
              ? coarseAccuracy
              : drifting
                  ? math.max(3.0, offBy / claimed)
                  : poor
                      ? poorAccuracy
                      : reported,
          speed: lowPower || poor
              ? null
              : drifting
                  ? driftSpeed + gaussian(more).abs() * accuracy * 0.35
                  : measured,
          speedAccuracy: lowPower || poor ? null : accuracy,
          precise: !lowPower && !poor,
          atStop: settled,
        ),
      );
      if (isMoving && trip.speed >= 3) referenceCourse = course;
    }
    // The last fix of a route that ends at a stop: as good as the place
    // allows, so from cell towers where nothing else gets through.
    final ended = trip.seconds - 1;
    if (android &&
        finalFix &&
        atStopSince != null &&
        (lastFixAt == null || ended - lastFixAt! > 10)) {
      final place = trip.places[ended];
      final indoors = _insideWait(trip, ended);
      final poor = indoors && reception == SimulatedReception.poor;
      final none = indoors && reception == SimulatedReception.silent;
      final accuracy = none
          ? 400 + more.nextDouble() * 800
          : poor
              ? 25 + more.nextDouble() * 35
              : math.max(2.0, 1.6 * (waitNoise ?? noise));
      final off = none
          ? accuracy / 3
          : poor
              ? 15.0
              : 0.0;
      fixes.add(
        fix(
          ended,
          (
            east: place.east + error.east + gaussian(more) * off,
            north: place.north + error.north + gaussian(more) * off,
          ),
          horizontalAccuracy: accuracy,
          speed: none || poor ? null : speedAccuracy * 0.2,
          speedAccuracy: none || poor ? null : speedAccuracy,
          precise: !none && !poor,
          atStop: true,
        ),
      );
    }
    return fixes;
  }

  /// Indoors from 20 s into a wait until it ends.
  static bool _insideWait(SimulatedTrip trip, int second) => trip.waits.any(
        (wait) =>
            second >= wait.from + 20 && second <= wait.from + wait.seconds,
      );

  static double _angle(double first, double second) =>
      ((first - second) % 360 + 540) % 360 - 180;

  List<ActivitySnapshot> _readings(SimulatedTrip trip, math.Random random) {
    switch (evidence) {
      case SimulatedEvidence.none:
        return const <ActivitySnapshot>[];
      case SimulatedEvidence.refused:
        return <ActivitySnapshot>[refusedReading(simulatedStart)];
      case SimulatedEvidence.readings:
        final readings = <ActivitySnapshot>[];
        var second = random.nextInt(8);
        var lag = 10 + random.nextInt(31);
        var wasMoving = true;
        while (second < trip.seconds) {
          final seen = math.max(0, second - lag);
          final isMoving = trip.moving[seen];
          if (isMoving != wasMoving) {
            wasMoving = isMoving;
            lag = 10 + random.nextInt(31);
          }
          final unknown = random.nextDouble() < (isMoving ? 0.33 : 0.15);
          final type = unknown
              ? TrackingActivityType.unknown
              : !isMoving
                  ? TrackingActivityType.stationary
                  : vehicle
                      ? TrackingActivityType.inVehicle
                      : TrackingActivityType.walking;
          readings.add(
            ActivitySnapshot(
              type: type,
              confidence: unknown ? 40 : 78 + random.nextInt(23),
              recordedAt: simulatedStart.add(Duration(seconds: second)),
              source: _androidSource,
              rawType: unknown ? 'unknown' : type.name,
            ),
          );
          second += 5 + random.nextInt(16);
        }
        return readings;
    }
  }
}

extension on ActivitySnapshot {
  /// This reading as Android attaches it to a fix at [at]: aged at the fix,
  /// unless it was never available.
  ActivitySnapshot evaluated(DateTime at) =>
      evidenceState == ActivityEvidenceState.unavailable
          ? this
          : evaluatedAt(at, const TrackingConfig().activityFreshnessThreshold);
}

/// A trip as one phone recorded it.
final class SimulatedRecording {
  SimulatedRecording(this.trip, this.route);

  factory SimulatedRecording.of(
    SimulatedTrip trip,
    SimulatedPhone phone,
    int seed, {
    TrackingConfig config = const TrackingConfig(),
    int? restartEvery,
  }) {
    final route = RouteRecorder(
      config: config,
      startedAt: simulatedStart,
      restartEvery: restartEvery,
    );
    phone.report(trip, seed).forEach(route.add);
    route.complete();
    return SimulatedRecording(trip, route);
  }

  final SimulatedTrip trip;
  final RouteRecorder route;

  /// Error of the measured distance, in percent of the true one.
  double get measuredErrorPercent =>
      100 * (route.distanceMeters / trip.length - 1);

  /// How far the true way lies from the recorded line, one entry per
  /// [everyMeters] of it. Each true place is compared with the line recorded
  /// within [window] of that moment.
  List<double> pathErrors({
    double everyMeters = 5,
    double window = 30,
  }) {
    final legs = <(double, Place, double, Place)>[];
    TrackPoint? previous;
    for (final point in route.accepted) {
      if (previous != null && previous.segmentId == point.segmentId) {
        legs.add((
          secondsOf(previous.capturedAt),
          placeOf(previous.latitude, previous.longitude),
          secondsOf(point.capturedAt),
          placeOf(point.latitude, point.longitude),
        ));
      }
      previous = point;
    }
    final errors = <double>[];
    var next = 0.0;
    var first = 0;
    for (var second = 0; second < trip.seconds; second += 1) {
      if (trip.travelledAt[second] < next) continue;
      next += everyMeters;
      while (first < legs.length && legs[first].$3 < second - window) {
        first += 1;
      }
      var nearest = double.infinity;
      for (var index = first;
          index < legs.length && legs[index].$1 <= second + window;
          index += 1) {
        nearest = math.min(
          nearest,
          _toLeg(trip.places[second], legs[index].$2, legs[index].$4),
        );
      }
      if (nearest.isFinite) errors.add(nearest);
    }
    return errors;
  }

  static double _toLeg(Place place, Place from, Place to) {
    final east = to.east - from.east;
    final north = to.north - from.north;
    final length = east * east + north * north;
    final share = length == 0
        ? 0.0
        : (((place.east - from.east) * east +
                    (place.north - from.north) * north) /
                length)
            .clamp(0.0, 1.0);
    return metersBetween(
      place,
      (east: from.east + east * share, north: from.north + north * share),
    );
  }
}
