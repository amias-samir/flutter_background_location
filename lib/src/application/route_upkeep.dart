import 'dart:async';

import '../domain/tracking_start.dart';
import '../storage/point_layout_repository.dart';
import '../storage/track_repository.dart';
import 'route_detail_service.dart';

/// Works out in the background what one owner's ended routes still lack, one
/// route at a time: the totals, review and stops of routes an older version
/// recorded, the cleaned view of a map, and the compaction of clean routes.
///
/// Routes someone looks at go first. Every step is stored by itself, so the
/// next opening goes on where this one ended.
final class RouteUpkeep {
  RouteUpkeep({
    required this.owner,
    required this.details,
    required this.turn,
    required this.cleanView,
    required this.changed,
    this.quietTime = const Duration(seconds: 1),
  });

  final TrackingOwner owner;
  final RouteDetailService details;

  /// Awaited before each route: opening and recording go first.
  final Future<void> Function() turn;

  /// Brings a route's cleaned view up to date.
  final Future<void> Function(String trackId) cleanView;

  /// Hears which route changed, or null when several did, at most once per
  /// [quietTime], so a list that reloads never does so all the time.
  final void Function(String? trackId) changed;
  final Duration quietTime;

  /// Routes someone asked for, the most urgent first, and whether their
  /// cleaned view is wanted too.
  final Map<String, bool> _wanted = <String, bool>{};
  final Set<String> _untold = <String>{};
  Timer? _quiet;
  Future<void>? _work;

  /// Completes when a route is asked for, or the queue ends.
  Completer<void>? _asked;
  bool _catchUp = false;
  bool _stopped = false;

  /// Prepares [trackIds] before the routes nobody looks at; [first] puts them
  /// before those asked for earlier too, as for a map just opened.
  void want(
    Iterable<String> trackIds, {
    bool cleanedView = false,
    bool first = false,
  }) {
    final asked = <String, bool>{
      for (final id in trackIds) id: cleanedView || (_wanted[id] ?? false),
    };
    if (_stopped || asked.isEmpty) return;
    if (first) {
      final others = <String, bool>{
        for (final MapEntry(:key, :value) in _wanted.entries)
          if (!asked.containsKey(key)) key: value,
      };
      _wanted
        ..clear()
        ..addAll(asked)
        ..addAll(others);
    } else {
      _wanted.addAll(asked);
    }
    _wake();
    _start();
  }

  void _wake() {
    _asked?.complete();
    _asked = null;
  }

  /// Goes through all routes of [owner] that lack something, oldest first.
  void catchUp() {
    if (_stopped) return;
    _catchUp = true;
    _start();
  }

  /// Ends after the current step and tells nobody any more.
  Future<void> stop() async {
    _stopped = true;
    _catchUp = false;
    _wanted.clear();
    _untold.clear();
    _quiet?.cancel();
    _quiet = null;
    _wake();
    await _work;
  }

  void _start() {
    _work ??= _run().catchError((Object _) {}).whenComplete(() {
      _work = null;
      if (_wanted.isNotEmpty || _catchUp) _start();
    });
  }

  Future<void> _run() async {
    // The read that asked returns first.
    await Future<void>.delayed(Duration.zero);
    if (details.routesIncomplete) {
      if (!await details.routesRestored()) {
        // The next opening goes on.
        _wanted.clear();
        _catchUp = false;
      }
    }
    while (!_stopped && (_wanted.isNotEmpty || _catchUp)) {
      await _prepareWanted();
      if (_stopped || !_catchUp) continue;
      _catchUp = false;
      for (final pass in <Future<void> Function()>[
        _awaitTotals,
        () => details.backfillReviews(owner: owner, beforeEach: _betweenRoutes),
        () => details.backfillStops(owner: owner, beforeEach: _betweenRoutes),
        _compact,
        _pack,
      ]) {
        if (_stopped) return;
        try {
          await pass();
        } on Object {
          // The next opening tries again.
        }
      }
    }
  }

  /// Waits until the repository has recalculated the totals an older version
  /// stored. After an update that takes a while for a long history, so the
  /// routes somebody opens meanwhile are served in between.
  Future<void> _awaitTotals() async {
    var refreshed = false;
    final totals = details.totalsRefreshed().catchError((Object _) {
      // The next opening tries again.
    }).whenComplete(() => refreshed = true);
    while (!refreshed && !_stopped) {
      final asked = _asked = Completer<void>();
      await Future.any(<Future<void>>[totals, asked.future]);
      await _prepareWanted();
    }
    _asked = null;
  }

  Future<void> _betweenRoutes() async {
    await _prepareWanted();
    if (_stopped) throw StateError('Route upkeep has stopped.');
  }

  Future<void> _letOthersGoFirst() async {
    try {
      await turn();
    } on Object {
      // Nothing left to wait for.
    }
  }

  Future<void> _prepareWanted() async {
    await _letOthersGoFirst();
    while (_wanted.isNotEmpty && !_stopped) {
      // Quick for each route, so the numbers of a whole list come first.
      for (final trackId in _wanted.keys.toList(growable: false)) {
        try {
          if (await details.refreshTotals(trackId)) _tellAbout(trackId);
        } on Object {
          // Reported with the route's details.
        }
        if (_stopped) return;
      }
      if (_wanted.isEmpty) return;
      final trackId = _wanted.keys.first;
      await _prepare(trackId, cleanedView: _wanted.remove(trackId)!);
      await _letOthersGoFirst();
    }
  }

  Future<void> _prepare(String trackId, {required bool cleanedView}) async {
    // Whoever asked for the details waits for an answer, also when another
    // step was faster.
    var news = !cleanedView;
    try {
      if (await details.ensureDetails(trackId)) news = true;
      if (cleanedView && !_stopped) {
        await cleanView(trackId);
        news = true;
      }
    } on Object {
      // The next map asks again.
    }
    if (news) _tellAbout(trackId);
  }

  /// Compacts ended clean routes, a batch at a time, once their stops are
  /// stored.
  Future<void> _compact() async {
    final store = details.repository;
    if (store is! RecordingDetailRepository) return;
    final compaction = store as RecordingDetailRepository;
    while (!_stopped && await compaction.compactCleanRoutes(owner: owner) > 0) {
      await _prepareWanted();
    }
  }

  /// Moves the points of finished routes to the smaller layout, which changes
  /// nothing anyone reads.
  Future<void> _pack() async {
    final store = details.repository;
    if (store is! PointLayoutRepository) return;
    final layout = store as PointLayoutRepository;
    while (!_stopped) {
      final waiting = await layout.tracksAwaitingPacking();
      if (waiting.isEmpty) return;
      for (final trackId in waiting) {
        await layout.packTrack(trackId, betweenSteps: _betweenRoutes);
      }
    }
  }

  void _tellAbout(String trackId) {
    if (_stopped) return;
    _untold.add(trackId);
    if (_quiet == null) _tell();
  }

  void _tell() {
    _quiet = null;
    if (_stopped || _untold.isEmpty) return;
    final trackId = _untold.length == 1 ? _untold.single : null;
    _untold.clear();
    _quiet = Timer(quietTime, _tell);
    changed(trackId);
  }
}
