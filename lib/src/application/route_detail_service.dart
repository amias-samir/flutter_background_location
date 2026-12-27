import 'dart:isolate';

import '../domain/derived_geometry.dart';
import '../domain/motion_policy.dart';
import '../domain/route_summary.dart';
import '../domain/stop_site.dart';
import '../domain/track.dart';
import '../domain/track_geodesy.dart';
import '../domain/track_point.dart';
import '../domain/track_segment.dart';
import '../domain/track_stop.dart';
import '../domain/track_stop_places.dart';
import '../domain/tracking_config.dart';
import '../domain/tracking_configuration_epoch.dart';
import '../domain/tracking_error.dart';
import '../domain/tracking_start.dart';
import '../storage/route_map_repository.dart';
import '../storage/summary_upkeep_repository.dart';
import '../storage/track_repository.dart';
import 'derived_geometry_service.dart';
import 'route_reviewer.dart';
import 'stop_episode_detector.dart';

/// Optional facade capability: route details kept in the route database
/// ([RouteSummary], [TripSummary]) and the current cleaned view.
abstract interface class TrackingSummaryController {
  /// [trackId]'s stored summary, at once.
  ///
  /// The numbers of a route recorded by an older version of the package are
  /// worked out again in the background. Until then the summary shows what
  /// is stored, marked [RouteSummary.isPending]; a `TrackHistoryEvent` tells
  /// when to read it again.
  Future<RouteSummary> routeSummary(String trackId);

  /// Totals over [tripId]'s legs, at once ([TripSummary.isPending]).
  Future<TripSummary> tripSummary(String tripId);

  /// [trackId]'s current stop-aware cleaned view: the newest completed run
  /// when it covers the route's newest point under the current cleaning
  /// version, otherwise a new one. Older runs are deleted, and the cleaned
  /// distance is stored in the route's summary.
  Future<DerivedGeometryRun> currentCleanedGeometry(String trackId);
}

/// Keeps a route's derived details in the route database: stops for routes
/// recorded without live stop records, and the cleaned view's distance.
final class RouteDetailService {
  RouteDetailService(this.repository);

  final TrackRepository repository;

  SummaryUpkeepRepository? get _upkeep {
    final store = repository;
    return store is SummaryUpkeepRepository
        ? store as SummaryUpkeepRepository
        : null;
  }

  /// The work under way on each repository's routes: the end of a route, an
  /// export and the background queue may ask for the same at the same time.
  static final Expando<Map<String, Future<void>>> _underWay =
      Expando<Map<String, Future<void>>>();

  /// Runs [work], or awaits it when it is under way for [trackId] already.
  Future<void> _once(
    String name,
    String trackId,
    Future<void> Function() work,
  ) {
    final underWay = _underWay[repository] ??= <String, Future<void>>{};
    final key = '$name/$trackId';
    return underWay[key] ??= work().whenComplete(() {
      underWay.remove(key);
    });
  }

  /// Whether finished routes can lack points, because they are still being
  /// read from a damaged database.
  bool get routesIncomplete => _upkeep?.routesIncomplete ?? false;

  /// Waits for them; false when some have to wait for the next opening.
  Future<bool> routesRestored() async => await _upkeep?.routesRestored ?? true;

  /// Completes when the totals an older version stored are up to date.
  Future<void> totalsRefreshed() async =>
      _upkeep?.backgroundSummaryRefresh ?? Future<void>.value();

  /// Brings [trackId]'s totals up to date when an older version stored them;
  /// returns whether it did.
  Future<bool> refreshTotals(String trackId) async =>
      await _upkeep?.refreshOutdatedSummary(trackId) ?? false;

  /// Works out whatever [trackId], once ended, still lacks: its totals, its
  /// review, its stops. Returns whether it lacked something.
  ///
  /// When that fails, the route keeps what it has and no longer counts as
  /// pending; the next time the app opens tries again.
  Future<bool> ensureDetails(String trackId) async {
    if (routesIncomplete && !await routesRestored()) return false;
    final store = repository;
    if (store is! RouteSummaryRepository) return false;
    final summaries = store as RouteSummaryRepository;
    Future<bool> lacksDetails() async =>
        (await summaries.routeSummary(trackId))?.isPending ?? false;
    if (!await lacksDetails()) return false;
    try {
      await refreshTotals(trackId);
      await ensureReviewed(trackId);
      await ensureStops(trackId);
    } on Object {
      _upkeep?.stopWaitingFor(trackId);
      return true;
    }
    if (await lacksDetails()) _upkeep?.stopWaitingFor(trackId);
    return true;
  }

  /// Derives and stores [trackId]'s stops once it has completed, when its
  /// stops are still [TrackStopSource.pending]. Stops come from the stored
  /// points with the offline stay rule ([StopEpisodeDetector]); the points
  /// never change.
  Future<void> ensureStops(String trackId) =>
      _once('stops', trackId, () => _deriveStopsOf(trackId));

  Future<void> _deriveStopsOf(String trackId) async {
    final store = repository;
    if (store is! RouteSummaryRepository) return;
    final summaries = store as RouteSummaryRepository;
    final summary = await summaries.routeSummary(trackId);
    if (summary == null || summary.stopsSource != TrackStopSource.pending) {
      return;
    }
    final track = await repository.getTrack(trackId);
    if (track == null ||
        (track.status != TrackStatus.completed &&
            track.status != TrackStatus.failed)) {
      return;
    }
    final bundle = await repository.loadTrackBundle(trackId);
    final config = track.config;
    // Off the UI isolate, as the review is: the closure captures only the
    // bundle and the configuration, never the repository.
    final stops = await Isolate.run(() => deriveStops(bundle, config));
    await summaries.storeDerivedStops(trackId, stops);
  }

  /// Decides [trackId] again under the current rules ([RouteReviewer]) once
  /// it has completed under older ones, and stores the review beside what it
  /// recorded: its stops, gaps, quality runs, step decisions and corrected
  /// distance then come from the review. Its points, their acceptance, its
  /// measured distance and its uploads never change.
  Future<void> ensureReviewed(String trackId) =>
      _once('review', trackId, () => _review(trackId));

  Future<void> _review(String trackId) async {
    final store = repository;
    if (store is! RouteReviewRepository) return;
    final reviews = store as RouteReviewRepository;
    if (!await reviews.awaitsReview(trackId)) return;
    final track = await repository.getTrack(trackId);
    if (track == null) return;
    final bundle = await repository.loadTrackBundle(trackId);
    final epochs = await reviews.configurationEpochsOf(trackId);
    final points = <TrackPoint>[
      for (final segment in bundle.segments) ...segment.points,
    ];
    final segments = <TrackSegment>[
      for (final segment in bundle.segments) segment.segment,
    ];
    final epochsById = <String, TrackingConfigurationEpoch>{
      for (final epoch in epochs) epoch.id: epoch,
    };
    final config = track.config;
    // A long route's replay runs off the UI isolate.
    final review = await Isolate.run(() {
      final review = const RouteReviewer().review(
        trackId: trackId,
        points: points,
        segments: segments,
        epochs: epochsById,
        fallbackConfig: config,
      );
      // An explicit capture intent keeps no stays while it records, so its
      // stops come from the offline stay rule, reviewed or not.
      return config.captureIntent == RouteCaptureIntent.adaptive
          ? review
          : review
              .withStops(TrackStopPlaces.merge(deriveStops(bundle, config)));
    });
    await reviews.storeRouteReview(review);
  }

  /// Reviews completed routes still waiting for it, oldest first, [batch] at
  /// a time; with [owner], only that owner's.
  ///
  /// [beforeEach] runs before each route (FLT-21): the client lets fixes
  /// already queued commit first, so a long review never sits in front of
  /// live recording.
  Future<void> backfillReviews({
    TrackingOwner? owner,
    int batch = 10,
    Future<void> Function()? beforeEach,
  }) async {
    final store = repository;
    if (store is! RouteReviewRepository) return;
    final reviews = store as RouteReviewRepository;
    await _backfill(
      batch: batch,
      awaiting: (limit) =>
          reviews.tracksAwaitingReview(limit: limit, owner: owner),
      beforeEach: beforeEach,
      prepare: ensureReviewed,
    );
  }

  /// Derives stops for completed routes still waiting for them, oldest
  /// first, [batch] at a time; with [owner], only that owner's.
  Future<void> backfillStops({
    int batch = 20,
    TrackingOwner? owner,
    Future<void> Function()? beforeEach,
  }) async {
    final store = repository;
    if (store is! RouteSummaryRepository) return;
    final summaries = store as RouteSummaryRepository;
    await _backfill(
      batch: batch,
      awaiting: (limit) =>
          summaries.tracksAwaitingStops(limit: limit, owner: owner),
      beforeEach: beforeEach,
      prepare: ensureStops,
    );
  }

  /// Runs [prepare] once for every route [awaiting] lists, oldest first. A
  /// route that fails stays listed and is passed over, so it never holds
  /// back the routes behind it; its next read reports what is wrong.
  Future<void> _backfill({
    required int batch,
    required Future<List<String>> Function(int limit) awaiting,
    required Future<void> Function()? beforeEach,
    required Future<void> Function(String trackId) prepare,
  }) async {
    final tried = <String>{};
    // Tried routes still at the front of the list.
    var stuck = 0;
    while (true) {
      final limit = batch + stuck;
      final listed = await awaiting(limit);
      final pending = <String>[
        for (final trackId in listed)
          if (!tried.contains(trackId)) trackId,
      ];
      stuck = listed.length - pending.length;
      if (pending.isEmpty) {
        if (listed.length < limit) return;
        continue;
      }
      for (final trackId in pending) {
        await beforeEach?.call();
        tried.add(trackId);
        try {
          await prepare(trackId);
        } on Object {
          // Passed over; a closed database ends the pass at the next list.
          _upkeep?.stopWaitingFor(trackId);
        }
      }
    }
  }

  /// Stops of [bundle]'s segments by the offline stay rule.
  static List<TrackStop> deriveStops(
      TrackBundle bundle, TrackingConfig config) {
    final detector = StopEpisodeDetector(config);
    final stops = <TrackStop>[];
    for (final source in bundle.segments) {
      final accepted = source.points.where((point) => point.accepted).toList()
        ..sort((a, b) => a.sequence.compareTo(b.sequence));
      if (accepted.length < 2) continue;
      final held = source.points.where((point) => !point.accepted).toList();
      for (final episode in detector.detect(accepted, heldEvidence: held)) {
        final first = accepted[episode.firstIndex];
        final last = accepted[episode.lastIndex];
        final departure = episode.lastIndex + 1 < accepted.length
            ? accepted[episode.lastIndex + 1]
            : null;
        final members = <TrackPoint>[
          ...accepted.sublist(episode.firstIndex, episode.lastIndex + 1),
          ...held.where(
            (point) =>
                point.sequence > first.sequence &&
                point.sequence < (departure?.sequence ?? last.sequence + 1),
          ),
        ]..sort((a, b) => a.sequence.compareTo(b.sequence));
        final centre = DwellRun.centreOf(<DwellFix>[
          for (final point in members)
            DwellFix(
              latitude: point.latitude,
              longitude: point.longitude,
              sigmaMeters: MotionPolicyV2.sigmaMeters(
                horizontalAccuracy: point.horizontalAccuracy,
                hasSpeedAccuracy: point.speedAccuracy != null,
                hasVerticalAccuracy: point.verticalAccuracy != null,
                fallbackAccuracyMeters: config.maximumAcceptedAccuracyMeters,
              ),
              capturedAt: point.capturedAt,
            ),
        ]);
        stops.add(
          TrackStop(
            id: '',
            trackId: bundle.track.id,
            segmentId: source.segment.id,
            kind: TrackStopKind.dwell,
            latitude: episode.latitude,
            longitude: episode.longitude,
            centreSigmaMeters: centre.sigmaMeters,
            radiusMeters: MotionPolicyV2.holdRadiusMeters(
              anchorSigmaMeters: centre.sigmaMeters,
              fixSigmaMeters: centre.sigmaMeters,
            ),
            startedAt: first.capturedAt,
            lastSeenAt: members.last.capturedAt,
            endedAt: departure?.capturedAt ?? members.last.capturedAt,
            evidenceCount: members.length,
            qualityPolicyVersion: first.qualityPolicyVersion ?? 1,
            firstSequence: first.sequence,
            lastSequence: members.last.sequence,
            arrivalPointId: episode.firstIndex > 0
                ? accepted[episode.firstIndex - 1].id
                : null,
            departurePointId: departure?.id,
          ),
        );
      }
    }
    return stops;
  }

  /// See [TrackingSummaryController.currentCleanedGeometry].
  Future<DerivedGeometryRun> currentCleanedGeometry(
    TrackingOwner owner,
    String trackId,
  ) async {
    final store = repository;
    if (store is! DerivedGeometryRepository) {
      throw const TrackingStorageException(
        code: 'capability_unsupported',
        message: 'This repository does not support derived geometry.',
      );
    }
    final derived = store as DerivedGeometryRepository;
    final track = await repository.getTrack(trackId);
    if (track == null || !owner.owns(track)) {
      throw const TrackingOwnershipException(
        code: 'track_not_found_in_owner_scope',
        message: 'The route is not available in the current owner scope.',
      );
    }
    final runs = (await derived.listDerivedGeometryRuns(
      owner: owner,
      trackId: trackId,
    ))
        .where(
          (run) =>
              run.algorithm ==
                  DerivedGeometryAlgorithm.stopAwareRouteCleaning &&
              run.status == DerivedGeometryRunStatus.completed,
        )
        .toList()
      ..sort((a, b) => b.createdAt.compareTo(a.createdAt));
    // Settings changed twice between two fixes skip a sequence, so the next
    // one does not tell the newest.
    final newestSequence = store is ContinuityTrackRepository
        ? (await (store as ContinuityTrackRepository).findLastRawPoint(trackId))
                ?.sequence ??
            0
        : track.nextSequence - 1;
    final reusable = runs.isNotEmpty &&
        runs.first.sourceMaximumSequence >= newestSequence &&
        runs.first.algorithmVersion ==
            DerivedGeometryAlgorithm.stopAwareRouteCleaningVersion;
    final service = DerivedGeometryService(repository);
    final current = reusable
        ? runs.first
        : await service.derive(
            owner: owner,
            trackId: trackId,
            request: const DerivedGeometryRequest(
              name: 'cleaned',
              algorithm: DerivedGeometryAlgorithm.stopAwareRouteCleaning,
            ),
          );
    if (store is RouteSummaryRepository) {
      final summaries = store as RouteSummaryRepository;
      final summary = await summaries.routeSummary(trackId);
      if (summary?.cleanedRunId != current.id) {
        await summaries.recordCleanedGeometry(
          trackId,
          runId: current.id,
          distanceMeters: await _cleanedPathMeters(owner, trackId, current),
        );
      }
    }
    // Superseded runs go only once the summary names the current one, so a
    // reader never meets a summary that names a deleted run.
    for (final stale in runs.where((run) => run.id != current.id)) {
      await derived.deleteDerivedGeometryRun(
        owner: owner,
        trackId: trackId,
        runId: stale.id,
      );
    }
    return current;
  }

  /// Length of [run]'s cleaned path, segment by segment: read from its
  /// stored coordinates when the repository can, else from its map view.
  Future<double> _cleanedPathMeters(
    TrackingOwner owner,
    String trackId,
    DerivedGeometryRun run,
  ) async {
    final store = repository;
    if (store is DerivedPathRepository) {
      return (store as DerivedPathRepository).derivedPathMeters(run.id);
    }
    final bundle = await DerivedGeometryService(repository).loadForMap(
      owner: owner,
      trackId: trackId,
      geometry: TrackGeometrySelection.derived(run.id),
    );
    return _acceptedPathMeters(bundle);
  }

  /// Length of [bundle]'s accepted points, segment by segment.
  static double _acceptedPathMeters(TrackBundle bundle) {
    var total = 0.0;
    for (final segment in bundle.segments) {
      TrackPoint? previous;
      for (final point in segment.points) {
        if (!point.accepted) continue;
        if (previous != null) {
          total += TrackGeodesy.sphericalHaversineMeters(
            previous.latitude,
            previous.longitude,
            point.latitude,
            point.longitude,
          );
        }
        previous = point;
      }
    }
    return total;
  }
}
