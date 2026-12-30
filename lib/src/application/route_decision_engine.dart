import 'dart:math' as math;

import '../domain/activity_snapshot.dart';
import '../domain/fix_quality.dart';
import '../domain/kinematic_policy.dart';
import '../domain/location_sample.dart';
import '../domain/motion_policy.dart';
import '../domain/stop_site.dart';
import '../domain/track_geodesy.dart';
import '../domain/track_point.dart';
import '../domain/track_stop.dart';
import '../domain/track_stop_places.dart';
import '../domain/tracking_config.dart';
import '../domain/tracking_continuity.dart';
import '../domain/uncertainty_model.dart';
import 'motion_gate.dart';

/// Decisions of quality policy 5 for one route, fix by fix.
///
/// Quality policy 5 keeps the canonical route consistent across chipsets:
/// the first far fix after a silence must prove itself (`K2`), a fix the route
/// could not have reached is held back (`K1`), and a later fix that agrees
/// with such a suspect re-anchors the route (`K3`). During a stay such an
/// agreement only clears the suspicion, because errors indoors agree with
/// each other too; the stay rules, [StopSitePolicyV5], decide whether the
/// place was left.
///
/// A fix that can't be at the place of a stay, however poor, says nothing
/// about it: it neither keeps the stay going nor moves its clock. A stop ends
/// with the first of the fixes that lead away.
///
/// Without the activity permission a phone sends no readings, or one that
/// says nothing. Then only what is measured counts: a pause starts where the
/// Doppler speed shows a standstill or the route stops advancing, and the
/// return to a place after a silence shows that the phone stayed there.
///
/// Every input is evidence stored with a fix (its attached activity snapshot
/// and the readings journaled with it), so a route decided live, decided
/// again after a restart, or reviewed offline gets the same answers.
///
/// Decisions are two-phase: [decide] plans without changing state, and
/// [commit] advances the state once the fix is stored, so a failed write never
/// leaves the engine ahead of the database.
final class RouteDecisionEngine {
  RouteDecisionEngine(this.config) : _gate = MotionGate(config);

  final TrackingConfig config;
  MotionGate _gate;

  /// Quality policy this engine applies.
  static const int policyVersion = 5;

  /// Accepted fixes kept for the recent speed and observed uncertainty.
  static const int recentAcceptedFixes = 30;

  /// Members kept per stay, oldest dropped first.
  static const int maximumStayMembers = 256;

  static const _poorAccuracy = 'poor_accuracy';

  /// Differences up to this between a fix's capture and receipt times are
  /// rounding, not a clock change.
  static const _clockTolerance = Duration(seconds: 1);

  /// Longest silence across which a stay explains a gap by itself.
  static const stayGapSilence = Duration(seconds: 60);

  String? _segmentId;
  DateTime? _segmentStartedAt;
  TrackPoint? _lastAccepted;

  // The segment's first accepted fix while every one since was at its place,
  // and how many there were.
  TrackPoint? _opening;
  int _openingFixes = 0;
  final List<TrackPoint> _recentAccepted = <TrackPoint>[];
  DateTime? _lastPassedAt;
  DateTime? _lastRawAt;

  // The newest stored fix from before the device's clock was last set back:
  // its receipt and capture times show whether the next fix comes after such
  // a change.
  DateTime? _clockReference;
  bool _clockChangeSeen = false;
  Duration _longestSilence = Duration.zero;
  bool _reacquisitionArmed = false;
  final List<_Suspect> _suspects = <_Suspect>[];
  _Stay? _stay;

  // Why capture had been blocked before the rejected fixes since the last
  // accepted one.
  String? _captureBlockedBy;

  ActivitySnapshot? _latestReading;
  ActivitySnapshot? _latestKnown;

  /// Accepted fixes since one came with an activity reading that says
  /// something, counted so that the stored fixes a restart reads back give
  /// the same answer.
  int _acceptedSinceKnown = recentAcceptedFixes;
  final List<DwellFix> _recentClean = <DwellFix>[];
  final DwellRun _fallbackDwell = DwellRun();

  // The route's clean fixes of the last [TrackingConfig.minimumStopDuration],
  // accepted or held in a pause, since the last stop or silence.
  List<DwellFix> _lately = const <DwellFix>[];
  DateTime? _lastMovingEvidenceAt;
  DateTime? _lastMovingTransitionAt;
  final List<DateTime> _movingReadingTimes = <DateTime>[];
  final List<String> _recentReadingKeys = <String>[];

  // What the readings say since the newest confident still reading, for a
  // silence that ends with the next fix.
  DateTime? _lastStillReadingAt;
  DateTime? _movingCandidateAt;
  DateTime? _movedAt;

  // When the movement before that still reading began.
  DateTime? _movedBeforeStillAt;

  // When two readings last showed movement, for where the first stop begins.
  DateTime? _lastMovementAt;

  // The riding readings since the last fix at the place: the run going on, its
  // newest reading, and when and from which still episode the ride set out.
  DateTime? _ridingRunSince;
  ActivitySnapshot? _lastRiding;
  DateTime? _ridingFrom;
  (DateTime, DateTime)? _stillBeforeRiding;

  // The same of the first ride among them, whatever came after it.
  DateTime? _rodeAt;
  (DateTime, DateTime)? _stillBeforeRide;

  // Without a stay: when the first fix came that can't be at the last route
  // point, with none there since.
  DateTime? _elsewhereSince;

  // The newest fix that was at the current stay's place.
  TrackPoint? _heldAtPlace;

  /// Whether a stay is current.
  bool get stayCurrent => _stay != null;

  /// Whether the current stay has an open stop record.
  bool get stopRecordOpen => _stay?.recordOpen ?? false;

  /// Plans the decision for [sample], the next fix of segment [segmentId].
  ///
  /// [readings] are activity readings journaled with the fix; the fix's own
  /// attached snapshot is added. [anchor] is the stored last accepted point of
  /// the segment, when the caller has it: a different one means the route
  /// changed outside this engine, and the engine starts over from it.
  DecisionStep decide(
    LocationSample sample, {
    required String segmentId,
    DateTime? segmentStartedAt,
    List<ActivitySnapshot> readings = const <ActivitySnapshot>[],
    TrackPoint? anchor,
    bool syncAnchor = false,
  }) {
    if (segmentId != _segmentId) {
      _beginSegment(segmentId, segmentStartedAt);
    } else if (segmentStartedAt != null) {
      _segmentStartedAt ??= segmentStartedAt;
    }
    final step = _decide(
      sample,
      readings: readings,
      anchor: anchor,
      syncAnchor: syncAnchor,
    );
    return step
      .._captureBlockedBy = sample.captureBlockedBy ?? _captureBlockedBy
      .._heldAtPlace = _heldAtPlace;
  }

  DecisionStep _decide(
    LocationSample sample, {
    required List<ActivitySnapshot> readings,
    required TrackPoint? anchor,
    required bool syncAnchor,
  }) {
    if (syncAnchor && anchor?.id != _lastAccepted?.id) {
      // The stored route moved on without this engine: restart from it.
      _clearStay();
      _suspects.clear();
      _reacquisitionArmed = false;
      _lastAccepted = anchor;
      _opening = null;
      _recentAccepted
        ..clear()
        ..addAll(<TrackPoint>[if (anchor != null) anchor]);
    }
    final capturedAt = sample.capturedAt;
    final clockMovedBack = _clockMovedBack(sample);
    if (clockMovedBack && !_clockChangeSeen) {
      // Every remembered time now lies in the future.
      _clockChangeSeen = true;
      _forgetReadings();
    }
    _applyReadings(
      sample,
      clockMovedBack
          ? readings
              .where((reading) =>
                  !(reading.recordedAt?.isAfter(sample.nativeReceivedAt!) ??
                      false))
              .toList()
          : readings,
    );
    _gate.evaluate(capturedAt);

    final base = FixQualityPolicy(config, version: policyVersion).evaluate(
      sample: sample,
      previous: clockMovedBack ? null : _lastAccepted,
      // A stored receipt time keeps the future-time check deterministic.
      now: sample.nativeReceivedAt ?? capturedAt,
    );
    final stay = _stay;
    final passes = base.acceptedForGeometry;
    if (config.captureIntent != RouteCaptureIntent.adaptive) {
      return DecisionStep._(
        decision: base,
        kind: passes ? _Kind.accepted : _Kind.rejected,
        passedVersion1: passes,
        capturedAt: capturedAt,
      );
    }
    final last = _lastAccepted;
    if (clockMovedBack) {
      // The fix can't be compared with any before it: the first good one
      // opens a new segment, and a stop ends with what the old clock showed.
      return DecisionStep._(
        decision: base,
        kind: passes ? _Kind.accepted : _Kind.rejected,
        passedVersion1: passes,
        capturedAt: capturedAt,
        clockMovedBack: true,
        stopChange: passes && (stay?.recordOpen ?? false)
            ? const TrackStopClose(departure: false)
            : null,
      );
    }
    if (!passes && _isVague(sample) && !_gate.stillEpisodeActive) {
      // Too coarse to say where the device is, as a position from cell
      // towers once the satellites are off: within its accuracy it lies at
      // the place and kilometres from it. It neither extends a stop nor
      // shows that the device left, and the evidence since the last fix that
      // did say something stays as it is. Only while the readings say that
      // the device stands still is it one more fix of the stay, as before:
      // then they are what shows it, not the position.
      return DecisionStep._(
        decision: stay == null
            ? base
            : _withFlags(base, TrackPointQualityFlag.duringStop),
        kind: _Kind.rejected,
        passedVersion1: false,
        capturedAt: capturedAt,
        vague: true,
      );
    }
    if (!passes) {
      // A fix too poor for the route can still show that the device stays
      // about where it was: a visit whose every indoor fix is poor is a stay
      // at the last route point.
      final poor = base.rejectionReason == _poorAccuracy;
      final started = stay == null &&
              poor &&
              last != null &&
              (_gate.stillEpisodeActive ||
                  (_showsPlace(sample) &&
                      capturedAt.difference(last.capturedAt) >=
                          KinematicPolicy.reacquisitionSilence(
                            config.movingInterval,
                          ))) &&
              !_isAway(sample)
          ? _plannedStay(sample, last, _effectiveSigma(sample), capturedAt)
          : null;
      final current = stay ?? started;
      final away = _isAway(sample);
      final (promote, change) = current == null || away
          ? (null, null)
          : current.recordOpen
              ? (null, const TrackStopExtend())
              : poor
                  ? _becomeStop(
                      current,
                      current.members,
                      capturedAt: capturedAt,
                      silentArrival: false,
                    )
                  : (null, null);
      return DecisionStep._(
        decision: current == null || (away && !_leaving(capturedAt))
            ? base
            : _withFlags(base, TrackPointQualityFlag.duringStop),
        kind: _Kind.rejected,
        passedVersion1: false,
        capturedAt: capturedAt,
        stopChange: change,
        promote: promote,
        startedStay: started,
        away: away,
        showsPlace: poor && !away && _showsPlace(sample),
        leftAt: away ? _leftInSilence(sample) : null,
        movedAt: away ? _movedInSilence(sample) : null,
      );
    }

    if (last == null) {
      // The first fix of a segment opens the route.
      return DecisionStep._(
        decision: base,
        kind: _Kind.accepted,
        passedVersion1: true,
        capturedAt: capturedAt,
      );
    }

    final fixSigma = _effectiveSigma(sample);
    final reference = _reference(last, fixSigma);
    final distanceToReference = _meters(
      reference.latitude,
      reference.longitude,
      sample.latitude,
      sample.longitude,
    );
    final distance = math.max(0.0, distanceToReference - reference.radius);
    final elapsed = capturedAt.difference(reference.time);
    final uncertainty =
        KinematicPolicy.uncertaintyMeters(reference.sigma, fixSigma);
    final referenceSpeed = _referenceSpeed(last.capturedAt);
    final mode = KinematicPolicy.modeOf(
      _freshReading(capturedAt),
      referenceSpeed: referenceSpeed,
    );
    final contextBound = KinematicPolicy.contextSpeedBound(
      mode: mode,
      referenceSpeed: referenceSpeed,
      elapsed: elapsed,
    );
    final ownBound = KinematicPolicy.ownSpeedBound(
          speed: sample.speed,
          speedAccuracy: sample.speedAccuracy,
        ) ??
        0;
    final reachable = KinematicPolicy.reachable(
      distanceMeters: distance,
      uncertainty: uncertainty,
      speedBound: math.max(contextBound, ownBound),
      elapsed: elapsed,
    );
    final armed = _reacquisitionArmed || _afterSilence(capturedAt);
    final far = distance >=
        math.max(KinematicPolicy.reacquisitionMinimumMeters, uncertainty);
    final provisional = armed &&
        far &&
        !KinematicPolicy.vouchedAfterSilence(
          distanceMeters: distance,
          uncertainty: uncertainty,
          elapsed: elapsed,
          speed: sample.speed,
          speedAccuracy: sample.speedAccuracy,
        );
    final stayBefore = stay != null;
    if (!reachable || provisional) {
      final doppler = KinematicPolicy.classify(
        speed: sample.speed,
        speedAccuracy: sample.speedAccuracy,
      );
      final point = KinematicPoint(
        latitude: sample.latitude,
        longitude: sample.longitude,
        capturedAt: capturedAt,
      );
      if (_reanchors(
        point: point,
        doppler: doppler,
        fixSigma: fixSigma,
        mode: mode,
        referenceSpeed: referenceSpeed,
        uncertainty: uncertainty,
        ownBound: ownBound,
      )) {
        final impossible = KinematicPolicy.impossible(
          distanceMeters: distance,
          uncertainty: uncertainty,
          elapsed: elapsed,
        );
        // At a place, fixes that agree with each other only clear the
        // suspicion: errors indoors agree too. The stay rules decide.
        if (stay != null && _gate.policyVersion >= 2) {
          return _stayDecision(
            base,
            sample,
            stay,
            started: null,
            fixSigma: fixSigma,
            armed: armed,
            stayBefore: stayBefore,
            impossibleJump: impossible,
          );
        }
        return _accepted(
          base,
          sample,
          kind: _Kind.reanchor,
          armed: armed,
          stayBefore: stayBefore,
          impossibleJump: impossible,
        );
      }
      final away = _isAway(sample);
      final flags = TrackPointQualityFlag.implausibleSpeed |
          (stay != null && (!away || _leaving(capturedAt))
              ? TrackPointQualityFlag.duringStop
              : 0);
      return DecisionStep._(
        decision: FixQualityDecision(
          acceptedForGeometry: false,
          acceptedForMotionEvidence: false,
          issues: <String>[
            ...base.issues,
            provisional && reachable
                ? KinematicPolicy.unconfirmedAfterGapIssue
                : KinematicPolicy.kinematicOutlierReason,
          ],
          policyVersion: policyVersion,
          qualityFlags: base.qualityFlags | flags,
          rejectionReason: KinematicPolicy.kinematicOutlierReason,
        ),
        kind: _Kind.suspect,
        passedVersion1: true,
        capturedAt: capturedAt,
        armed: armed,
        suspect: _Suspect(
          point,
          fixSigma,
          after: _lastRawAt,
          leftAt: _leftInSilence(sample),
        ),
        stopChange: stay != null && stay.recordOpen && !away
            ? const TrackStopExtend()
            : null,
        away: away,
        leftAt: away ? _leftInSilence(sample) : null,
        movedAt: away ? _movedInSilence(sample) : null,
      );
    }

    // A clean fix: kinematically plausible. Routes still on motion policy 1
    // keep no stays, as under quality policy 3.
    if (_gate.policyVersion < 2) {
      return _accepted(base, sample,
          kind: _Kind.accepted, armed: armed, stayBefore: false);
    }
    var current = stay;
    _Stay? started;
    if (current == null) {
      started = _plannedStay(sample, last, fixSigma, capturedAt);
      current = started;
    }
    if (current == null) {
      return _accepted(base, sample,
          kind: _Kind.accepted, armed: armed, stayBefore: false);
    }
    return _stayDecision(
      base,
      sample,
      current,
      started: started,
      fixSigma: fixSigma,
      armed: armed,
      stayBefore: stayBefore,
    );
  }

  /// Advances the state after the fix of [step] was stored as [stored].
  ///
  /// A replayed duplicate was decided, and its state advanced, when it was
  /// first stored.
  void commit(DecisionStep step, TrackPoint stored, {bool duplicate = false}) {
    if (duplicate) return;
    final capturedAt = stored.capturedAt;
    if (step.clockMovedBack || step.impossibleJump) {
      // Until a fix is accepted, the change still separates the next one.
      if (!stored.accepted) return;
      _beginSegment(stored.segmentId, capturedAt);
    }
    _captureBlockedBy = stored.accepted ? null : step.captureBlockedBy;
    final receivedAt = stored.nativeReceivedAt;
    final reference = _clockReference;
    if (receivedAt != null &&
        !capturedAt.isAfter(receivedAt.add(_clockTolerance)) &&
        (reference == null || capturedAt.isAfter(reference))) {
      _clockReference = capturedAt;
    }
    // A rejected fix that says nothing about the place changes nothing.
    if (step._vague && !stored.accepted) return;
    // Only a fix that can be at the place says the device was still there: a
    // poor fix of the ride that follows a stop neither ends the silence since
    // the stop nor moves its clock.
    final away = step._away && !stored.accepted;
    if (!away) {
      final lastRaw = _lastRawAt;
      if (lastRaw != null && capturedAt.isAfter(lastRaw)) {
        final silence = capturedAt.difference(lastRaw);
        if (silence > _longestSilence) _longestSilence = silence;
      }
      if (lastRaw == null || capturedAt.isAfter(lastRaw)) {
        _lastRawAt = capturedAt;
      }
      // Readings during the next silence count from this fix on.
      _movedAt = null;
      _movedBeforeStillAt = null;
      _forgetRide();
      _elsewhereSince = null;
    } else if (_stay == null) {
      _elsewhereSince ??= capturedAt;
    }
    if (step.passedVersion1) _lastPassedAt = capturedAt;
    if (step.passedVersion1 && step._kind != _Kind.suspect) {
      _addClean(stored);
    }
    if (stored.accepted) _acceptedSinceKnown += 1;

    final started = step._startedStay;
    if (started != null) _stay = started;
    final stay = _stay;

    if (stored.accepted) {
      final recorded = step.stopChange is TrackStopRecord;
      _acceptStored(
        stored,
        endedStay: stay != null ||
            step._kind == _Kind.leave ||
            step._plannedHold ||
            recorded,
      );
      if (stay == null) {
        _trackFallbackDwell(stored, unknown: step.unknownEvidence);
      } else {
        _fallbackDwell.reset();
      }
      if (recorded || (stay?.isStop ?? false)) _lately = const <DwellFix>[];
      _lately = _latelyWith(RouteDecisionInputs.sampleOf(stored));
      if (_stay == null && step._kind == _Kind.accepted) _stopFromRoute(stored);
      return;
    }
    switch (step._kind) {
      case _Kind.suspect:
        final suspect = step._suspect;
        if (suspect != null) _suspects.add(suspect);
        if (step.armed) _reacquisitionArmed = true;
      case _Kind.held || _Kind.outlier || _Kind.heldReanchor:
        _suspects.clear();
        _reacquisitionArmed = false;
      case _Kind.rejected || _Kind.accepted || _Kind.reanchor || _Kind.leave:
        break;
    }
    if (stay == null) return;
    if (away) {
      final awayRun = stay.away ??= _Away(
        since: capturedAt,
        leftAt: step._leftAt,
        movedAt: step._movedAt,
      );
      final moved = step._movedAt;
      if (awayRun.leftBy == null &&
          moved != null &&
          moved.difference(awayRun.since) <=
              StopSitePolicyV5.confirmedReadingFreshness) {
        // Without a silence in between, the last fix that could still be at
        // the place comes closer: such a fix may lie well outside it.
        final heldAt = stay.lastHeldAt;
        final left =
            heldAt != null && awayRun.since.difference(heldAt) < stayGapSilence
                ? heldAt
                : awayRun.since;
        awayRun.leftBy = moved.isBefore(left) ? moved : left;
      }
      final outside = step._outside;
      if (outside != null) stay.outsideRun.add(outside);
      return;
    }
    final lastHeldAt = stay.lastHeldAt;
    stay
      ..away = null
      ..heldCount += 1
      ..placeCount += step._showsPlace ? 1 : 0
      ..firstHeldAt ??= capturedAt
      ..firstHeldSequence ??= stored.sequence
      ..lastHeldSequence = stored.sequence
      ..lastHeldAt = lastHeldAt == null || capturedAt.isAfter(lastHeldAt)
          ? capturedAt
          : lastHeldAt;
    final inside = step._kind == _Kind.held || step._kind == _Kind.heldReanchor;
    if (inside) stay.insideAt = stay.lastHeldAt;
    if (inside || step._showsPlace) _heldAtPlace = stored;
    switch (step._kind) {
      case _Kind.held:
        final member = step._member;
        if (member != null) {
          stay.addMember(member);
          _lately = _latelyWith(RouteDecisionInputs.sampleOf(stored));
        }
        stay.outsideRun.clear();
      case _Kind.outlier:
        final outside = step._outside;
        if (outside != null) stay.outsideRun.add(outside);
      case _Kind.heldReanchor:
        final centre = step._reanchorCentre;
        if (centre != null) {
          stay
            ..centre = centre
            ..members.clear()
            ..members.addAll(step._reanchorMembers)
            ..reanchored = true;
        }
        stay.outsideRun.clear();
      case _Kind.rejected ||
            _Kind.suspect ||
            _Kind.accepted ||
            _Kind.reanchor ||
            _Kind.leave:
        break;
    }
    if (_gate.stillEpisodeActive) stay.stillSeen = true;
    final promote = step.promote;
    if (promote != null) {
      stay
        ..isStop = true
        ..centre = promote;
      stay.outsideRun.clear();
    }
    if (stay.isStop) _lately = const <DwellFix>[];
    if (step.stopChange is TrackStopOpen) stay.recordOpen = true;
  }

  /// Ends the current stay without a departure, as a pause or the end of a
  /// day closes its stop.
  void endStay() {
    _clearStay();
  }

  /// Without activity evidence a stay fails open, as native capture does.
  /// Returns whether a stay with an open record ended.
  bool activitySourceFailed(DateTime at) {
    final stay = _stay;
    if (stay == null) return false;
    _clearStay();
    _gate.endStillEpisode(at);
    return stay.recordOpen;
  }

  /// Rebuilds the state from [tail], the newest stored points of segment
  /// [segmentId] in sequence order, as after a restart. Each point is decided
  /// again from its stored evidence; its stored decision wins where they
  /// differ, and [openStop] decides whether a stop record is open. The tail
  /// may begin during a stop, so [lastClosedStop] tells when that one ended.
  void restore({
    required List<RestoredFix> tail,
    required String segmentId,
    DateTime? segmentStartedAt,
    TrackStop? openStop,
    TrackStop? lastClosedStop,
  }) {
    _reset();
    _beginSegment(segmentId, segmentStartedAt);
    for (final fix in tail) {
      final point = fix.point;
      if (point.segmentId != segmentId) continue;
      final step = decide(
        fix.sample,
        segmentId: segmentId,
        segmentStartedAt: segmentStartedAt,
        readings: fix.readings,
      );
      if (point.id == lastClosedStop?.departurePointId) {
        _lately = const <DwellFix>[];
      }
      commit(_reconciled(step, point), point);
    }
    final stay = _stay;
    if (openStop != null && openStop.segmentId == segmentId) {
      final centre = StopSiteAnchor(
        latitude: openStop.latitude,
        longitude: openStop.longitude,
        sigmaMeters: openStop.centreSigmaMeters,
      );
      if (stay == null) {
        _stay = _Stay(
          centre: centre,
          anchorPointId: openStop.arrivalPointId,
          startedAt: openStop.startedAt,
          anchorMember: null,
          networkAnchored: _onNetwork(_lastAccepted),
        )
          ..isStop = true
          ..recordOpen = true
          ..stillSeen = openStop.kind == TrackStopKind.still
          ..heldCount = openStop.evidenceCount
          ..firstHeldSequence = openStop.firstSequence
          ..lastHeldSequence = openStop.lastSequence
          ..lastHeldAt = openStop.lastSeenAt
          ..insideAt = openStop.lastSeenAt;
      } else {
        // A row that continues an earlier visit holds the centre of both; the
        // stay goes on around its own.
        if (!stay.recordOpen) stay.centre = centre;
        stay
          ..isStop = true
          ..recordOpen = true;
      }
    } else if (stay != null && stay.recordOpen) {
      // The record was closed by a lifecycle event the tail doesn't show.
      _clearStay();
    }
  }

  void _reset() {
    _acceptedSinceKnown = recentAcceptedFixes;
    _clockReference = null;
    _clockChangeSeen = false;
    _segmentId = null;
    _segmentStartedAt = null;
    _lastAccepted = null;
    _opening = null;
    _recentAccepted.clear();
    _lastPassedAt = null;
    _lastRawAt = null;
    _longestSilence = Duration.zero;
    _reacquisitionArmed = false;
    _suspects.clear();
    _stay = null;
    _recentClean.clear();
  }

  /// Whether the device's clock was set back between the last fix and
  /// [sample]: it was received before that fix, on the same clock, was even
  /// captured. A fix that is only delivered late is received after it.
  ///
  /// Without this, every fix until the clock caught up again was out of order
  /// and rejected: half an hour of route for half an hour of clock.
  bool _clockMovedBack(LocationSample sample) {
    final reference = _clockReference;
    final receivedAt = sample.nativeReceivedAt;
    return reference != null &&
        receivedAt != null &&
        receivedAt.isBefore(reference.subtract(_clockTolerance));
  }

  void _forgetReadings() {
    _gate = MotionGate(config);
    _latestReading = null;
    _latestKnown = null;
    _lastMovingEvidenceAt = null;
    _lastMovingTransitionAt = null;
    _movingReadingTimes.clear();
    _recentReadingKeys.clear();
    _lastStillReadingAt = null;
    _movingCandidateAt = null;
    _movedAt = null;
    _movedBeforeStillAt = null;
    _lastMovementAt = null;
    _forgetRide();
  }

  void _forgetRide() {
    _ridingRunSince = null;
    _lastRiding = null;
    _ridingFrom = null;
    _stillBeforeRiding = null;
    _rodeAt = null;
    _stillBeforeRide = null;
  }

  void _beginSegment(String segmentId, DateTime? startedAt) {
    _captureBlockedBy = null;
    _clockReference = null;
    _clockChangeSeen = false;
    _fallbackDwell.reset();
    _lately = const <DwellFix>[];
    _segmentId = segmentId;
    _segmentStartedAt = startedAt;
    _lastAccepted = null;
    _opening = null;
    _recentAccepted.clear();
    _lastPassedAt = null;
    _lastRawAt = null;
    _longestSilence = Duration.zero;
    _reacquisitionArmed = false;
    _suspects.clear();
    _stay = null;
    _elsewhereSince = null;
    _heldAtPlace = null;
    _recentClean.clear();
  }

  void _clearStay() {
    _stay = null;
  }

  /// Whether [capturedAt] ends a silence long enough that a far fix must
  /// prove itself.
  bool _afterSilence(DateTime capturedAt) {
    final lastPassedAt = _lastPassedAt;
    return lastPassedAt != null &&
        capturedAt.difference(lastPassedAt) >= _reacquisitionSilence;
  }

  /// The silence after which a far fix must prove itself, longer during a
  /// stay, where fewer fixes come.
  Duration get _reacquisitionSilence => _stay == null
      ? KinematicPolicy.reacquisitionSilence(config.movingInterval)
      : KinematicPolicy.stayReacquisitionSilence(
          movingInterval: config.movingInterval,
          stationaryInterval: config.stationaryInterval,
        );

  /// Whether a stay's place was left at most [stayGapSilence] before [at], by
  /// its newest fix there: dropped fixes of so short a departure are no hole
  /// in the route.
  bool _leaving(DateTime at) {
    final lastHeldAt = _stay?.lastHeldAt;
    return lastHeldAt != null && at.difference(lastHeldAt) < stayGapSilence;
  }

  /// Whether a fix can't be at the place the route was last at: the current
  /// stay, or the last accepted point.
  bool _isAway(LocationSample sample) {
    final stay = _stay;
    if (stay != null) return _isAwayFrom(stay, sample);
    final last = _lastAccepted;
    return last != null && !_mayBeAt(last.latitude, last.longitude, sample);
  }

  /// Whether a fix carries evidence either way: a recent activity reading
  /// that says something, a usable Doppler speed that shows movement or could
  /// be stillness, or the return to the last route point after a silence.
  ///
  /// A walking pace measured too imprecisely to prove it, 1.1 ± 0.4 m/s, says
  /// neither: read as quiet, it made every fix of a walk without the activity
  /// permission start a stay and kept one fix in five.
  bool _knownEvidence(LocationSample sample) {
    if (_acceptedSinceKnown < recentAcceptedFixes) return true;
    final last = _lastAccepted;
    if (last != null &&
        sample.capturedAt.difference(last.capturedAt) >=
            KinematicPolicy.reacquisitionSilence(config.movingInterval)) {
      return true;
    }
    final speed = sample.speed;
    final speedAccuracy = sample.speedAccuracy;
    if (!KinematicPolicy.isUsable(
      KinematicPolicy.classify(speed: speed, speedAccuracy: speedAccuracy),
    )) {
      return false;
    }
    return speed! < StopSitePolicyV5.pauseLeavingSpeedMetersPerSecond ||
        StopSitePolicyV5.dopplerLeaves(
          speed: speed,
          speedAccuracy: speedAccuracy,
          stop: false,
        );
  }

  /// Whether no activity reading of the route's last fixes says anything.
  bool get _withoutReadings => _acceptedSinceKnown >= recentAcceptedFixes;

  /// Whether a fix is too coarse to tell one place from another, although it
  /// says how coarse it is: more than [StopSitePolicyV5.placeAccuracyMeters].
  static bool _isVague(LocationSample sample) {
    final accuracy = sample.horizontalAccuracy;
    return accuracy != null &&
        accuracy.isFinite &&
        accuracy > StopSitePolicyV5.placeAccuracyMeters;
  }

  /// Whether a fix too poor for the route still tells places apart.
  static bool _showsPlace(LocationSample sample) {
    final accuracy = sample.horizontalAccuracy;
    return accuracy != null &&
        accuracy.isFinite &&
        accuracy > 0 &&
        accuracy <= StopSitePolicyV5.placeAccuracyMeters;
  }

  void _addClean(TrackPoint stored) {
    _recentClean.add(
      DwellFix(
        latitude: stored.latitude,
        longitude: stored.longitude,
        sigmaMeters: KinematicPolicy.minimumSigmaMeters,
        capturedAt: stored.capturedAt,
      ),
    );
    final from = stored.capturedAt.subtract(const Duration(seconds: 150));
    _recentClean.removeWhere((fix) => fix.capturedAt.isBefore(from));
  }

  /// The clean fixes of the [window] before [at], and the fix at [at].
  List<DwellFix> _recentWay(
    double latitude,
    double longitude,
    DateTime at, {
    required Duration window,
  }) =>
      <DwellFix>[
        for (final fix in _recentClean)
          if (fix.capturedAt.isBefore(at) &&
              at.difference(fix.capturedAt) <= window)
            fix,
        DwellFix(
          latitude: latitude,
          longitude: longitude,
          sigmaMeters: KinematicPolicy.minimumSigmaMeters,
          capturedAt: at,
        ),
      ];

  /// Whether the route goes on at [sample], a quiet fix near its last point:
  /// a slow walk is quiet too when no reading and no precise Doppler speed
  /// shows it, but it leaves where it was [StopSitePolicyV5.advanceSpan]
  /// before.
  bool _advances(LocationSample sample) {
    final at = sample.capturedAt;
    final way = _recentWay(
      sample.latitude,
      sample.longitude,
      at,
      window: StopSitePolicyV5.advanceWindow,
    );
    if (at.difference(way.first.capturedAt) < StopSitePolicyV5.advanceSpan) {
      // Too little of the way is known to tell. Without readings a pause
      // waits until more is, unless the fix ends a silence.
      final last = _lastAccepted;
      return _withoutReadings &&
          last != null &&
          at.difference(last.capturedAt) <
              KinematicPolicy.reacquisitionSilence(config.movingInterval);
    }
    final before = way.lastWhere(
      (fix) => at.difference(fix.capturedAt) >= StopSitePolicyV5.advanceSpan,
    );
    final meters = _meters(
      before.latitude,
      before.longitude,
      sample.latitude,
      sample.longitude,
    );
    return meters / (at.difference(before.capturedAt).inMilliseconds / 1000) >=
        StopSitePolicyV5.advanceSpeedMetersPerSecond;
  }

  /// Whether the route clearly advances up to [point]: the net velocity of its
  /// last clean fixes, less twice its error.
  bool _advancesTo(KinematicPoint point) {
    final way = _recentWay(
      point.latitude,
      point.longitude,
      point.capturedAt,
      window: StopSitePolicyV5.unreadExitWindow,
    );
    return point.capturedAt.difference(way.first.capturedAt) >=
            StopSitePolicyV5.unreadExitSpan &&
        DwellRun.progressSpeedMetersPerSecond(way) >=
            StopSitePolicyV5.unreadProgressMetersPerSecond;
  }

  /// Whether the newest reading that says something is a recent still one.
  bool _stillCurrent(DateTime at) {
    final reading = _latestKnown;
    final recordedAt = reading?.recordedAt;
    if (reading == null || recordedAt == null) return false;
    if (!MotionPolicyV2.isConfidentStill(
          reading,
          stationaryConfidenceThreshold: config.stationaryConfidenceThreshold,
        ) &&
        !MotionPolicyV2.isStillTransitionEnter(reading)) {
      return false;
    }
    return reading.source == MotionPolicyV2.coreMotionSource ||
        at.difference(recordedAt) <= config.activityFreshnessThreshold;
  }

  /// Without activity evidence, confined fixes with no net progress start a
  /// pause, or make a stop when they already lasted the configured minimum;
  /// the fixes until then stay in the route.
  void _trackFallbackDwell(TrackPoint stored, {required bool unknown}) {
    if (!unknown || _gate.policyVersion < 2) {
      _fallbackDwell.reset();
      return;
    }
    final sigma = _pointSigma(stored);
    _fallbackDwell.add(
      DwellFix(
        latitude: stored.latitude,
        longitude: stored.longitude,
        sigmaMeters: sigma,
        capturedAt: stored.capturedAt,
      ),
    );
    const pause = StopSitePolicyV5.unreadPauseSpan;
    final minimum = config.minimumStopDuration;
    final dwell = _fallbackDwell.dwellAnchor(
      minimumDuration: pause < minimum ? pause : minimum,
    );
    if (dwell == null) return;
    final members = _fallbackDwell.fixes;
    _fallbackDwell.reset();
    _stay = _Stay(
      centre: dwell,
      anchorPointId: stored.id,
      startedAt: _arrivedAt(members.first.capturedAt),
      anchorMember: null,
      networkAnchored: _onNetwork(stored),
    )
      ..isStop = members.last.capturedAt.difference(members.first.capturedAt) >=
          minimum
      ..members.addAll(members);
  }

  void _acceptStored(TrackPoint stored, {required bool endedStay}) {
    final opening = _opening;
    if (_lastAccepted == null) {
      _opening = stored;
      _openingFixes = 1;
    } else if (opening != null) {
      _openingFixes += 1;
      // A restart reads back [recentAcceptedFixes]: with as many, it can't
      // tell whether the segment began with them.
      if (_openingFixes >= recentAcceptedFixes ||
          _meters(
                opening.latitude,
                opening.longitude,
                stored.latitude,
                stored.longitude,
              ) >
              StopSitePolicyV5.radiusFloorMeters) {
        _opening = null;
      }
    }
    _lastAccepted = stored;
    _heldAtPlace = null;
    _recentAccepted.add(stored);
    while (_recentAccepted.length > recentAcceptedFixes) {
      _recentAccepted.removeAt(0);
    }
    _suspects.clear();
    _reacquisitionArmed = false;
    _longestSilence = Duration.zero;
    if (endedStay) {
      _clearStay();
      _gate.endStillEpisode(stored.capturedAt);
    }
  }

  DecisionStep _reconciled(DecisionStep step, TrackPoint stored) {
    final storedAccepted = stored.accepted;
    final plannedAccepted = step.decision.acceptedForGeometry;
    if (storedAccepted == plannedAccepted) return step;
    // The stored decision wins: a route recorded by another build of this
    // policy, or written outside the engine.
    return DecisionStep._(
      decision: step.decision,
      kind: storedAccepted
          ? _Kind.accepted
          : switch (stored.rejectionReason) {
              FixQualityIssue.stationaryHold => _Kind.held,
              FixQualityIssue.stationaryOutlier => _Kind.outlier,
              KinematicPolicy.kinematicOutlierReason => _Kind.suspect,
              _ => _Kind.rejected,
            },
      passedVersion1: step.passedVersion1,
      capturedAt: step.capturedAt,
      armed: step.armed,
      suspect: step._suspect ??
          _Suspect(
            KinematicPoint(
              latitude: stored.latitude,
              longitude: stored.longitude,
              capturedAt: stored.capturedAt,
            ),
            KinematicPolicy.minimumSigmaMeters,
          ),
      startedStay: storedAccepted ? null : step._startedStay,
      plannedHold: storedAccepted &&
          (step._kind == _Kind.held || step._kind == _Kind.outlier),
    );
  }

  DecisionStep _accepted(
    FixQualityDecision base,
    LocationSample sample, {
    required _Kind kind,
    required bool armed,
    required bool stayBefore,
    bool impossibleJump = false,
    bool relocated = false,
  }) {
    final stay = _stay;
    TrackStopChange? change;
    if (stay == null) {
      change = _silentStay(sample);
    } else if (!stay.recordOpen) {
      change = _recordAtDeparture(stay, sample);
    } else {
      change = TrackStopClose(
        departure: true,
        endedAt: _endOfStop(stay, sample, relocated: relocated),
      );
    }
    return DecisionStep._(
      decision: base,
      kind: kind,
      passedVersion1: true,
      capturedAt: sample.capturedAt,
      armed: armed,
      stopChange: change,
      stayCurrentBefore: stayBefore,
      // A stay recorded as a stop as it is left explains its gap as a stop.
      stayExplainsGap: stay != null
          ? _stayExplainsGap(
              stay,
              sample,
              stop: stay.isStop || change is TrackStopRecord,
            )
          : (_stillWithinRadius(sample) && !_wentAway(sample)) ||
              (change is TrackStopRecord && _reachedInTime(change, sample)),
      unknownEvidence: !_knownEvidence(sample),
      impossibleJump: impossibleJump,
    );
  }

  /// When the recorded stop of [stay] ended, if not at its departure fix
  /// [departure].
  DateTime? _endOfStop(
    _Stay stay,
    LocationSample departure, {
    required bool relocated,
  }) {
    if (_stayExplainsGap(stay, departure, stop: true)) {
      return _firstAway(stay, departure);
    }
    // Left during an outage the stop doesn't explain: it ended with the last
    // evidence of it, not with the first fix after the outage.
    final away = stay.away;
    final left = away == null
        ? _leftInSilence(departure)
        : away.leftBy ?? (relocated ? away.movedAt : away.leftAt);
    return left ?? stay.lastHeldAt;
  }

  /// When the first of the fixes away from [stay] up to [departure] came.
  /// Phones differ in how soon their fixes prove a departure, less in when
  /// the first one can't be at the place any more. Null without any, or when
  /// they stayed away for longer: those may be errors at the place.
  static DateTime? _firstAway(_Stay stay, LocationSample departure) {
    final since = stay.away?.since;
    return since != null &&
            departure.capturedAt.difference(since) <=
                StopSitePolicyV5.leavingWindow
        ? since
        : null;
  }

  DecisionStep _stayDecision(
    FixQualityDecision base,
    LocationSample sample,
    _Stay stay, {
    required _Stay? started,
    required double fixSigma,
    required bool armed,
    required bool stayBefore,
    bool impossibleJump = false,
  }) {
    final capturedAt = sample.capturedAt;
    final network = _isNetwork(sample);
    final gnss = _isGnss(sample);
    final centreSigma = _centreSigma(stay);
    final radius = StopSitePolicyV5.holdRadiusMeters(
      centreSigmaMeters: centreSigma,
      fixSigmaMeters: fixSigma,
    );
    final distance = _meters(
      stay.centre.latitude,
      stay.centre.longitude,
      sample.latitude,
      sample.longitude,
    );
    // Only satellite fixes are members: they set the radius and make a stay a
    // stop; any other fix is only held. Where the route itself is made of
    // network fixes there is nothing better, so all of its fixes count.
    final byNetwork = network && !stay.networkAnchored;
    final member = !gnss && !stay.networkAnchored
        ? null
        : DwellFix(
            latitude: sample.latitude,
            longitude: sample.longitude,
            sigmaMeters: fixSigma,
            capturedAt: capturedAt,
          );
    if (distance <= radius) {
      // A pause, not yet a stop, ends inside its radius on walking that both
      // the Doppler speed and confirmed readings show, so a walk on keeps its
      // vertices. Pocket sway or one reading never ends it, and walking about
      // inside a stop is part of the stop, also one this fix makes a stop.
      if (!stay.isStop &&
          !byNetwork &&
          StopSitePolicyV5.dopplerLeaves(
            speed: sample.speed,
            speedAccuracy: sample.speedAccuracy,
            stop: false,
          ) &&
          _confirmedActivity(capturedAt, since: stay.startedAt) &&
          !_promotesWith(stay, member, capturedAt)) {
        return _accepted(
          base,
          sample,
          kind: _Kind.leave,
          armed: armed,
          stayBefore: stayBefore,
        );
      }
      return _held(
        base,
        stay,
        started: started,
        kind: _Kind.held,
        reason: FixQualityIssue.stationaryHold,
        member: member,
        capturedAt: capturedAt,
        armed: armed,
        sample: sample,
      );
    }
    final outside = _Outside(
      point: KinematicPoint(
        latitude: sample.latitude,
        longitude: sample.longitude,
        capturedAt: capturedAt,
      ),
      distance: distance,
      sigma: fixSigma,
      away: _isAwayFrom(stay, sample),
      impossible: impossibleJump,
    );
    if (!byNetwork) {
      if (StopSitePolicyV5.dopplerLeaves(
        speed: sample.speed,
        speedAccuracy: sample.speedAccuracy,
        stop: stay.isStop,
      )) {
        return _accepted(base, sample,
            kind: _Kind.leave,
            armed: armed,
            stayBefore: stayBefore,
            impossibleJump: impossibleJump || _jumpedAway(stay));
      }
      final blocked = StopSitePolicyV5.stillBlocks(
        reading: _latestKnown,
        capturedAt: capturedAt,
        speed: sample.speed,
        speedAccuracy: sample.speedAccuracy,
      );
      if (!blocked) {
        final run = stay.outsideRun;
        if (_confirmedActivity(
              capturedAt,
              since: stay.startedAt,
              stop: stay.isStop,
            ) &&
            run.isNotEmpty &&
            (distance > run.last.distance ||
                _movedElsewhere(run.last, outside))) {
          return _accepted(base, sample,
              kind: _Kind.leave,
              armed: armed,
              stayBefore: stayBefore,
              impossibleJump: impossibleJump || _jumpedAway(stay));
        }
        if (_progresses(stay, outside, radius) ||
            _travelsElsewhere(stay, outside)) {
          return _accepted(base, sample,
              kind: _Kind.leave,
              armed: armed,
              stayBefore: stayBefore,
              impossibleJump: impossibleJump || _jumpedAway(stay));
        }
      }
      if (_relocated(stay, outside, radius)) {
        return _accepted(base, sample,
            kind: _Kind.leave,
            armed: armed,
            stayBefore: stayBefore,
            relocated: true,
            impossibleJump: impossibleJump || _jumpedAway(stay));
      }
      if (!stay.isStop && !stay.reanchored) {
        final cluster = _reanchorCluster(stay, outside);
        if (cluster != null) {
          return _held(
            base,
            stay,
            started: started,
            kind: _Kind.heldReanchor,
            reason: FixQualityIssue.stationaryHold,
            member: member,
            capturedAt: capturedAt,
            armed: armed,
            sample: sample,
            reanchorCentre: DwellRun.centreOf(cluster),
            reanchorMembers: cluster,
          );
        }
      }
    }
    // Outside the radius, but where the stay was last seen.
    final lastMember = stay.members.lastOrNull;
    final returned = !byNetwork &&
        _withoutReadings &&
        lastMember != null &&
        _meters(
              lastMember.latitude,
              lastMember.longitude,
              sample.latitude,
              sample.longitude,
            ) <=
            radius;
    return _held(
      base,
      stay,
      started: started,
      kind: _Kind.outlier,
      reason: FixQualityIssue.stationaryOutlier,
      member: null,
      returned: returned,
      outside: byNetwork ? null : outside,
      capturedAt: capturedAt,
      armed: armed,
      sample: sample,
    );
  }

  DecisionStep _held(
    FixQualityDecision base,
    _Stay stay, {
    required _Stay? started,
    required _Kind kind,
    required String reason,
    required DwellFix? member,
    required DateTime capturedAt,
    required bool armed,
    required LocationSample sample,
    bool returned = false,
    _Outside? outside,
    StopSiteAnchor? reanchorCentre,
    List<DwellFix> reanchorMembers = const <DwellFix>[],
  }) {
    final decision = FixQualityDecision(
      acceptedForGeometry: false,
      acceptedForMotionEvidence: false,
      issues: <String>[...base.issues, reason],
      policyVersion: policyVersion,
      qualityFlags: base.qualityFlags | TrackPointQualityFlag.duringStop,
      rejectionReason: reason,
    );
    TrackStopChange? change;
    StopSiteAnchor? promote;
    final away = kind == _Kind.outlier && _isAwayFrom(stay, sample);
    if (away) {
      // Not at the place: neither extends its stop nor opens one.
    } else if (stay.recordOpen) {
      change = const TrackStopExtend();
    } else if (stay.isStop) {
      // Recognised from accepted fixes alone: open its record around the
      // centre it already holds.
      change = _opened(
        stay,
        stay.centre,
        since: stay.startedAt,
        stillSeen: stay.stillSeen,
      );
    } else {
      final members = <DwellFix>[
        ...(reanchorCentre != null ? reanchorMembers : stay.members),
        if (kind == _Kind.held && member != null) member,
      ];
      final silentArrival =
          (kind == _Kind.held && member != null || returned) &&
              _afterSilence(capturedAt);
      (promote, change) = _becomeStop(
        stay,
        members,
        capturedAt: capturedAt,
        silentArrival: silentArrival,
      );
      if (promote == null && kind == _Kind.held && member != null) {
        (promote, change) = _stopSinceArrival(stay, sample);
      }
    }
    return DecisionStep._(
      decision: decision,
      kind: kind,
      passedVersion1: true,
      capturedAt: capturedAt,
      armed: armed,
      stopChange: change,
      promote: promote,
      member: kind == _Kind.held ? member : null,
      outside: outside,
      reanchorCentre: reanchorCentre,
      reanchorMembers: reanchorMembers,
      startedStay: started,
      away: away,
      leftAt: away ? _leftInSilence(sample) : null,
      movedAt: away ? _movedInSilence(sample) : null,
    );
  }

  bool _isAwayFrom(_Stay stay, LocationSample sample) => !_mayBeAt(
        stay.centre.latitude,
        stay.centre.longitude,
        sample,
      );

  /// The centre [stay] holds around and its new stop record, when the fix at
  /// [capturedAt] makes it a stop of [members]; otherwise nulls.
  (StopSiteAnchor?, TrackStopChange?) _becomeStop(
    _Stay stay,
    List<DwellFix> members, {
    required DateTime capturedAt,
    required bool silentArrival,
  }) {
    final stillSeen = stay.stillSeen || _gate.stillEpisodeActive;
    if (!_promotes(
      stay,
      members,
      until: capturedAt,
      stillSeen: stillSeen,
      silentArrival: silentArrival,
    )) {
      return (null, null);
    }
    final centre = _centreOf(stay, members);
    return (
      centre,
      _opened(stay, centre, since: stay.startedAt, stillSeen: stillSeen),
    );
  }

  /// The stop record of [stay], at [centre].
  static TrackStopOpen _opened(
    _Stay stay,
    StopSiteAnchor centre, {
    required DateTime since,
    required bool stillSeen,
  }) =>
      TrackStopOpen(
        kind: stillSeen ? TrackStopKind.still : TrackStopKind.dwell,
        latitude: centre.latitude,
        longitude: centre.longitude,
        centreSigmaMeters: centre.sigmaMeters,
        radiusMeters: StopSitePolicyV5.holdRadiusMeters(
          centreSigmaMeters: centre.sigmaMeters,
          fixSigmaMeters: centre.sigmaMeters,
        ),
        startedAt: since,
        qualityPolicyVersion: policyVersion,
        firstSequence: stay.firstHeldSequence,
        arrivalPointId: stay.anchorPointId,
        priorEvidenceCount: stay.heldCount,
      );

  /// The clean fixes of the minimum stop duration up to [sample].
  ///
  /// A silence between two fixes says nothing about the time in between, so
  /// they start over after one. One fix per [StopSitePolicyV5.placeSamples]th
  /// of the time is enough, chosen by the clock: a restart has to get the same
  /// ones.
  List<DwellFix> _latelyWith(LocationSample sample) {
    final at = sample.capturedAt;
    final minimum = config.minimumStopDuration;
    final step = math.max(
      1,
      minimum.inMicroseconds ~/ StopSitePolicyV5.placeSamples,
    );
    final last = _lately.lastOrNull?.capturedAt;
    final goesOn = last != null && at.difference(last) < _placeSilence;
    if (goesOn &&
        at.microsecondsSinceEpoch ~/ step ==
            last.microsecondsSinceEpoch ~/ step) {
      return _lately;
    }
    final fixes = <DwellFix>[
      if (goesOn) ..._lately,
      DwellFix(
        latitude: sample.latitude,
        longitude: sample.longitude,
        sigmaMeters: KinematicPolicy.effectiveSigma(
          reportedSigmaMeters: _reportedSigma(sample),
        ),
        capturedAt: at,
      ),
    ];
    final from = fixes.lastIndexWhere(
      (fix) => at.difference(fix.capturedAt) >= minimum,
    );
    return from <= 0 ? fixes : fixes.sublist(from);
  }

  /// The silence after which the fixes before it say nothing about a stop.
  Duration get _placeSilence {
    final silence = KinematicPolicy.stayReacquisitionSilence(
      movingInterval: config.movingInterval,
      stationaryInterval: config.stationaryInterval,
    );
    return silence > stayGapSilence ? silence : stayGapSilence;
  }

  /// How much of the route before its last accepted fix the rules look at,
  /// besides [recentAcceptedFixes] accepted ones.
  Duration get lookBack => config.minimumStopDuration + _placeSilence;

  /// The place of [fixes] when they stay at one for the minimum stop duration
  /// and get nowhere.
  StopSiteAnchor? _onePlace(List<DwellFix> fixes) => fixes.length > 1 &&
          fixes.last.capturedAt.difference(fixes.first.capturedAt) >=
              config.minimumStopDuration &&
          _agree(fixes) &&
          DwellRun.progressSpeedMetersPerSecond(fixes) <=
              StopSitePolicy.dwellMaximumTrendSpeedMetersPerSecond
      ? DwellRun.centreOf(fixes)
      : null;

  /// Fixes that stay at one place for the minimum stop duration are a stop,
  /// also while the readings show walking: walking about at a place is part of
  /// the stay there. The fixes until then stay in the route.
  void _stopFromRoute(TrackPoint stored) {
    if (_gate.policyVersion < 2) return;
    final fixes = _lately;
    final centre = _onePlace(fixes);
    if (centre == null) return;
    _fallbackDwell.reset();
    _lately = const <DwellFix>[];
    _stay = _Stay(
      centre: centre,
      anchorPointId: stored.id,
      startedAt: _arrivedAt(fixes.first.capturedAt),
      anchorMember: null,
      networkAnchored: _onNetwork(stored),
    )
      ..isStop = true
      ..members.addAll(fixes);
  }

  /// The same during the pause [stay]. One that began soon after the device
  /// came is timed by itself; before a later one the device was already
  /// walking about there.
  (StopSiteAnchor?, TrackStopChange?) _stopSinceArrival(
    _Stay stay,
    LocationSample sample,
  ) {
    final fixes = _latelyWith(sample);
    final first = fixes.first.capturedAt;
    if (stay.startedAt.difference(first) <= stayGapSilence) return (null, null);
    final centre = _onePlace(fixes);
    if (centre == null) return (null, null);
    return (
      centre,
      _opened(
        stay,
        centre,
        since: _arrivedAt(first),
        stillSeen: stay.stillSeen || _gate.stillEpisodeActive,
      ),
    );
  }

  /// Whether a fix is consistent with the device being at a place.
  static bool _mayBeAt(
    double latitude,
    double longitude,
    LocationSample sample,
  ) {
    final accuracy = sample.horizontalAccuracy;
    return accuracy != null &&
        accuracy.isFinite &&
        accuracy > 0 &&
        _meters(latitude, longitude, sample.latitude, sample.longitude) <=
            StopSitePolicyV5.radiusCapMeters + accuracy;
  }

  /// Quality policy 5 stay start (`S6`): a quiet fix inside the hold radius of
  /// the last accepted point, or a still episode.
  _Stay? _plannedStay(
    LocationSample sample,
    TrackPoint anchor,
    double fixSigma,
    DateTime capturedAt,
  ) {
    final still = _gate.stillEpisodeActive;
    if (!still) {
      // Without activity evidence on the route and without a usable Doppler
      // speed the fix's evidence is unknown: only the fallback dwell can
      // start a stop, as under quality policy 3.
      if (!_knownEvidence(sample)) return null;
      final anchorSigma = _pointSigma(anchor);
      final radius = StopSitePolicyV5.holdRadiusMeters(
        centreSigmaMeters: anchorSigma,
        fixSigmaMeters: fixSigma,
      );
      final distance = _meters(
        anchor.latitude,
        anchor.longitude,
        sample.latitude,
        sample.longitude,
      );
      if (distance > radius) return null;
      if (StopSitePolicyV5.dopplerLeaves(
        speed: sample.speed,
        speedAccuracy: sample.speedAccuracy,
        stop: false,
      )) {
        return null;
      }
      // Moving readings arrive late; a precise Doppler speed showing the
      // device still is newer evidence than they are.
      if (_confirmedActivity(capturedAt) &&
          !StopSitePolicy.dopplerShowsStillness(
            speed: sample.speed,
            speedAccuracy: sample.speedAccuracy,
          )) {
        return null;
      }
      // Neither starts one while the route goes on, unless the Doppler speed
      // shows the device still.
      if (_advances(sample) &&
          !_stillCurrent(capturedAt) &&
          !StopSitePolicy.dopplerShowsStillness(
            speed: sample.speed,
            speedAccuracy: sample.speedAccuracy,
          )) {
        return null;
      }
    }
    // A stay begins where the movement ended: the later of the last route
    // point and the last moving evidence; at the start of a segment, when
    // recording began.
    var startedAt = anchor.capturedAt;
    final stillSince = _gate.stillEpisodeStartedAt;
    final endOfMovement = still ? stillSince : _lastMovingEvidenceAt;
    if (endOfMovement != null && endOfMovement.isAfter(startedAt)) {
      startedAt = endOfMovement;
    } else {
      startedAt = _arrivedAt(startedAt);
    }
    if (startedAt.isAfter(capturedAt)) startedAt = capturedAt;
    // The anchor was still moving and the provider then fell silent: the
    // movement may have gone on for the whole silence, so only the fixes
    // after it count towards the configured minimum.
    var clockStartedAt = startedAt;
    if (!still &&
        startedAt == anchor.capturedAt &&
        capturedAt.difference(anchor.capturedAt) >=
            KinematicPolicy.reacquisitionSilence(config.movingInterval) &&
        _leftMoving(anchor, returned: true)) {
      clockStartedAt = capturedAt;
    }
    final anchorSigma = _pointSigma(anchor);
    return _Stay(
      centre: StopSiteAnchor(
        latitude: anchor.latitude,
        longitude: anchor.longitude,
        sigmaMeters: anchorSigma,
      ),
      anchorPointId: anchor.id,
      startedAt: startedAt,
      clockStartedAt: clockStartedAt,
      networkAnchored: _onNetwork(anchor),
      anchorMember: DwellFix(
        latitude: anchor.latitude,
        longitude: anchor.longitude,
        sigmaMeters: anchorSigma,
        capturedAt: anchor.capturedAt,
      ),
    );
  }

  /// When the device came to the place of its fixes since [first]. If nothing
  /// left the segment's first place yet, that is when recording began, or when
  /// the movement before the first fix ended: finding satellites can take
  /// minutes, and the way there is no stop.
  DateTime _arrivedAt(DateTime first) {
    final opening = _opening;
    final segmentStart = _segmentStartedAt;
    final moved = _lastMovingEvidenceAt;
    if (opening == null ||
        segmentStart == null ||
        !segmentStart.isBefore(first) ||
        (moved != null && moved.isAfter(opening.capturedAt)) ||
        _movingOnCoreMotion) {
      return first;
    }
    // Two readings: one alone is as often a phone being picked up.
    final movement = _lastMovementAt;
    if (movement == null || movement.isBefore(segmentStart)) {
      return segmentStart;
    }
    return movement.isBefore(first) ? movement : first;
  }

  /// Whether Core Motion, which reports changes only, says the device moves.
  bool get _movingOnCoreMotion {
    final latest = _latestReading;
    return latest != null &&
        latest.source == MotionPolicyV2.coreMotionSource &&
        StopSitePolicy.isMovingEvidence(
          latest,
          movingConfidenceThreshold: config.movingConfidenceThreshold,
        );
  }

  /// Whether holding [member] at [capturedAt] would make [stay] a stop.
  bool _promotesWith(_Stay stay, DwellFix? member, DateTime capturedAt) {
    return _promotes(
      stay,
      <DwellFix>[...stay.members, if (member != null) member],
      until: capturedAt,
      stillSeen: stay.stillSeen || _gate.stillEpisodeActive,
      silentArrival: member != null && _afterSilence(capturedAt),
    );
  }

  /// Whether a stay of [members] has become a stop (`S5`).
  bool _promotes(
    _Stay stay,
    List<DwellFix> members, {
    required DateTime until,
    required bool stillSeen,
    required bool silentArrival,
  }) {
    if (until.difference(stay.clockStartedAt) < config.minimumStopDuration) {
      return false;
    }
    // Readings that show the device still for the whole minimum need no
    // satellite fix: indoors there may be none.
    if (_stillFor(stay.clockStartedAt, until) >= config.minimumStopDuration) {
      return true;
    }
    if (stillSeen && members.length >= StopSitePolicyV5.stillPromotionMembers) {
      return true;
    }
    if (silentArrival && members.length >= 2) return true;
    final firstHeldAt = stay.firstHeldAt;
    if (firstHeldAt != null &&
        stay.placeCount >= StopSitePolicyV5.promotionMembers &&
        stay.lastHeldAt!.difference(firstHeldAt) >=
            StopSitePolicyV5.promotionSpan) {
      return true;
    }
    if (members.length < StopSitePolicyV5.promotionMembers) return false;
    final span = members.last.capturedAt.difference(members.first.capturedAt);
    if (span < StopSitePolicyV5.promotionSpan) return false;
    return DwellRun.progressSpeedMetersPerSecond(members) <=
        StopSitePolicy.dwellMaximumTrendSpeedMetersPerSecond;
  }

  /// How long the newest still episode lasted between [from] and [until].
  Duration _stillFor(DateTime from, DateTime until) {
    final (start, end) = switch (_gate.stillEpisodeStartedAt) {
      final active? => (active, until),
      null => _gate.lastStillEpisode ?? (until, until),
    };
    final first = start.isAfter(from) ? start : from;
    final last = end.isBefore(until) ? end : until;
    return last.isAfter(first) ? last.difference(first) : Duration.zero;
  }

  /// When the readings show the device left during the silence that ends at
  /// [sample]: the first ride, whatever came after it, or the first confirmed
  /// moving reading after the last still one, else that still reading. Null
  /// without any.
  DateTime? _leftInSilence(LocationSample sample) {
    final lastRaw = _lastRawAt;
    if (lastRaw == null) return null;
    for (final time in <DateTime?>[_rodeAt, _movedAt, _lastStillReadingAt]) {
      if (time != null &&
          time.isAfter(lastRaw) &&
          !time.isAfter(sample.capturedAt)) {
        return time;
      }
    }
    return null;
  }

  /// When the readings show the device leaving during the silence that ends
  /// at a fix at another place, where it may be standing still again.
  DateTime? _movedInSilence(LocationSample sample) {
    final lastRaw = _lastRawAt;
    if (lastRaw == null) return null;
    for (final time in <DateTime?>[_rodeAt, _movedAt, _movedBeforeStillAt]) {
      if (time != null &&
          time.isAfter(lastRaw) &&
          !time.isAfter(sample.capturedAt)) {
        return time;
      }
    }
    return null;
  }

  /// A stay at the last route point the phone was silent through and had left
  /// before its next fix [departure] (`S7`): no fix was held, so the readings
  /// show it, or the return to the same place after a silence that began
  /// standing still.
  TrackStopRecord? _silentStay(LocationSample departure) {
    final last = _lastAccepted;
    // The first fix after the silence may have had to be confirmed.
    final first = _suspects.isEmpty ? null : _suspects.first;
    final lastRaw = first == null ? _lastRawAt : first.after;
    final seenAt = first?.point.capturedAt ?? departure.capturedAt;
    if (_gate.policyVersion < 2 ||
        last == null ||
        lastRaw == null ||
        seenAt.difference(lastRaw) < stayGapSilence) {
      return null;
    }
    final leftAt = first == null ? _leftInSilence(departure) : first.leftAt;
    final sigma = _pointSigma(last);
    final radius = StopSitePolicyV5.holdRadiusMeters(
      centreSigmaMeters: sigma,
      fixSigmaMeters: _effectiveSigma(departure),
    );
    // Without readings the return is all there is to see, so it counts where
    // it would also explain the gap ([_stillWithinRadius]).
    final returned = _withoutReadings
        ? _stillWithinRadius(departure)
        : _meters(
              last.latitude,
              last.longitude,
              departure.latitude,
              departure.longitude,
            ) <=
            radius;
    final left = returned
        ? null
        : _leftBefore(
            departure,
            latitude: last.latitude,
            longitude: last.longitude,
            radius: radius,
            after: lastRaw,
          );
    var still = switch (_gate.stillEpisodeStartedAt) {
      final active? => (
          active,
          returned ? departure.capturedAt : leftAt ?? active,
        ),
      null => _gate.lastStillEpisode,
    };
    // Back at the point soon after which the device stood still: it was there
    // or a short way on, as in a parking garage.
    final near = returned &&
        still != null &&
        still.$1.difference(last.capturedAt) <= TrackStopPlaces.maximumGap;
    // Otherwise a device that rode away stood still somewhere else after it.
    if (_rodeAt != null && !near) still = _stillBeforeRide;
    // So did one that fixes show elsewhere, unless it was just leaving.
    final elsewhere = _elsewhereSince;
    if (still != null &&
        elsewhere != null &&
        still.$2.difference(elsewhere) > StopSitePolicyV5.leavingWindow) {
      still = null;
    }
    DateTime? startedAt;
    DateTime? endedAt;
    var kind = TrackStopKind.dwell;
    if (still != null &&
        still.$2.isAfter(last.capturedAt) &&
        (near || _stoodAt(last, still.$1))) {
      startedAt =
          still.$1.isAfter(last.capturedAt) ? still.$1 : last.capturedAt;
      endedAt = still.$2;
      kind = TrackStopKind.still;
    } else if ((returned || left != null) &&
        !_leftMoving(last, returned: returned) &&
        last.captureGenerationId == departure.captureGenerationId) {
      // The provider was silent in one live capture: a restart in between
      // would leave the time without any evidence.
      startedAt = last.capturedAt;
      endedAt = leftAt ?? left ?? departure.capturedAt;
    }
    if (endedAt != null && elsewhere != null && endedAt.isAfter(elsewhere)) {
      endedAt = elsewhere;
    }
    if (startedAt == null ||
        endedAt == null ||
        endedAt.difference(startedAt) < config.minimumStopDuration) {
      return null;
    }
    return TrackStopRecord(
      kind: kind,
      latitude: last.latitude,
      longitude: last.longitude,
      centreSigmaMeters: sigma,
      radiusMeters: StopSitePolicyV5.holdRadiusMeters(
        centreSigmaMeters: sigma,
        fixSigmaMeters: sigma,
      ),
      startedAt: startedAt,
      lastSeenAt: startedAt,
      endedAt: endedAt,
      evidenceCount: 0,
      qualityPolicyVersion: policyVersion,
      arrivalPointId: last.id,
    );
  }

  /// Whether a device that was still from [stillSince] on stood at [last]:
  /// at the speed it had there it could not have left the largest hold radius
  /// in between. Not where nothing tells that speed.
  bool _stoodAt(TrackPoint last, DateTime stillSince) {
    final between = stillSince.difference(last.capturedAt);
    if (between <= Duration.zero) return true;
    if (between > TrackStopPlaces.maximumGap) return false;
    final speed = last.speed;
    final measured = KinematicPolicy.isUsable(
      KinematicPolicy.classify(
        speed: speed,
        speedAccuracy: last.speedAccuracy,
      ),
    );
    final reference = measured
        ? speed!
        : math.min(
            _knownSpeed(last.capturedAt) ?? double.infinity,
            _speedUpTo(last),
          );
    return reference * between.inMilliseconds / 1000 <=
        StopSitePolicyV5.radiusCapMeters;
  }

  /// The net speed of the route's last fixes up to [last], at least
  /// [StopSitePolicyV5.pauseProgressSpan] apart: a ride that has just ended
  /// already stands. Infinite when they can't tell.
  double _speedUpTo(TrackPoint last) {
    for (final point in _recentAccepted.reversed) {
      final span = last.capturedAt.difference(point.capturedAt);
      if (span > StopSitePolicyV5.advanceWindow) break;
      if (span < StopSitePolicyV5.pauseProgressSpan) continue;
      return _meters(
            point.latitude,
            point.longitude,
            last.latitude,
            last.longitude,
          ) /
          (span.inMilliseconds / 1000);
    }
    return double.infinity;
  }

  TrackStopRecord? _recordAtDeparture(_Stay stay, LocationSample departure) {
    final lastHeldAt = stay.lastHeldAt;
    if (lastHeldAt == null) return null;
    final members = stay.members;
    final silentUntil = _silentDepartureAt(stay, departure);
    final lastRaw = _lastRawAt;
    // After a silence the stay lasted only as long as evidence shows: until
    // its last held fix, or until the departure the readings or the first
    // fix after the silence show.
    final silent = lastRaw != null &&
        departure.capturedAt.difference(lastRaw) >= stayGapSilence;
    final until = silent
        ? silentUntil ??
            (stay.away == null
                ? _leftInSilence(departure)
                : stay.away!.leftBy ?? stay.away!.leftAt) ??
            lastHeldAt
        : stay.away?.since ?? departure.capturedAt;
    if (!_promotes(
          stay,
          members,
          until: until,
          stillSeen: stay.stillSeen,
          silentArrival: false,
        ) &&
        !(silentUntil != null &&
            members.isNotEmpty &&
            silentUntil.difference(stay.clockStartedAt) >=
                config.minimumStopDuration)) {
      return null;
    }
    final centre = _centreOf(stay, members);
    return TrackStopRecord(
      endedAt: _stayExplainsGap(stay, departure, stop: true)
          ? _firstAway(stay, departure)
          : silent
              ? until
              : null,
      kind: stay.stillSeen ? TrackStopKind.still : TrackStopKind.dwell,
      latitude: centre.latitude,
      longitude: centre.longitude,
      centreSigmaMeters: centre.sigmaMeters,
      radiusMeters: StopSitePolicyV5.holdRadiusMeters(
        centreSigmaMeters: centre.sigmaMeters,
        fixSigmaMeters: centre.sigmaMeters,
      ),
      startedAt: stay.startedAt,
      lastSeenAt: lastHeldAt,
      evidenceCount: stay.heldCount,
      qualityPolicyVersion: policyVersion,
      firstSequence: stay.firstHeldSequence,
      lastSequence: stay.lastHeldSequence,
      arrivalPointId: stay.anchorPointId,
    );
  }

  /// When a stay the provider fell silent in was left, if [departure], the
  /// first fix after the silence, shows it: its Doppler speed covers the way
  /// out of the radius within [stayGapSilence], so the device stayed until
  /// shortly before it. Moving readings recorded during the silence move the
  /// departure earlier. Null when the stay was not silent or the fix can't
  /// tell.
  DateTime? _silentDepartureAt(_Stay stay, LocationSample departure) {
    final lastRaw = _lastRawAt;
    if (lastRaw == null ||
        departure.capturedAt.difference(lastRaw) < stayGapSilence) {
      return null;
    }
    return _leftBefore(
      departure,
      latitude: stay.centre.latitude,
      longitude: stay.centre.longitude,
      radius: StopSitePolicyV5.holdRadiusMeters(
        centreSigmaMeters: _centreSigma(stay),
        fixSigmaMeters: _effectiveSigma(departure),
      ),
      after: lastRaw,
    );
  }

  DateTime? _leftBefore(
    LocationSample departure, {
    required double latitude,
    required double longitude,
    required double radius,
    required DateTime after,
  }) {
    final speed = departure.speed;
    if (speed == null ||
        speed < 1 ||
        !KinematicPolicy.isUsable(
          KinematicPolicy.classify(
            speed: speed,
            speedAccuracy: departure.speedAccuracy,
          ),
        )) {
      return null;
    }
    final beyond = math.max(
      0.0,
      _meters(latitude, longitude, departure.latitude, departure.longitude) -
          radius,
    );
    final travelSeconds = beyond / speed;
    if (travelSeconds > stayGapSilence.inSeconds) return null;
    var departedAt = departure.capturedAt.subtract(
      Duration(milliseconds: (travelSeconds * 1000).round()),
    );
    final from = _stillSoonAfter(after) ?? after;
    for (final time in <DateTime?>[
      _rodeAt,
      ..._movingReadingTimes,
      _lastMovingTransitionAt,
    ]) {
      if (time != null && time.isAfter(from) && time.isBefore(departedAt)) {
        departedAt = time;
      }
    }
    return departedAt.isAfter(after) ? departedAt : null;
  }

  /// The newest still reading after [at], when the device stood still within
  /// [stayGapSilence] of it: moving readings before that one came late from
  /// the way there, or were a mistake. Null otherwise.
  DateTime? _stillSoonAfter(DateTime at) {
    final since = _gate.stillEpisodeStartedAt ?? _gate.lastStillEpisode?.$1;
    final newest = _lastStillReadingAt;
    return since != null &&
            newest != null &&
            newest.isAfter(at) &&
            since.difference(at) <= stayGapSilence
        ? newest
        : null;
  }

  /// Whether the device was still moving at [last], the last route point
  /// before a silence. Without readings, a fix [returned] to its place says
  /// that it was not, unless the Doppler speed there proves it: the way up to
  /// it was the way there.
  bool _leftMoving(TrackPoint last, {required bool returned}) =>
      returned && _withoutReadings
          ? StopSitePolicyV5.dopplerLeaves(
              speed: last.speed,
              speedAccuracy: last.speedAccuracy,
              stop: false,
            )
          : _movingAt(last);

  /// Whether [point] showed movement: a usable Doppler speed of at least the
  /// pause-leaving speed, or confirmed moving readings.
  bool _movingAt(TrackPoint point) {
    final accuracy = point.speedAccuracy;
    if (_withoutReadings &&
        (accuracy == null || accuracy > KinematicPolicy.walkingSpeedAccuracy)) {
      // Nothing measured tells walking from standing: its way does.
      if (StopSitePolicyV5.dopplerLeaves(
        speed: point.speed,
        speedAccuracy: accuracy,
        stop: false,
      )) {
        return true;
      }
      final way = <DwellFix>[
        for (final fix in _recentClean)
          if (!fix.capturedAt.isAfter(point.capturedAt) &&
              point.capturedAt.difference(fix.capturedAt) <=
                  StopSitePolicyV5.advanceSpan)
            fix,
      ];
      if (way.isNotEmpty &&
          point.capturedAt.difference(way.first.capturedAt) >=
              StopSitePolicyV5.pauseProgressSpan) {
        return DwellRun.progressSpeedMetersPerSecond(way) >=
            StopSitePolicyV5.unreadProgressMetersPerSecond;
      }
    }
    final speed = point.speed;
    if (speed != null &&
        speed >= StopSitePolicyV5.pauseLeavingSpeedMetersPerSecond &&
        KinematicPolicy.isUsable(
          KinematicPolicy.classify(
            speed: speed,
            speedAccuracy: point.speedAccuracy,
          ),
        )) {
      return true;
    }
    return _confirmedActivity(point.capturedAt);
  }

  /// Whether the device went away and came back during the silence that ends
  /// at [sample]: for longer than a stop takes, with a ride in it or fixes
  /// elsewhere. The place it came back to explains nothing then.
  bool _wentAway(LocationSample sample) {
    final lastRaw = _lastRawAt;
    if (lastRaw == null ||
        sample.capturedAt.difference(lastRaw) < config.minimumStopDuration) {
      return false;
    }
    final elsewhere = _elsewhereSince;
    return _rodeAt != null ||
        (elsewhere != null &&
            sample.capturedAt.difference(elsewhere) >
                StopSitePolicyV5.leavingWindow);
  }

  /// A gap that ends at [sample] within two hold radii of the last accepted
  /// point left no hole in the route: the device stayed about where it was,
  /// even though no stay had begun before the silence.
  bool _stillWithinRadius(LocationSample sample) {
    final last = _lastAccepted;
    if (last == null) return false;
    final radius = StopSitePolicyV5.holdRadiusMeters(
      centreSigmaMeters: _pointSigma(last),
      fixSigmaMeters: _effectiveSigma(sample),
    );
    return _meters(
          last.latitude,
          last.longitude,
          sample.latitude,
          sample.longitude,
        ) <=
        2 * radius;
  }

  /// Rule `C1`: a stay explains a gap that ends at [sample] when the silence
  /// stayed short, the fix is still near the stay, or a stop's departure
  /// speed covers the distance in time.
  bool _stayExplainsGap(
    _Stay stay,
    LocationSample sample, {
    required bool stop,
  }) {
    final lastRaw = _lastRawAt;
    var longest = _longestSilence;
    if (lastRaw != null && sample.capturedAt.isAfter(lastRaw)) {
      final tail = sample.capturedAt.difference(lastRaw);
      if (tail > longest) longest = tail;
    }
    if (longest < stayGapSilence) return true;
    // A satellite fix at the place shortly before the departure shows the
    // device was still there after the longer silences.
    if (stay.members.isNotEmpty &&
        sample.capturedAt.difference(stay.members.last.capturedAt) <
            stayGapSilence) {
      return true;
    }
    final radius = StopSitePolicyV5.holdRadiusMeters(
      centreSigmaMeters: _centreSigma(stay),
      fixSigmaMeters: _effectiveSigma(sample),
    );
    final distance = _meters(
      stay.centre.latitude,
      stay.centre.longitude,
      sample.latitude,
      sample.longitude,
    );
    // A departure fix at most the visible straight-line distance beyond the
    // radius hides no more of the route than any gap that short.
    if (distance - radius <= TrackingContinuityGap.visibleStraightLineMeters) {
      return true;
    }
    return stop && _coveredInTime(sample, distance - radius);
  }

  /// Whether the way from the silent stop [record] to the departure [sample]
  /// is short enough to hide no part of the route.
  bool _reachedInTime(TrackStopRecord record, LocationSample sample) {
    final beyond = _meters(
          record.latitude,
          record.longitude,
          sample.latitude,
          sample.longitude,
        ) -
        record.radiusMeters;
    return beyond <= TrackingContinuityGap.visibleStraightLineMeters ||
        _coveredInTime(sample, beyond);
  }

  /// Whether the Doppler speed of [sample] covers [meters] within
  /// [stayGapSilence].
  static bool _coveredInTime(LocationSample sample, double meters) {
    final speed = sample.speed;
    if (speed == null ||
        speed < 1 ||
        !KinematicPolicy.isUsable(
          KinematicPolicy.classify(
            speed: speed,
            speedAccuracy: sample.speedAccuracy,
          ),
        )) {
      return false;
    }
    return meters / speed <= stayGapSilence.inSeconds;
  }

  bool _reanchors({
    required KinematicPoint point,
    required DopplerClass doppler,
    required double fixSigma,
    required KinematicMode mode,
    required double referenceSpeed,
    required double uncertainty,
    required double ownBound,
  }) {
    if (_suspects.isEmpty) return false;
    final previous = _suspects.last;
    if (KinematicPolicy.isUsable(doppler)) {
      final elapsed = point.capturedAt.difference(previous.point.capturedAt);
      final bound = math.max(
        KinematicPolicy.contextSpeedBound(
          mode: mode,
          referenceSpeed: referenceSpeed,
          elapsed: elapsed,
        ),
        ownBound,
      );
      final distance = _meters(
        previous.point.latitude,
        previous.point.longitude,
        point.latitude,
        point.longitude,
      );
      if (KinematicPolicy.reachable(
        distanceMeters: distance,
        uncertainty:
            KinematicPolicy.uncertaintyMeters(previous.sigma, fixSigma),
        speedBound: bound,
        elapsed: elapsed,
      )) {
        return true;
      }
    }
    // The run is the suspects plus this fix. Only its length, its first fix
    // and its last few fixes matter, so it is never copied: a long outlier
    // run would otherwise cost a copy of every suspect on each fix.
    const consensus = KinematicPolicy.suspectConsensusFixes;
    if (_suspects.length + 1 < consensus) return false;
    if (point.capturedAt.difference(_suspects.first.point.capturedAt) <
        KinematicPolicy.suspectPersistence) {
      return false;
    }
    final residual = KinematicPolicy.constantVelocityResidualMeters(
      <KinematicPoint>[
        for (var index = _suspects.length - (consensus - 1);
            index < _suspects.length;
            index += 1)
          _suspects[index].point,
        point,
      ],
    );
    return residual != null && residual <= uncertainty;
  }

  /// Steady outward progress from a stay (`S3`).
  bool _progresses(_Stay stay, _Outside outside, double radius) {
    final run = <_Outside>[...stay.outsideRun, outside];
    if (!stay.isStop &&
        _withoutReadings &&
        outside.distance >= StopSitePolicyV5.unreadExitMeters &&
        _advancesTo(outside.point)) {
      return true;
    }
    final farEnough =
        outside.distance >= StopSitePolicyV5.progressRadiusFactor * radius;
    if (!farEnough) return false;
    if (!stay.isStop) {
      if (run.length < StopSitePolicyV5.pauseProgressFixes) return false;
      final last =
          run.sublist(run.length - StopSitePolicyV5.pauseProgressFixes);
      for (var index = 1; index < last.length; index += 1) {
        if (last[index].distance <= last[index - 1].distance) return false;
      }
      return last.last.point.capturedAt
              .difference(last.first.point.capturedAt) >=
          StopSitePolicyV5.pauseProgressSpan;
    }
    final span =
        outside.point.capturedAt.difference(run.first.point.capturedAt);
    if (span < StopSitePolicyV5.stopProgressSpan) return false;
    if (run.any((fix) => fix.distance > outside.distance)) return false;
    return _distanceTrend(run) >=
        StopSitePolicyV5.stopProgressTrendMetersPerSecond;
  }

  /// Whether two fixes in a row, neither of which can be at the stay's place,
  /// show the device moving: it left while the phone was silent, and may be on
  /// its way back.
  static bool _movedElsewhere(_Outside previous, _Outside outside) =>
      previous.away &&
      outside.away &&
      _meters(
            previous.point.latitude,
            previous.point.longitude,
            outside.point.latitude,
            outside.point.longitude,
          ) >
          KinematicPolicy.uncertaintyMeters(previous.sigma, outside.sigma);

  /// The same without a reading that shows it: over a minute the fixes advance
  /// at a speed errors at a place don't reach.
  static bool _travelsElsewhere(_Stay stay, _Outside outside) {
    final fixes = <DwellFix>[];
    for (final fix
        in <_Outside>[outside].followedBy(stay.outsideRun.reversed)) {
      if (!fix.away) return false;
      fixes.insert(0, _dwellFix(fix));
      if (outside.point.capturedAt.difference(fix.point.capturedAt) >=
          StopSitePolicyV5.stopProgressSpan) {
        return fixes.length >= StopSitePolicyV5.reanchorFixes &&
            DwellRun.progressSpeedMetersPerSecond(fixes) >=
                StopSitePolicyV5.stopLeavingSpeedMetersPerSecond;
      }
    }
    return false;
  }

  /// Whether the fixes away from a stay began with a jump nothing travels.
  static bool _jumpedAway(_Stay stay) =>
      stay.outsideRun.isNotEmpty && stay.outsideRun.first.impossible;

  /// Whether the fixes away from a stay show the device at another place
  /// (`S8`): it moved while the phone was silent.
  bool _relocated(_Stay stay, _Outside outside, double radius) =>
      _standsAway(
        stay,
        outside,
        beyond: TrackingContinuityGap.visibleStraightLineMeters,
        during: stayGapSilence,
      ) ||
      _standsAway(
        stay,
        outside,
        beyond: StopSitePolicyV5.progressRadiusFactor * radius,
        during: config.minimumStopDuration,
      );

  /// Whether the newest fixes away from [stay], over at least [during], all
  /// lie at one place at least [beyond] metres from it.
  static bool _standsAway(
    _Stay stay,
    _Outside outside, {
    required double beyond,
    required Duration during,
  }) {
    final at = outside.point.capturedAt;
    final fixes = <DwellFix>[];
    for (final fix
        in <_Outside>[outside].followedBy(stay.outsideRun.reversed)) {
      if (fix.distance < beyond) return false;
      fixes.add(_dwellFix(fix));
      if (at.difference(fix.point.capturedAt) >= during) {
        return fixes.length >= StopSitePolicyV5.reanchorFixes && _agree(fixes);
      }
    }
    return false;
  }

  static DwellFix _dwellFix(_Outside fix) => DwellFix(
        latitude: fix.point.latitude,
        longitude: fix.point.longitude,
        sigmaMeters: fix.sigma,
        capturedAt: fix.point.capturedAt,
      );

  /// Whether all of [fixes] lie within the hold radius of their centre.
  static bool _agree(List<DwellFix> fixes) {
    final centre = DwellRun.centreOf(fixes);
    return fixes.every(
      (fix) =>
          _meters(
            centre.latitude,
            centre.longitude,
            fix.latitude,
            fix.longitude,
          ) <=
          StopSitePolicyV5.holdRadiusMeters(
            centreSigmaMeters: centre.sigmaMeters,
            fixSigmaMeters: fix.sigmaMeters,
          ),
    );
  }

  /// One-time re-anchoring of a pause (`S4`): consecutive outside fixes over
  /// [StopSitePolicyV5.reanchorSpan] that agree with each other and make no
  /// progress were the place all along. Not when they lie too far away for
  /// the pause's own fix to be an error: the device moved there.
  static List<DwellFix>? _reanchorCluster(_Stay stay, _Outside outside) {
    final run = <_Outside>[...stay.outsideRun, outside];
    // As many of the newest as span the time, whatever their interval.
    var from = run.length - StopSitePolicyV5.reanchorFixes;
    while (from > 0 &&
        outside.point.capturedAt.difference(run[from].point.capturedAt) <
            StopSitePolicyV5.reanchorSpan) {
      from -= 1;
    }
    if (from < 0 ||
        outside.point.capturedAt.difference(run[from].point.capturedAt) <
            StopSitePolicyV5.reanchorSpan) {
      return null;
    }
    final last = run.sublist(from);
    if (last.any((fix) =>
        fix.distance >= TrackingContinuityGap.visibleStraightLineMeters)) {
      return null;
    }
    final fixes = last.map(_dwellFix).toList();
    if (!_agree(fixes) ||
        DwellRun.trendSpeedMetersPerSecond(fixes) >
            StopSitePolicy.dwellMaximumTrendSpeedMetersPerSecond) {
      return null;
    }
    return fixes;
  }

  /// Whether moving activity is confirmed at [at]: two moving readings at
  /// most [StopSitePolicyV5.confirmedReadingsWindow] apart, the newest at most
  /// [StopSitePolicyV5.confirmedReadingFreshness] old, or one moving
  /// transition that recent; only evidence after [since] counts.
  ///
  /// Core Motion reports changes only, so its newest reading is current until
  /// the next one. A pause does not change it, so it ends one it was already
  /// current in; a [stop] needs a reading from after [since].
  bool _confirmedActivity(DateTime at, {DateTime? since, bool stop = false}) {
    if (_latestReading case final latest?
        when latest.source == MotionPolicyV2.coreMotionSource) {
      final recordedAt = latest.recordedAt!;
      return !recordedAt.isAfter(at) &&
          (!stop || since == null || recordedAt.isAfter(since)) &&
          StopSitePolicy.isMovingEvidence(
            latest,
            movingConfidenceThreshold: config.movingConfidenceThreshold,
          );
    }
    final freshness = StopSitePolicyV5.confirmedReadingFreshness;
    final transition = _lastMovingTransitionAt;
    if (transition != null &&
        (since == null || transition.isAfter(since)) &&
        !transition.isAfter(at) &&
        at.difference(transition) <= freshness) {
      return true;
    }
    final times = _movingReadingTimes
        .where((time) =>
            (since == null || time.isAfter(since)) && !time.isAfter(at))
        .toList();
    if (times.length < 2) return false;
    final newest = times.last;
    if (at.difference(newest) > freshness) return false;
    final previous = times[times.length - 2];
    return newest.difference(previous) <=
        StopSitePolicyV5.confirmedReadingsWindow;
  }

  void _applyReadings(LocationSample sample, List<ActivitySnapshot> readings) {
    final capturedAt = sample.capturedAt;
    final all = <ActivitySnapshot>[
      ...readings.where((reading) => reading.recordedAt != null),
      if (sample.capturedActivity case final attached?
          when attached.recordedAt != null)
        attached,
    ]..sort((a, b) => a.recordedAt!.compareTo(b.recordedAt!));
    if (all.any((reading) => reading.type != TrackingActivityType.unknown)) {
      _acceptedSinceKnown = 0;
    }
    for (final reading in all) {
      final key =
          '${reading.source}|${reading.recordedAt!.microsecondsSinceEpoch}|'
          '${reading.type.name}|${reading.confidence}';
      if (_recentReadingKeys.contains(key)) continue;
      _recentReadingKeys.add(key);
      while (_recentReadingKeys.length > 128) {
        _recentReadingKeys.removeAt(0);
      }
      final recordedAt = reading.recordedAt!;
      final at = recordedAt.isAfter(capturedAt) ? capturedAt : recordedAt;
      _gate.add(reading, at);
      final latest = _latestReading;
      final latestAt = latest?.recordedAt;
      if (latestAt == null || !recordedAt.isBefore(latestAt)) {
        _latestReading = reading;
      }
      final known = _latestKnown?.recordedAt;
      if (reading.type != TrackingActivityType.unknown &&
          (known == null || !recordedAt.isBefore(known))) {
        _latestKnown = reading;
      }
      _trackDeparture(reading, recordedAt, previous: latest);
      _trackRide(reading, recordedAt);
      if (MotionPolicyV2.isMovingTransitionEnter(reading) ||
          MotionPolicyV2.isStillTransitionExit(reading)) {
        final previous = _lastMovingTransitionAt;
        if (previous == null || recordedAt.isAfter(previous)) {
          _lastMovingTransitionAt = recordedAt;
        }
      }
      if (StopSitePolicy.isMovingEvidence(
        reading,
        movingConfidenceThreshold: config.movingConfidenceThreshold,
      )) {
        final previous = _lastMovingEvidenceAt;
        if (previous == null || recordedAt.isAfter(previous)) {
          _lastMovingEvidenceAt = recordedAt;
        }
        if (reading.source != MotionPolicyV2.transitionSource) {
          _movingReadingTimes
            ..add(recordedAt)
            ..sort();
          while (_movingReadingTimes.length > 16) {
            _movingReadingTimes.removeAt(0);
          }
        }
      }
    }
  }

  /// Follows whether the readings show the device leaving: a moving
  /// transition or Core Motion reading at once, a periodic moving reading
  /// when the next one confirms it. A confident still reading starts over.
  void _trackDeparture(
    ActivitySnapshot reading,
    DateTime recordedAt, {
    required ActivitySnapshot? previous,
  }) {
    // Core Motion reports changes only: movement lasts until the next one.
    if (reading.source == MotionPolicyV2.coreMotionSource &&
        previous?.source == MotionPolicyV2.coreMotionSource &&
        _isMoving(previous!)) {
      _lastMovementAt = recordedAt;
    }
    if (MotionPolicyV2.isStillTransitionEnter(reading) ||
        MotionPolicyV2.isConfidentStill(
          reading,
          stationaryConfidenceThreshold: config.stationaryConfidenceThreshold,
        )) {
      _lastStillReadingAt = recordedAt;
      _movingCandidateAt = null;
      _movedBeforeStillAt = _movedAt ?? _movedBeforeStillAt;
      _movedAt = null;
      return;
    }
    if (MotionPolicyV2.isMovingTransitionEnter(reading) ||
        MotionPolicyV2.isStillTransitionExit(reading)) {
      _movedAt ??= recordedAt;
      _lastMovementAt = recordedAt;
      return;
    }
    if (!_isMoving(reading)) return;
    if (reading.source == MotionPolicyV2.coreMotionSource) {
      _movedAt ??= recordedAt;
      _lastMovementAt = recordedAt;
      return;
    }
    final candidate = _movingCandidateAt;
    if (candidate != null) {
      // Of a run of equal readings between two fixes the phone keeps the first
      // and the last, so two in a row may lie minutes apart.
      _lastMovementAt = recordedAt;
      if (recordedAt.difference(candidate) <=
          StopSitePolicyV5.confirmedReadingsWindow) {
        _movedAt ??= candidate;
      }
    }
    _movingCandidateAt = recordedAt;
  }

  bool _isMoving(ActivitySnapshot reading) => StopSitePolicy.isMovingEvidence(
        reading,
        movingConfidenceThreshold: config.movingConfidenceThreshold,
      );

  /// Follows whether the device rode away since the last fix at the place.
  ///
  /// Walking may be part of a stay, and a phone on a desk reports two riding
  /// readings now and then. A run of them over [StopSitePolicyV5.rideSpan] is
  /// a ride, and the place was left with the first one, whatever the readings
  /// say about the place it led to.
  void _trackRide(ActivitySnapshot reading, DateTime recordedAt) {
    final lastRaw = _lastRawAt;
    if (lastRaw != null && !recordedAt.isAfter(lastRaw)) return;
    final riding = (reading.type == TrackingActivityType.inVehicle ||
            reading.type == TrackingActivityType.onBicycle) &&
        _isMoving(reading);
    final newest = _lastRiding;
    if (riding && _ridingRunSince == null) {
      _ridingRunSince = recordedAt;
      // Waiting at a light does not begin another ride.
      if (newest == null ||
          recordedAt.difference(newest.recordedAt!) >
              StopSitePolicyV5.rideBreak) {
        final moved = _movedAt;
        final from = moved != null &&
                (lastRaw == null || moved.isAfter(lastRaw)) &&
                recordedAt.difference(moved) <= StopSitePolicyV5.rideBreak
            ? moved
            : recordedAt;
        _ridingFrom = from;
        _stillBeforeRiding = switch (_gate.stillEpisodeStartedAt) {
          final active? => (active, from),
          null => _gate.lastStillEpisode,
        };
      }
    }
    final since = _ridingRunSince;
    if (since == null) return;
    // A source that reports changes only says how long the ride lasted with the
    // reading that ends it.
    final sameSource = newest != null &&
        reading.source == newest.source &&
        (reading.source == MotionPolicyV2.coreMotionSource ||
            reading.source == MotionPolicyV2.transitionSource);
    if ((riding || sameSource) &&
        _rodeAt == null &&
        recordedAt.difference(since) >= StopSitePolicyV5.rideSpan) {
      _rodeAt = _ridingFrom;
      _stillBeforeRide = _stillBeforeRiding;
    }
    if (riding) {
      _lastRiding = reading;
    } else if (sameSource ||
        _isMoving(reading) ||
        MotionPolicyV2.isStillTransitionEnter(reading) ||
        MotionPolicyV2.isConfidentStill(
          reading,
          stationaryConfidenceThreshold: config.stationaryConfidenceThreshold,
        )) {
      _ridingRunSince = null;
    }
  }

  ActivitySnapshot? _freshReading(DateTime at) {
    final reading = _latestReading;
    final recordedAt = reading?.recordedAt;
    if (reading == null || recordedAt == null) return null;
    return at.difference(recordedAt) <= config.activityFreshnessThreshold
        ? reading
        : null;
  }

  /// The point a fix is compared with (`K1`): the last accepted point, or
  /// during a stay its centre, timed at its newest held fix and widened by
  /// its radius.
  _Reference _reference(TrackPoint last, double fixSigma) {
    final stay = _stay;
    if (stay == null) {
      return _Reference(
        latitude: last.latitude,
        longitude: last.longitude,
        time: last.capturedAt,
        sigma: _pointSigma(last),
        radius: 0,
      );
    }
    final centreSigma = _centreSigma(stay);
    return _Reference(
      latitude: stay.centre.latitude,
      longitude: stay.centre.longitude,
      time: stay.insideAt ?? last.capturedAt,
      sigma: centreSigma,
      radius: StopSitePolicyV5.holdRadiusMeters(
        centreSigmaMeters: centreSigma,
        fixSigmaMeters: fixSigma,
      ),
    );
  }

  /// [_knownSpeed], or 0 where nothing tells it.
  double _referenceSpeed(DateTime at) => _knownSpeed(at) ?? 0;

  /// Recent speed before [at]: the larger of the median leg speed and the
  /// median precise Doppler speed of the accepted fixes in the minute before.
  /// Null without either.
  double? _knownSpeed(DateTime at) {
    final window = _recentAccepted
        .where(
          (point) =>
              !point.capturedAt.isAfter(at) &&
              at.difference(point.capturedAt) <= KinematicPolicy.contextWindow,
        )
        .toList();
    final legs = <double>[];
    for (var index = 1; index < window.length; index += 1) {
      final seconds = window[index]
              .capturedAt
              .difference(window[index - 1].capturedAt)
              .inMilliseconds /
          1000;
      if (seconds <= 0) continue;
      legs.add(
        _meters(
              window[index - 1].latitude,
              window[index - 1].longitude,
              window[index].latitude,
              window[index].longitude,
            ) /
            seconds,
      );
    }
    final doppler = <double>[
      for (final point in window)
        if (KinematicPolicy.classify(
              speed: point.speed,
              speedAccuracy: point.speedAccuracy,
            ) ==
            DopplerClass.precise)
          point.speed!,
    ];
    if (legs.isEmpty && doppler.isEmpty) return null;
    return math.max(_median(legs) ?? 0, _median(doppler) ?? 0);
  }

  double _effectiveSigma(LocationSample sample) =>
      KinematicPolicy.effectiveSigma(
        reportedSigmaMeters: _reportedSigma(sample),
        observedSigmaMeters: _observedSigma(),
      );

  double _reportedSigma(LocationSample sample) => MotionPolicyV2.sigmaMeters(
        horizontalAccuracy: sample.horizontalAccuracy,
        hasSpeedAccuracy: sample.speedAccuracy != null || _isGnss(sample),
        hasVerticalAccuracy: sample.verticalAccuracy != null || _isGnss(sample),
        fallbackAccuracyMeters: config.maximumAcceptedAccuracyMeters,
        producedByAccessory: sample.isProducedByAccessory,
      );

  double _pointSigma(TrackPoint point) => KinematicPolicy.effectiveSigma(
        reportedSigmaMeters: MotionPolicyV2.sigmaMeters(
          horizontalAccuracy: point.horizontalAccuracy,
          hasSpeedAccuracy: point.speedAccuracy != null || _isGnssPoint(point),
          hasVerticalAccuracy:
              point.verticalAccuracy != null || _isGnssPoint(point),
          fallbackAccuracyMeters: config.maximumAcceptedAccuracyMeters,
        ),
        observedSigmaMeters: _observedSigma(),
      );

  /// What the fixes show: the stay's scatter during a stay, otherwise the
  /// moving route's second differences.
  double? _observedSigma() {
    final stay = _stay;
    if (stay != null) {
      final scatter = _stayScatter(stay);
      if (scatter != null) return scatter;
    }
    return KinematicPolicy.observedMovingSigma(<KinematicPoint>[
      for (final point in _recentAccepted)
        KinematicPoint(
          latitude: point.latitude,
          longitude: point.longitude,
          capturedAt: point.capturedAt,
        ),
    ]);
  }

  double? _stayScatter(_Stay stay) {
    final members = stay.members;
    if (members.length < 5) return null;
    final distances = <double>[
      for (final member in members)
        _meters(
          stay.centre.latitude,
          stay.centre.longitude,
          member.latitude,
          member.longitude,
        ),
    ];
    final scatter = _median(distances)! / KinematicPolicy.rayleighMedianFactor;
    // Without readings a slow walk can start a stay: its steady movement must
    // not widen the radius it has to leave.
    if (!_withoutReadings) return scatter;
    return math.min(
      scatter,
      DwellRun.residualSigmaMeters(_sinceSilence(members)),
    );
  }

  /// The newest of [members], without those from before a silence.
  static List<DwellFix> _sinceSilence(List<DwellFix> members) {
    var from = members.length - 1;
    while (from > 0 &&
        members[from].capturedAt.difference(members[from - 1].capturedAt) <
            stayGapSilence) {
      from -= 1;
    }
    return members.sublist(from);
  }

  double _centreSigma(_Stay stay) {
    final members = stay.members;
    final base = members.isEmpty
        ? stay.centre.sigmaMeters
        : _median(members.map((member) => member.sigmaMeters))!;
    return KinematicPolicy.effectiveSigma(
      reportedSigmaMeters: base,
      observedSigmaMeters: _stayScatter(stay),
    );
  }

  static StopSiteAnchor _centreOf(_Stay stay, List<DwellFix> members) =>
      members.isEmpty ? stay.centre : DwellRun.centreOf(members);

  bool _isGnss(LocationSample sample) => UncertaintyModel.isSatelliteFix(
        horizontalAccuracy: sample.horizontalAccuracy,
        speed: sample.speed,
        hasSpeedAccuracy: sample.speedAccuracy != null,
        hasVerticalAccuracy: sample.verticalAccuracy != null,
        producedByAccessory: sample.isProducedByAccessory,
      );

  bool _isNetwork(LocationSample sample) =>
      !_isGnss(sample) &&
      UncertaintyModel.inferOriginFromEvidence(
            horizontalAccuracy: sample.horizontalAccuracy,
            hasSpeedAccuracy: sample.speedAccuracy != null,
            hasVerticalAccuracy: sample.verticalAccuracy != null,
            producedByAccessory: sample.isProducedByAccessory,
          ) ==
          FixOriginClass.network;

  /// Whether a stay at [anchor] has to do with fixes that don't come from
  /// satellites: its own didn't, or the route asks the phone for coarse ones,
  /// as the Low preset does.
  bool _onNetwork(TrackPoint? anchor) =>
      config.locationAccuracy == TrackingAccuracy.low ||
      config.locationAccuracy == TrackingAccuracy.medium ||
      (anchor != null && !_isGnssPoint(anchor));

  bool _isGnssPoint(TrackPoint point) => UncertaintyModel.isSatelliteFix(
        horizontalAccuracy: point.horizontalAccuracy,
        speed: point.speed,
        hasSpeedAccuracy: point.speedAccuracy != null,
        hasVerticalAccuracy: point.verticalAccuracy != null,
      );

  static FixQualityDecision _withFlags(
          FixQualityDecision decision, int flags) =>
      FixQualityDecision(
        acceptedForGeometry: decision.acceptedForGeometry,
        acceptedForMotionEvidence: decision.acceptedForMotionEvidence,
        issues: decision.issues,
        policyVersion: decision.policyVersion,
        qualityFlags: decision.qualityFlags | flags,
        rejectionReason: decision.rejectionReason,
      );

  static double _distanceTrend(List<_Outside> run) {
    if (run.length < 2) return 0;
    final origin = run.first.point.capturedAt;
    final times = <double>[
      for (final fix in run)
        fix.point.capturedAt.difference(origin).inMilliseconds / 1000,
    ];
    final meanTime = times.reduce((a, b) => a + b) / times.length;
    final meanDistance =
        run.map((fix) => fix.distance).reduce((a, b) => a + b) / run.length;
    var covariance = 0.0;
    var variance = 0.0;
    for (var index = 0; index < run.length; index += 1) {
      final dt = times[index] - meanTime;
      covariance += dt * (run[index].distance - meanDistance);
      variance += dt * dt;
    }
    return variance <= 0 ? 0 : covariance / variance;
  }

  static double _meters(
    double latitude1,
    double longitude1,
    double latitude2,
    double longitude2,
  ) =>
      TrackGeodesy.sphericalHaversineMeters(
        latitude1,
        longitude1,
        latitude2,
        longitude2,
      );

  static double? _median(Iterable<double> values) {
    final sorted = values.toList()..sort();
    if (sorted.isEmpty) return null;
    final middle = sorted.length ~/ 2;
    return sorted.length.isOdd
        ? sorted[middle]
        : (sorted[middle - 1] + sorted[middle]) / 2;
  }
}

/// A stored fix fed back to [RouteDecisionEngine.restore].
final class RestoredFix {
  const RestoredFix({
    required this.point,
    required this.sample,
    this.readings = const <ActivitySnapshot>[],
  });

  final TrackPoint point;
  final LocationSample sample;
  final List<ActivitySnapshot> readings;
}

enum _Kind {
  accepted,
  rejected,
  suspect,
  reanchor,
  held,
  outlier,
  heldReanchor,
  leave
}

/// One planned decision of [RouteDecisionEngine.decide].
final class DecisionStep {
  DecisionStep._({
    required this.decision,
    required _Kind kind,
    required this.passedVersion1,
    required this.capturedAt,
    this.armed = false,
    this.stopChange,
    this.promote,
    this.stayCurrentBefore = false,
    this.stayExplainsGap = false,
    this.unknownEvidence = false,
    this.clockMovedBack = false,
    this.impossibleJump = false,
    bool plannedHold = false,
    bool away = false,
    bool vague = false,
    bool showsPlace = false,
    DateTime? leftAt,
    DateTime? movedAt,
    DwellFix? member,
    _Outside? outside,
    _Suspect? suspect,
    StopSiteAnchor? reanchorCentre,
    List<DwellFix> reanchorMembers = const <DwellFix>[],
    _Stay? startedStay,
  })  : _kind = kind,
        _plannedHold = plannedHold,
        _away = away,
        _vague = vague,
        _showsPlace = showsPlace,
        _leftAt = leftAt,
        _movedAt = movedAt,
        _member = member,
        _outside = outside,
        _suspect = suspect,
        _reanchorCentre = reanchorCentre,
        _reanchorMembers = reanchorMembers,
        _startedStay = startedStay;

  /// The fix's quality decision.
  final FixQualityDecision decision;

  /// The stop record change to store with the fix, if any.
  final TrackStopChange? stopChange;

  /// The centre the stay holds around from now on, when it became a stop.
  final StopSiteAnchor? promote;

  /// Whether a stay was current before this fix.
  final bool stayCurrentBefore;

  /// Rule `C1`: whether that stay explains a gap that ends at this accepted
  /// fix.
  final bool stayExplainsGap;

  /// Whether the fix carried no evidence either way (no activity readings on
  /// the route and no usable Doppler speed).
  final bool unknownEvidence;

  /// Whether the device's clock was set back since the last fix. The fix, once
  /// accepted, opens a new segment.
  final bool clockMovedBack;

  /// Whether this accepted fix is further from the last accepted one than
  /// anything travels in the time between them. It opens a new segment, so
  /// the line between the two places is never counted as distance.
  final bool impossibleJump;

  /// Why no fix could be captured before this one or before a rejected one
  /// since the last accepted fix ([LocationSample.captureBlockedBy]), for the
  /// gap this fix ends when it is accepted.
  String? get captureBlockedBy => _captureBlockedBy;
  String? _captureBlockedBy;

  /// The newest fix since the last accepted one that was at the place of a
  /// stay. A capture that restarted before it hid none of the route.
  TrackPoint? get heldAtPlace => _heldAtPlace;
  TrackPoint? _heldAtPlace;

  /// Whether the fix passed the version 1 checks.
  final bool passedVersion1;

  final DateTime capturedAt;

  /// Whether the fix came after a silence that makes far fixes prove
  /// themselves.
  final bool armed;

  final _Kind _kind;

  /// Whether a stored accepted fix would be held if it came now: the still
  /// episode it seems to be in had ended with it.
  final bool _plannedHold;
  final bool _away;
  final bool _vague;
  final bool _showsPlace;
  final DateTime? _leftAt;
  final DateTime? _movedAt;
  final DwellFix? _member;
  final _Outside? _outside;
  final _Suspect? _suspect;
  final StopSiteAnchor? _reanchorCentre;
  final List<DwellFix> _reanchorMembers;
  final _Stay? _startedStay;

  /// Whether the fix starts a stay.
  bool get startsStay => _startedStay != null;

  /// Whether the kinematic rules held the fix back.
  bool get suspected => _kind == _Kind.suspect;
}

final class _Reference {
  const _Reference({
    required this.latitude,
    required this.longitude,
    required this.time,
    required this.sigma,
    required this.radius,
  });

  final double latitude;
  final double longitude;
  final DateTime time;
  final double sigma;
  final double radius;
}

final class _Suspect {
  const _Suspect(this.point, this.sigma, {this.after, this.leftAt});

  final KinematicPoint point;
  final double sigma;

  /// When the fix before it was captured.
  final DateTime? after;

  /// When the readings since then show the device left.
  final DateTime? leftAt;
}

final class _Outside {
  const _Outside({
    required this.point,
    required this.distance,
    required this.sigma,
    required this.away,
    this.impossible = false,
  });

  final KinematicPoint point;
  final double distance;
  final double sigma;

  /// Whether the fix can't be at the stay's place.
  final bool away;
  final bool impossible;
}

/// The fixes since the last one at a stay's place can't be at it.
final class _Away {
  _Away({required this.since, this.leftAt, this.movedAt});

  /// When it was left at the latest, by readings that came soon after.
  DateTime? leftBy;

  /// When the first of them was captured.
  final DateTime since;

  /// When the readings before it show the device left.
  final DateTime? leftAt;

  /// The same from moving readings alone, for a device found standing still at
  /// another place.
  final DateTime? movedAt;
}

final class _Stay {
  _Stay({
    required this.centre,
    required this.anchorPointId,
    required this.startedAt,
    required DwellFix? anchorMember,
    this.networkAnchored = false,
    DateTime? clockStartedAt,
  }) : clockStartedAt = clockStartedAt ?? startedAt {
    if (anchorMember != null) members.add(anchorMember);
  }

  StopSiteAnchor centre;
  final String? anchorPointId;
  final DateTime startedAt;

  /// Where the configured stop duration starts counting: [startedAt],
  /// unless the movement may have gone on into a silence after the anchor.
  final DateTime clockStartedAt;

  /// Whether the stay began on a fix that did not come from satellites, as
  /// under a low-power preset or where recording starts indoors.
  final bool networkAnchored;
  final List<DwellFix> members = <DwellFix>[];
  final List<_Outside> outsideRun = <_Outside>[];
  bool isStop = false;
  bool recordOpen = false;
  bool stillSeen = false;
  bool reanchored = false;
  int heldCount = 0;

  /// Poor fixes that tell places apart and were at this one.
  int placeCount = 0;
  DateTime? firstHeldAt;
  int? firstHeldSequence;
  int? lastHeldSequence;
  DateTime? lastHeldAt;
  DateTime? insideAt;
  _Away? away;

  void addMember(DwellFix member) {
    members.add(member);
    while (members.length > RouteDecisionEngine.maximumStayMembers) {
      members.removeAt(0);
    }
  }
}

/// What [RouteDecisionEngine] decides from, rebuilt from stored rows or
/// normalized to what a live fix will store.
abstract final class RouteDecisionInputs {
  /// The activity reading [point] stored as attached to its fix.
  static ActivitySnapshot activityOf(TrackPoint point) => ActivitySnapshot(
        type: point.activityType,
        confidence: point.activityConfidence,
        recordedAt: point.activityRecordedAt ??
            (point.activityAge == null
                ? null
                : point.capturedAt.subtract(point.activityAge!)),
        evidenceState: point.activityEvidenceState,
        source: point.activitySource ?? 'platform_activity',
        rawType: point.activityRawType,
        age: point.activityAge,
        probabilities: point.activityProbabilities,
      );

  /// The fix [point] was stored from, as the engine judges it.
  static RestoredFix restoredFix(TrackPoint point) => RestoredFix(
        point: point,
        sample: sampleOf(point),
        readings: point.activityReadings,
      );

  /// The quality flags to store with [sample], decided as [decision].
  static int flagsOf(FixQualityDecision decision, LocationSample sample) =>
      sample.captureBlockedBy == null
          ? decision.qualityFlags
          : decision.qualityFlags | TrackPointQualityFlag.afterCaptureBlock;

  /// The sample [point] was stored from. Of [LocationSample.captureBlockedBy]
  /// a point stores only that there was one.
  static LocationSample sampleOf(TrackPoint point) => LocationSample(
        latitude: point.latitude,
        longitude: point.longitude,
        capturedAt: point.capturedAt,
        altitude: point.altitude,
        horizontalAccuracy: point.horizontalAccuracy,
        verticalAccuracy: point.verticalAccuracy,
        speed: point.speed,
        speedAccuracy: point.speedAccuracy,
        heading: point.heading,
        headingAccuracy: point.headingAccuracy,
        isMocked: point.isMocked,
        mockDetectionAvailable: point.mockDetectionAvailable,
        isProducedByAccessory: point.isProducedByAccessory,
        mockEvidence: point.mockEvidence,
        provider: point.provider,
        eventId: point.nativeEventId,
        trackId: point.trackId,
        capturedActivity: activityOf(point),
        capturedMotionState: point.motionState,
        nativeReceivedAt: point.nativeReceivedAt,
        providerTimeDeltaMsAtReceipt: point.providerTimeDeltaMsAtReceipt,
        monotonicFixNanos: point.monotonicFixNanos,
        monotonicReceivedNanos: point.monotonicReceivedNanos,
        monotonicDomainId: point.monotonicDomainId,
        captureGenerationId: point.captureGenerationId,
        nativeSessionStartedAt: point.nativeSessionStartedAt,
        nativeLifecycle: point.nativeLifecycle,
        samplingProfile: point.samplingProfile,
        stepCount: point.stepCount,
        activityReadings: point.activityReadings,
        captureBlockedBy:
            point.qualityFlags & TrackPointQualityFlag.afterCaptureBlock == 0
                ? null
                : 'capture_blocked',
      );

  /// [sample] carrying [reading] as it will be stored with it, so a live
  /// decision uses exactly the evidence a later one re-reads. A reading is as
  /// old as it was at the fix, however late the phone delivered both, and
  /// fresh up to [freshness].
  static LocationSample withActivity(
    LocationSample sample,
    ActivitySnapshot reading, {
    required Duration freshness,
  }) {
    final activity = reading.evaluatedAt(sample.capturedAt, freshness);
    return LocationSample(
      latitude: sample.latitude,
      longitude: sample.longitude,
      capturedAt: sample.capturedAt,
      altitude: sample.altitude,
      horizontalAccuracy: sample.horizontalAccuracy,
      verticalAccuracy: sample.verticalAccuracy,
      speed: sample.speed,
      speedAccuracy: sample.speedAccuracy,
      heading: sample.heading,
      headingAccuracy: sample.headingAccuracy,
      isMocked: sample.isMocked,
      mockDetectionAvailable: sample.mockDetectionAvailable,
      isProducedByAccessory: sample.isProducedByAccessory,
      mockEvidence: sample.mockEvidence,
      provider: sample.provider,
      eventId: sample.eventId,
      trackId: sample.trackId,
      capturedActivity: activity,
      capturedMotionState: sample.capturedMotionState,
      capturedMotionEvidence: sample.capturedMotionEvidence,
      nativeReceivedAt: sample.nativeReceivedAt,
      providerTimeDeltaMsAtReceipt: sample.providerTimeDeltaMsAtReceipt,
      monotonicFixNanos: sample.monotonicFixNanos,
      monotonicReceivedNanos: sample.monotonicReceivedNanos,
      monotonicDomainId: sample.monotonicDomainId,
      captureGenerationId: sample.captureGenerationId,
      nativeSessionStartedAt: sample.nativeSessionStartedAt,
      nativeLifecycle: sample.nativeLifecycle,
      samplingProfile: sample.samplingProfile,
      stepCount: sample.stepCount,
      activityReadings: sample.activityReadings,
      activityReadingsDropped: sample.activityReadingsDropped,
      stepCoverage: sample.stepCoverage,
      profileTransitions: sample.profileTransitions,
      captureBlockedBy: sample.captureBlockedBy,
    );
  }
}
