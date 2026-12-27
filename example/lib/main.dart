import 'dart:async';
import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_background_location_tracker/flutter_background_location_tracker.dart';

import 'field_test.dart';
import 'history_page.dart';
import 'messages.dart';
import 'recorded_tracks_section.dart';
import 'recorded_trips_section.dart';
import 'route_map_page.dart';
import 'route_totals.dart';
import 'setup_card.dart';
import 'share_export.dart';
import 'tracking_controls.dart';
import 'tracking_dialogs.dart';

typedef ExampleTrackingControllerFactory =
    Future<TrackingController> Function(
      TrackingOwner owner,
      TrackRecordRetentionPolicy retention,
    );

/// The Trip whose current leg is [trackId]. A Trip is active while its leg
/// records and suspended while the leg is paused or interrupted, so Complete
/// Trip looks in both.
Future<Trip?> findOpenTrip(
  MultiDayTripController tracking,
  TrackingOwner owner,
  String trackId,
) async {
  final open = await tracking.listTripPage(
    TripQuery(
      owner: owner,
      limit: 10,
      statuses: const <TripStatus>{TripStatus.active, TripStatus.suspended},
    ),
  );
  for (final trip in open.items) {
    if (trip.currentLegTrackId == trackId) return trip;
  }
  return null;
}

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const TrackingExampleApp());
}

class TrackingExampleApp extends StatelessWidget {
  const TrackingExampleApp({super.key, this.controllerFactory});

  final ExampleTrackingControllerFactory? controllerFactory;

  @override
  Widget build(BuildContext context) {
    // Soft ink on a soft grey background: dark slate text and grey labels, white cards with a hairline border, no shadows.
    final colors =
        ColorScheme.fromSeed(
          seedColor: const Color(0xFF00796B),
          brightness: Brightness.light,
        ).copyWith(
          onSurface: const Color(0xFF3C4347),
          // At least 4.5:1 on both backgrounds (WCAG AA), for sunlight.
          onSurfaceVariant: const Color(0xFF5A6166),
          surfaceContainerLow: Colors.white,
          surfaceContainerLowest: const Color(0xFFF4F6F5),
        );
    final base = Typography.material2021().black.apply(
      bodyColor: colors.onSurface,
      displayColor: colors.onSurface,
    );
    final textTheme = base.copyWith(
      titleLarge: base.titleLarge?.copyWith(fontWeight: FontWeight.w500),
      titleMedium: base.titleMedium?.copyWith(fontWeight: FontWeight.w500),
      titleSmall: base.titleSmall?.copyWith(fontWeight: FontWeight.w500),
    );
    return MaterialApp(
      debugShowCheckedModeBanner: false,
      title: 'Background location tracker',
      theme: ThemeData(
        colorScheme: colors,
        textTheme: textTheme,
        scaffoldBackgroundColor: colors.surfaceContainerLowest,
        appBarTheme: AppBarTheme(
          backgroundColor: colors.surfaceContainerLowest,
          foregroundColor: colors.onSurface,
          elevation: 0,
          scrolledUnderElevation: 1,
          titleTextStyle: textTheme.titleLarge?.copyWith(
            color: colors.onSurface,
            fontWeight: FontWeight.w600,
          ),
        ),
        cardTheme: CardThemeData(
          elevation: 0,
          color: colors.surfaceContainerLow,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(16),
            side: BorderSide(
              color: colors.outlineVariant.withValues(alpha: 0.5),
            ),
          ),
        ),
        filledButtonTheme: const FilledButtonThemeData(
          style: ButtonStyle(minimumSize: WidgetStatePropertyAll(Size(0, 52))),
        ),
        outlinedButtonTheme: const OutlinedButtonThemeData(
          style: ButtonStyle(minimumSize: WidgetStatePropertyAll(Size(0, 52))),
        ),
        snackBarTheme: const SnackBarThemeData(
          behavior: SnackBarBehavior.floating,
        ),
        bottomSheetTheme: BottomSheetThemeData(
          backgroundColor: colors.surfaceContainerLow,
        ),
        useMaterial3: true,
      ),
      home: TrackingExamplePage(controllerFactory: controllerFactory),
    );
  }
}

class TrackingExamplePage extends StatefulWidget {
  const TrackingExamplePage({super.key, this.controllerFactory});

  final ExampleTrackingControllerFactory? controllerFactory;

  @override
  State<TrackingExamplePage> createState() => _TrackingExamplePageState();
}

class _TrackingExamplePageState extends State<TrackingExamplePage> {
  static const _owner = TrackingOwner(
    userId: 'example-user',
    organizationId: 'example-organization',
  );

  /// Whether this build records and shows diagnostics: debug builds do,
  /// profile and release builds record a clean route and show only it and
  /// its stops ([TrackingConfiguration.recordingDetail]).
  static final _recordsDiagnostics =
      TrackingClient.resolveRecordingDetail(FieldTest.recordingDetail) ==
      RouteRecordingDetail.full;

  final List<StreamSubscription<Object?>> _subscriptions =
      <StreamSubscription<Object?>>[];
  TrackingController? _tracking;
  TrackingSessionSnapshot? _session;

  /// Why the controller could not be opened; null once it is.
  Object? _openError;

  /// The newest Trip whose last day has ended and that is not completed.
  Trip? _openTrip;

  /// The lifecycle command that runs, and the buttons as they were when
  /// something started running: they stay in place until it is done.
  TrackingCommand? _running;
  _LifecycleActions? _actionsBefore;

  /// Whether the user changed how routes are captured since the last start.
  /// Unless they did, the next day of a Trip keeps the Trip's own way.
  bool _captureChanged = false;
  TrackRecordRetentionPolicy _retention = TrackRecordRetentionPolicy.keepAll;
  TrackingAccuracy _accuracy = TrackingAccuracy.high;
  RouteCaptureIntent _captureIntent = RouteCaptureIntent.adaptive;
  MotionFusionMode _motionFusionMode = MotionFusionMode.platformActivityOnly;
  MultiDayRoutePresentation _routePresentation =
      MultiDayRoutePresentation.separateRecordedParts;

  /// The loaded history and whether a command runs; the history page
  /// listens to it.
  final ValueNotifier<RecordedHistory> _history =
      ValueNotifier<RecordedHistory>(const RecordedHistory(busy: true));
  String? _historyCursor;

  List<Track> get _tracks => _history.value.tracks;
  List<RecordedTripSummary> get _trips => _history.value.trips;
  bool get _busy => _history.value.busy;
  set _busy(bool value) =>
      _history.value = _history.value.copyWith(busy: value);

  @override
  void initState() {
    super.initState();
    unawaited(_openController());
  }

  Future<void> _openController() async {
    if (_openError != null) {
      setState(() {
        _openError = null;
        _busy = true;
      });
    }
    await _cancelSubscriptions();
    try {
      final previous = _tracking;
      _tracking = null;
      if (previous != null) await previous.dispose();
      final controller =
          await (widget.controllerFactory?.call(_owner, _retention) ??
              TrackingClient.openWithTrips(
                owner: _owner,
                configuration: TrackingConfiguration(
                  recordRetentionPolicy: _retention,
                  recordingDetail: FieldTest.recordingDetail,
                ),
              ));
      _tracking = controller;
      _history.value = RecordedHistory(
        tripMode: controller is MultiDayTripController,
        busy: true,
      );
      _subscriptions
        ..add(
          controller.sessionStream.listen((session) {
            if (mounted) setState(() => _session = session);
          }),
        )
        ..add(controller.trackHistoryEvents.listen((_) => _reloadHistory()));
      _session = controller.currentSession;
      await _refreshHistory();
      if (!_captureChanged) await _showLastPreferences(controller);
      if (mounted) setState(() => _busy = false);
    } on Object catch (error) {
      if (!mounted) return;
      setState(() {
        _openError = _tracking == null ? error : null;
        _busy = false;
      });
      if (_tracking != null) _showError(error);
    }
  }

  /// Shows how the newest route was recorded, so that a restart of the app
  /// does not change how the next one is.
  Future<void> _showLastPreferences(TrackingController controller) async {
    final page = await controller.listTrackPage(TrackQuery(limit: 1));
    final config = page.items.firstOrNull?.config;
    if (!mounted || config == null) return;
    setState(() {
      _accuracy = config.accuracy;
      _captureIntent = config.captureIntent;
      _motionFusionMode = config.motionFusionMode;
      _routePresentation =
          _trips.firstOrNull?.trip.routePresentation ?? _routePresentation;
    });
  }

  Future<void> _cancelSubscriptions() async {
    for (final subscription in _subscriptions) {
      await subscription.cancel();
    }
    _subscriptions.clear();
  }

  /// Runs [action], one at a time; [command] names the button that started
  /// it.
  Future<void> _run(
    Future<void> Function() action, {
    TrackingCommand? command,
  }) async {
    if (_busy) return;
    setState(() {
      _actionsBefore = _LifecycleActions.of(_session, _waitingTrip);
      _running = command;
      _busy = true;
    });
    try {
      await action();
    } on Object catch (error) {
      _showError(error);
    }
    if (!mounted) return;
    setState(() {
      _actionsBefore = null;
      _running = null;
      _busy = false;
    });
  }

  void _showError(Object error) {
    if (!mounted) return;
    _showMessage(
      friendlyMessage(error, showCode: _recordsDiagnostics),
      error: true,
    );
  }

  /// Says that [what] was exported and where to find it. An iPhone's paths
  /// mean nothing to people: the files show in the Files app, and can be
  /// shared from here.
  void _showExported(String what, List<String> paths) {
    if (Theme.of(context).platform == TargetPlatform.iOS) {
      return _showMessage(
        'Exported $what. ${paths.length == 1 ? 'The file is' : 'The files are'}'
        ' in the Files app.',
        action: ('Share', () => unawaited(_share(paths))),
      );
    }
    _showMessage(
      'Exported $what to ${paths.join(', ')}',
      action: (
        'Copy',
        () =>
            unawaited(Clipboard.setData(ClipboardData(text: paths.join('\n')))),
      ),
    );
  }

  Future<void> _share(List<String> paths) async {
    try {
      await shareExportedFiles(paths);
    } on PlatformException {
      _showMessage('The files could not be shared.', error: true);
    }
  }

  /// Shows [message] in a snack bar, longer when it has an [action].
  void _showMessage(
    String message, {
    bool error = false,
    (String, VoidCallback)? action,
  }) {
    if (!mounted) return;
    final colors = Theme.of(context).colorScheme;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          content: Text(
            message,
            style: error ? TextStyle(color: colors.onErrorContainer) : null,
          ),
          backgroundColor: error ? colors.errorContainer : null,
          duration: Duration(seconds: action == null ? 4 : 8),
          action: switch (action) {
            (final label, final onPressed) => SnackBarAction(
              label: label,
              onPressed: onPressed,
            ),
            null => null,
          },
        ),
      );
  }

  /// How many Trips or routes the history loads at a time.
  static const _historyPage = 25;

  /// Loads run one after the other: a page is added to the list its cursor
  /// came from.
  Future<void> _historyLoads = Future<void>.value();
  Future<void>? _nextRefresh;

  /// Loads the history again, as much of it as is shown. Everyone who asks
  /// before that begins shares the load.
  Future<void> _refreshHistory() => _nextRefresh ??= _afterLoads(() {
    _nextRefresh = null;
    return _loadHistory();
  });

  /// [_refreshHistory] outside of a command.
  Future<void> _reloadHistory() async {
    try {
      await _refreshHistory();
    } on Object catch (error) {
      _showError(error);
    }
  }

  Future<void> _loadMore() async {
    if (_history.value.loadingMore) return;
    _history.value = _history.value.copyWith(loadingMore: true);
    try {
      await _afterLoads(() => _loadHistory(more: true));
    } on Object catch (error) {
      _showError(error);
    }
    if (!mounted) return;
    _history.value = _history.value.copyWith(loadingMore: false);
  }

  Future<void> _afterLoads(Future<void> Function() load) {
    final result = _historyLoads.then((_) => load());
    _historyLoads = result.catchError((_) {});
    return result;
  }

  /// Loads what the page shows, or [more] of it.
  Future<void> _loadHistory({bool more = false}) async {
    final tracking = _tracking;
    if (tracking == null) return;
    try {
      final loaded = tracking is MultiDayTripController
          ? await _loadTrips(tracking as MultiDayTripController, more: more)
          : await _loadTracks(tracking, more: more);
      if (mounted && identical(tracking, _tracking)) setState(loaded);
    } on Object {
      // Else another way of keeping routes was chosen meanwhile.
      if (identical(tracking, _tracking)) rethrow;
    }
  }

  /// Reads [more] entries, or those shown now again, page by page. [next]
  /// is the cursor of the rest.
  Future<(List<T>, String?)> _readHistory<T>(
    List<T> shown,
    Future<(List<T>, String?)> Function(int limit, String? cursor) page, {
    required bool more,
  }) async {
    final items = <T>[if (more) ...shown];
    final wanted = more
        ? shown.length + _historyPage
        : math.max(shown.length, _historyPage);
    String? next = more ? _historyCursor : null;
    do {
      final (found, rest) = await page(
        math.min(wanted - items.length, 100),
        next,
      );
      items.addAll(found);
      next = rest;
    } while (next != null && items.length < wanted);
    return (List<T>.unmodifiable(items), next);
  }

  Future<VoidCallback> _loadTracks(
    TrackingController tracking, {
    required bool more,
  }) async {
    final summaries = tracking is TrackingSummaryController
        ? tracking as TrackingSummaryController
        : null;
    final totals = <String, RouteTotals>{if (more) ..._history.value.totals};
    final (tracks, next) = await _readHistory(_tracks, more: more, (
      limit,
      cursor,
    ) async {
      final page = await tracking.listTrackPage(
        TrackQuery(limit: limit, cursor: cursor),
      );
      if (summaries != null) {
        for (final track in page.items) {
          totals[track.id] = RouteTotals.ofRoute(
            await summaries.routeSummary(track.id),
          );
        }
      }
      return (page.items, page.nextCursor);
    });
    return () {
      _history.value = _history.value.copyWith(
        tripMode: false,
        tracks: tracks,
        totals: Map<String, RouteTotals>.unmodifiable(totals),
        hasMore: next != null,
      );
      _historyCursor = next;
    };
  }

  Future<VoidCallback> _loadTrips(
    MultiDayTripController tracking, {
    required bool more,
  }) async {
    final summaries = tracking is TrackingSummaryController
        ? tracking as TrackingSummaryController
        : null;
    // Each Trip's details are stored in the route database.
    Future<RecordedTripSummary> summarized(Trip trip) async =>
        RecordedTripSummary(
          trip: trip,
          totals: summaries == null
              ? null
              : RouteTotals.ofTrip(await summaries.tripSummary(trip.id)),
        );
    final (trips, next) = await _readHistory(_trips, more: more, (
      limit,
      cursor,
    ) async {
      final page = await tracking.listTripPage(
        TripQuery(owner: _owner, limit: limit, cursor: cursor),
      );
      return (await Future.wait(page.items.map(summarized)), page.nextCursor);
    });
    final open = await tracking.listTripPage(
      const TripQuery(
        owner: _owner,
        limit: 1,
        statuses: <TripStatus>{TripStatus.suspended},
      ),
    );
    return () {
      _openTrip = open.items.firstOrNull;
      _history.value = _history.value.copyWith(
        tripMode: true,
        trips: trips,
        hasMore: next != null,
      );
      _historyCursor = next;
    };
  }

  /// Asks for whatever recording still needs, in one go; true when a route
  /// can start. The setup card names what is still missing after a refusal.
  Future<bool> _ensureReady() async {
    final tracking = _tracking!;
    final readiness = await tracking.prepareToRecord(
      explainBackground: _explainBackground,
    );
    if (readiness.canStart) return true;
    final step = SetupStep.of(readiness);
    if (!mounted || step == null || !readiness.needsSettings) return false;
    final open = await confirmAction(
      context,
      icon: step.icon,
      title: step.title,
      message: step.reason,
      action: 'Open settings',
      cancel: 'Not now',
    );
    if (open) await tracking.openSetupSettings();
    return false;
  }

  /// Both stores require this explanation before the background permission.
  Future<bool> _explainBackground() async =>
      mounted &&
      await confirmAction(
        context,
        icon: Icons.my_location_rounded,
        title: 'Allow background location',
        message:
            'This app records your location while a route is active, also when '
            'the screen is locked or another app is open. Choose '
            '"${Theme.of(context).platform == TargetPlatform.iOS ? 'Always' : 'Allow all the time'}" '
            'in the next step. Nothing is recorded while no route is active.',
        action: 'Continue',
        cancel: 'Not now',
      );

  Future<void> _setUp() => _run(_ensureReady);

  /// Opens the setting a waiting recording needs; it goes on by itself.
  Future<void> _openNeededSettings() =>
      _run(() async => _tracking!.openSetupSettings());

  /// How the next route is captured, as the preferences say.
  TrackingConfig _captureConfig() => TrackingConfig(
    accuracy: _accuracy,
    captureIntent: _captureIntent,
    stationaryLocationAccuracy: FieldTest.stillAccuracy,
    motionFusionMode: _motionFusionMode,
    mockLocationPolicy: MockLocationPolicy.flag,
  );

  Future<void> _start() => _run(command: TrackingCommand.start, () async {
    if (!await _ensureReady() || !mounted) return;
    final routeId = await showDialog<String>(
      context: context,
      builder: (_) => const RouteIdentifierDialog(),
    );
    if (routeId == null) return;
    final config = _captureConfig();
    final tracking = _tracking!;
    if (tracking is MultiDayTripController) {
      await (tracking as MultiDayTripController).startTrip(
        TripStartRequest(
          routeId: routeId,
          config: config,
          dayLabel: 'Day 1',
          routePresentation: _routePresentation,
        ),
      );
    } else {
      await tracking.startNewTrack(
        TrackStartRequest(owner: _owner, routeId: routeId, config: config),
      );
    }
    _captureChanged = false;
    await _refreshHistory();
  });

  Future<void> _pause() => _run(command: TrackingCommand.pause, () async {
    await _tracking!.pauseCurrentTrack(reason: 'example_pause');
    await _refreshHistory();
  });

  Future<void> _resume() => _run(command: TrackingCommand.resume, () async {
    if (!await _ensureReady()) return;
    await _tracking!.resumeCurrentTrack();
    await _refreshHistory();
  });

  Future<Trip?> _currentTrip() async {
    final tracking = _tracking;
    final trackId = _session?.currentTrack?.id;
    if (tracking is! MultiDayTripController || trackId == null) return null;
    return findOpenTrip(tracking as MultiDayTripController, _owner, trackId);
  }

  Future<void> _endDay() async {
    final tracking = _tracking;
    if (tracking is! MultiDayTripController) return;
    final trip = await _currentTrip();
    if (trip == null || !mounted) return;
    final day = trip.legCount;
    final records = _session?.status.lifecycle == TrackerLifecycle.tracking;
    final confirmed = await confirmAction(
      context,
      icon: Icons.bedtime_outlined,
      title: 'End day $day?',
      message:
          '${records ? 'Recording stops and day' : 'Day'} $day is closed. The '
          'Trip stays open: start day ${day + 1} when you go on, or complete '
          'the Trip.${records ? ' For a short break, use Pause.' : ''}',
      action: 'End day $day',
    );
    if (!confirmed) return;
    await _run(command: TrackingCommand.endDay, () async {
      await (tracking as MultiDayTripController).endCurrentDay(
        reason: 'overnight',
      );
      await _refreshHistory();
    });
  }

  Future<void> _complete() async {
    final tracking = _tracking;
    if (tracking is MultiDayTripController) {
      final trip = _waitingTrip ?? await _currentTrip();
      if (trip == null || !mounted) return;
      final confirmed = await confirmAction(
        context,
        icon: Icons.flag_rounded,
        title: 'Complete the whole Trip?',
        message:
            '${_waitingTrip == null ? 'Recording stops and the' : 'The'} Trip '
            'is marked as finished. You can still continue it later from the '
            'history.',
        action: 'Complete Trip',
      );
      if (!confirmed) return;
      return _run(command: TrackingCommand.complete, () async {
        await (tracking as MultiDayTripController).completeTrip(
          trip.id,
          reason: 'example_trip_completed',
        );
        await _refreshHistory();
      });
    }
    return _run(command: TrackingCommand.complete, () async {
      await tracking!.completeCurrentTrack(reason: 'example_completed');
      await _refreshHistory();
    });
  }

  /// The open Trip to continue or complete; null while a route is open.
  Trip? get _waitingTrip => _session?.currentTrack == null ? _openTrip : null;

  Future<void> _resolveOwnerConflict() async {
    final token = _session?.blockerRecoveryToken;
    if (token == null) return;
    final confirmed = await confirmAction(
      context,
      icon: Icons.manage_accounts_outlined,
      title: 'Pause another owner’s route?',
      message:
          'A route started for a different account is still recording on this '
          'phone. It is paused and kept; no recorded points are deleted.',
      action: 'Pause route',
    );
    if (!confirmed) return;
    await _run(() async {
      await _tracking!.resolveOwnerConflict(
        OwnerConflictResolutionRequest(
          conflictToken: token,
          operationId: DateTime.now().microsecondsSinceEpoch.toString(),
          confirmed: true,
        ),
      );
      await _refreshHistory();
    });
  }

  Future<void> _exportTrack(String trackId, TrackExportFormat format) async {
    final index = _tracks.indexWhere((track) => track.id == trackId);
    final routeName = index < 0 ? trackId : _tracks[index].routeId ?? trackId;
    final name = await showDialog<String>(
      context: context,
      builder: (_) =>
          ExportNameDialog(format: format, initialFileName: routeName),
    );
    if (name == null) return;
    await _run(() async {
      final result = await _tracking!.exportTrack(
        trackId: trackId,
        format: format,
        fileName: name,
      );
      _showExported('${result.pointCount} points', <String>[result.path]);
    });
  }

  Future<void> _deleteTrack(Track track) async {
    final confirmed = await confirmAction(
      context,
      icon: Icons.delete_forever_outlined,
      title: 'Delete recorded route?',
      message:
          '"${track.routeId ?? 'This route'}" is removed from this phone for '
          'good. Exported files stay.',
      action: 'Delete',
      destructive: true,
    );
    if (!confirmed) return;
    await _run(() async {
      await _tracking!.deleteTrack(track.id);
      await _refreshHistory();
    });
  }

  Future<void> _exportTrip(String tripId, TrackExportFormat format) async {
    final index = _trips.indexWhere((item) => item.trip.id == tripId);
    final routeName = index < 0 ? tripId : _trips[index].trip.routeId ?? tripId;
    final completed =
        index < 0 || _trips[index].trip.status == TripStatus.completed;
    final name = await showDialog<String>(
      context: context,
      builder: (_) =>
          ExportNameDialog(format: format, initialFileName: routeName),
    );
    if (name == null) return;
    await _run(() async {
      final tracking = _tracking! as MultiDayTripController;
      final result = await tracking.exportTrip(
        tripId: tripId,
        format: format,
        fileName: name,
        // A Trip between two days exports the days so far.
        options: TrackExportOptions(allowIncompleteTrackSnapshot: !completed),
      );
      _showExported('${result.pointCount} Trip points', <String>[result.path]);
    });
  }

  /// GeoJSON with every point, including rejected ones, and per-fix
  /// diagnostics: accuracy, Doppler speed, native profile and activity age.
  Future<void> _exportTripDiagnostics(String tripId) async {
    final name = await showDialog<String>(
      context: context,
      builder: (_) => ExportNameDialog(
        format: TrackExportFormat.geoJson,
        initialFileName:
            'diagnostics_${DateTime.now().toUtc().millisecondsSinceEpoch}',
      ),
    );
    if (name == null) return;
    await _run(() async {
      final tracking = _tracking! as MultiDayTripController;
      final result = await tracking.exportTrip(
        tripId: tripId,
        format: TrackExportFormat.geoJson,
        fileName: name,
        options: const TrackExportOptions(
          allowIncompleteTrackSnapshot: true,
          includeGeoJsonPointFeatures: true,
          includeRejectedPoints: true,
          includeDiagnosticProperties: true,
        ),
      );
      _showExported('${result.pointCount} diagnostic points', <String>[
        result.path,
      ]);
    });
  }

  /// GPX of the cleaned route view, one file per recorded day. Combined Trip
  /// export takes raw geometry only, so each day exports its own cleaned
  /// view.
  Future<void> _exportTripCleaned(Trip trip) async {
    final tracking = _tracking;
    if (tracking == null || tracking is! TrackingSummaryController) return;
    final summaries = tracking as TrackingSummaryController;
    final name = await showDialog<String>(
      context: context,
      builder: (_) => ExportNameDialog(
        format: TrackExportFormat.gpx,
        initialFileName:
            'cleaned_${DateTime.now().toUtc().millisecondsSinceEpoch}',
      ),
    );
    if (name == null) return;
    await _run(() async {
      final tripTracking = tracking as MultiDayTripController;
      final bundle = await tripTracking.loadTripBundle(trip.id);
      final exported = <String>[];
      var points = 0;
      for (final leg in bundle.legs) {
        final run = await summaries.currentCleanedGeometry(leg.trackId);
        final result = await tracking.exportTrack(
          trackId: leg.trackId,
          format: TrackExportFormat.gpx,
          fileName: bundle.legs.length == 1
              ? name
              : '${name}_day_${leg.legNumber}',
          options: TrackExportOptions(
            geometry: TrackGeometrySelection.derived(run.id),
          ),
        );
        points += result.pointCount;
        exported.add(result.path);
      }
      _showExported('$points cleaned points', exported);
    });
  }

  Future<void> _continueTrip(Trip trip) async {
    final completed = trip.status == TripStatus.completed;
    final day = trip.legCount + 1;
    if (completed &&
        !await confirmAction(
          context,
          icon: Icons.add_road_rounded,
          title: 'Continue completed Trip?',
          message:
              'Day $day is added to this Trip and recording starts. The days '
              'so far do not change.',
          action: 'Continue Trip',
        )) {
      return;
    }
    await _run(command: TrackingCommand.start, () async {
      if (!await _ensureReady()) return;
      await (_tracking! as MultiDayTripController).continueTrip(
        trip.id,
        config: _captureChanged || FieldTest.isOn ? _captureConfig() : null,
        confirmCompletedTripContinuation: completed,
      );
      _captureChanged = false;
      await _refreshHistory();
    });
  }

  Future<void> _deleteTrip(Trip trip) async {
    final confirmed = await confirmAction(
      context,
      icon: Icons.delete_forever_outlined,
      title: 'Delete the whole Trip?',
      message:
          '"${trip.routeId ?? 'This Trip'}" with '
          '${trip.legCount == 1 ? 'its day' : 'all ${trip.legCount} days'} is '
          'removed from this phone for good. Exported files stay.',
      action: 'Delete Trip',
      destructive: true,
    );
    if (!confirmed) return;
    await _run(() async {
      await (_tracking! as MultiDayTripController).deleteTrip(trip.id);
      await _refreshHistory();
    });
  }

  Future<void> _checkSetup() async {
    TrackingDoctorReport? report;
    await _run(() async {
      final tracking = _tracking;
      if (tracking is! TrackingDiagnosticsController) return;
      report = await (tracking as TrackingDiagnosticsController)
          .runSetupDoctor();
    });
    if (report == null || !mounted) return;
    final action = await showDialog<SetupCheckAction>(
      context: context,
      builder: (_) => SetupCheckDialog(report: report!),
    );
    switch (action) {
      case SetupCheckAction.setUp:
        await _setUp();
      case SetupCheckAction.batterySettings:
        await _openBatteryOptimizationSettings();
      case null:
    }
  }

  /// How many finished Trips or routes the next Start would delete with
  /// [TrackRecordRetentionPolicy.keepLatestOnly]; null when unknown.
  Future<int?> _finishedCount() async {
    final tracking = _tracking;
    if (tracking == null) return null;
    int? count;
    await _run(() async {
      var found = 0;
      String? cursor;
      do {
        if (tracking is MultiDayTripController) {
          final page = await (tracking as MultiDayTripController).listTripPage(
            TripQuery(
              owner: _owner,
              limit: 100,
              cursor: cursor,
              statuses: const <TripStatus>{
                TripStatus.completed,
                TripStatus.failed,
              },
            ),
          );
          found += page.items.length;
          cursor = page.nextCursor;
        } else {
          final page = await tracking.listTrackPage(
            TrackQuery(
              limit: 100,
              cursor: cursor,
              statuses: const <TrackStatus>{
                TrackStatus.completed,
                TrackStatus.failed,
              },
            ),
          );
          found += page.items.length;
          cursor = page.nextCursor;
        }
      } while (cursor != null);
      count = found;
    });
    return count;
  }

  Future<void> _changeRetention(TrackRecordRetentionPolicy value) async {
    if (value == _retention || _session?.currentTrack != null) return;
    if (value == TrackRecordRetentionPolicy.keepLatestOnly) {
      final finished = await _finishedCount();
      if (!mounted || finished == null) return;
      final confirmed = await confirmAction(
        context,
        icon: Icons.auto_delete_outlined,
        title: 'Keep only the latest route?',
        message: switch (finished) {
          0 =>
            'From now on, each new route deletes the finished ones on this '
                'phone for good.',
          1 =>
            'The next time you start, your finished route is deleted from '
                'this phone for good. Export it first to keep it.',
          _ =>
            'The next time you start, all $finished finished routes are '
                'deleted from this phone for good. Export the ones you want '
                'to keep first.',
        },
        action: 'Keep only the latest',
        destructive: true,
      );
      if (!confirmed || !mounted) return;
    }
    setState(() {
      _retention = value;
      _busy = true;
    });
    await _openController();
  }

  Future<void> _changeAccuracy(TrackingAccuracy value) async {
    if (value == _accuracy) return;
    setState(() {
      _accuracy = value;
      _captureChanged = true;
    });
    if (value != TrackingAccuracy.precised || !mounted) return;

    final openSettings = await confirmAction(
      context,
      icon: Icons.battery_alert_outlined,
      title: 'Precised tracking uses more battery',
      message:
          'For the densest Android location updates, exclude this app from '
          'battery optimization and choose Unrestricted or No restrictions if '
          'your phone offers it. The names differ by manufacturer. This is '
          'optional and uses more battery.',
      action: 'Open battery settings',
      cancel: 'Not now',
    );
    if (openSettings && mounted) await _openBatteryOptimizationSettings();
  }

  Future<void> _openBatteryOptimizationSettings() => _run(() async {
    final result = await _tracking!.openSettings(
      TrackingSettingsDestination.batteryOptimization,
    );
    _showMessage(
      result.opened
          ? 'In Android battery settings, allow this app to ignore battery '
                'optimization or select Unrestricted/No restrictions.'
          : result.supported
          ? 'Battery optimization settings could not be opened.'
          : 'Battery optimization settings are not available on this platform.',
    );
  });

  @override
  void dispose() {
    unawaited(_cancelSubscriptions());
    _history.dispose();
    final tracking = _tracking;
    if (tracking != null) unawaited(tracking.dispose().catchError((_) {}));
    super.dispose();
  }

  Future<void> _openHistory() => Navigator.push<void>(
    context,
    MaterialPageRoute<void>(
      builder: (_) => RecordedHistoryPage(
        history: _history,
        onRefresh: _reloadHistory,
        listBuilder: _historyList,
      ),
    ),
  );

  Future<void> _openTrackMap(Track track) => Navigator.push<void>(
    context,
    MaterialPageRoute<void>(
      builder: (_) => TrackMapPage(
        tracking: _tracking!,
        track: track,
        showDiagnostics: _recordsDiagnostics,
      ),
    ),
  );

  Future<void> _openTripMap(Trip trip) => Navigator.push<void>(
    context,
    MaterialPageRoute<void>(
      builder: (_) => TripMapPage(
        tracking: _tracking! as MultiDayTripController,
        trip: trip,
        showDiagnostics: _recordsDiagnostics,
      ),
    ),
  );

  /// The history page's list, from the home page's current [history].
  Widget _historyList(BuildContext context, RecordedHistory history) {
    final busy = history.busy;
    final tracking = _tracking;
    if (history.tripMode) {
      return RecordedTripsSection(
        trips: history.trips,
        hasMore: history.hasMore,
        showDiagnostics: _recordsDiagnostics,
        openTrackId: _session?.currentTrack?.id,
        onLoadMore: busy || history.loadingMore ? null : _loadMore,
        onViewMap: busy ? null : _openTripMap,
        onContinue: busy ? null : _continueTrip,
        onExport: busy ? null : _exportTrip,
        onExportDiagnostics: busy || !_recordsDiagnostics
            ? null
            : _exportTripDiagnostics,
        onExportCleaned: busy || tracking is! TrackingSummaryController
            ? null
            : _exportTripCleaned,
        onDelete: busy ? null : _deleteTrip,
      );
    }
    return RecordedTracksSection(
      tracks: history.tracks,
      totals: history.totals,
      hasMore: history.hasMore,
      showDiagnostics: _recordsDiagnostics,
      onLoadMore: busy || history.loadingMore ? null : _loadMore,
      onViewMap: busy || tracking == null ? null : _openTrackMap,
      onExport: busy ? null : _exportTrack,
      onDelete: busy ? null : _deleteTrack,
    );
  }

  @override
  Widget build(BuildContext context) {
    final tracking = _tracking;
    final tripMode = tracking is MultiDayTripController;
    final canConfigure = !_busy && _session?.currentTrack == null;
    final hasOwnerConflict = _session?.blockerCode == 'owner_scope_conflict';
    final settingsEnabled = !_busy && tracking != null;
    final needsSetup = _session?.allowedActions.needsSetup == true;
    final setupStep = needsSetup ? SetupStep.of(_session!.readiness) : null;
    final waitingTrip = tripMode ? _waitingTrip : null;
    final actions =
        _actionsBefore ?? _LifecycleActions.of(_session, waitingTrip);
    return Scaffold(
      appBar: AppBar(
        title: Text(FieldTest.title),
        actions: <Widget>[
          IconButton(
            tooltip: 'Check setup',
            onPressed: settingsEnabled ? _checkSetup : null,
            icon: const Icon(Icons.health_and_safety_outlined),
          ),
          PopupMenuButton<TrackingSettingsDestination>(
            tooltip: 'Settings',
            enabled: settingsEnabled,
            onSelected: (destination) =>
                destination == TrackingSettingsDestination.batteryOptimization
                ? _openBatteryOptimizationSettings()
                : tracking!.openSettings(destination),
            itemBuilder: (_) => <PopupMenuEntry<TrackingSettingsDestination>>[
              const PopupMenuItem(
                value: TrackingSettingsDestination.application,
                child: ListTile(
                  leading: Icon(Icons.settings_outlined),
                  title: Text('App settings'),
                ),
              ),
              if (Theme.of(context).platform == TargetPlatform.android)
                const PopupMenuItem(
                  value: TrackingSettingsDestination.batteryOptimization,
                  child: ListTile(
                    leading: Icon(Icons.battery_saver_outlined),
                    title: Text('Battery settings'),
                  ),
                ),
            ],
          ),
          const SizedBox(width: 4),
        ],
        bottom: PreferredSize(
          preferredSize: const Size.fromHeight(2),
          child: _busy
              ? const LinearProgressIndicator(minHeight: 2)
              : const SizedBox(height: 2),
        ),
      ),
      // Everything fits on one screen; it scrolls only when it cannot, on
      // a very small screen or with large text.
      body: _openError != null
          ? _OpenFailed(
              message: friendlyMessage(
                _openError!,
                showCode: _recordsDiagnostics,
              ),
              onRetry: () => unawaited(_openController()),
            )
          : SafeArea(
              child: Center(
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 900),
                  child: LayoutBuilder(
                    builder: (context, constraints) => SingleChildScrollView(
                      padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
                      child: ConstrainedBox(
                        constraints: BoxConstraints(
                          minHeight: math.max(0, constraints.maxHeight - 24),
                        ),
                        // A min-size column takes at least the screen's height
                        // and spreads its free space between the groups.
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          mainAxisAlignment: MainAxisAlignment.spaceBetween,
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: <Widget>[
                            Column(
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              children: <Widget>[
                                if (setupStep != null) ...<Widget>[
                                  SetupCard(
                                    step: setupStep,
                                    onAction: _busy ? null : _setUp,
                                  ),
                                  const SizedBox(height: 8),
                                ],
                                if (waitingTrip != null) ...<Widget>[
                                  OpenTripCard(
                                    trip: waitingTrip,
                                    onStartNewTrip: !_busy && actions.start
                                        ? _start
                                        : null,
                                  ),
                                  const SizedBox(height: 8),
                                ],
                                TrackingStatusCard(
                                  session: _session,
                                  onOpenSettings: _busy
                                      ? null
                                      : _openNeededSettings,
                                  showDiagnostics: _recordsDiagnostics,
                                ),
                                if (hasOwnerConflict) ...<Widget>[
                                  const SizedBox(height: 8),
                                  OwnerConflictCard(
                                    onResolve: _busy
                                        ? null
                                        : _resolveOwnerConflict,
                                  ),
                                ],
                                const SizedBox(height: 24),
                                TrackingConfigurationControls(
                                  retention: _retention,
                                  accuracy: _accuracy,
                                  captureIntent: _captureIntent,
                                  routePresentation: _routePresentation,
                                  motionFusionMode: _motionFusionMode,
                                  enabled: canConfigure,
                                  onRetentionChanged: _changeRetention,
                                  onAccuracyChanged: _changeAccuracy,
                                  onCaptureIntentChanged: (value) =>
                                      setState(() {
                                        _captureIntent = value;
                                        _captureChanged = true;
                                      }),
                                  onRoutePresentationChanged: (value) =>
                                      setState(
                                        () => _routePresentation = value,
                                      ),
                                  onMotionFusionModeChanged: (value) =>
                                      setState(() {
                                        _motionFusionMode = value;
                                        _captureChanged = true;
                                      }),
                                ),
                                const SizedBox(height: 24),
                              ],
                            ),
                            RecordedHistoryTile(
                              history: _history.value,
                              onTap: tracking == null ? null : _openHistory,
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
      bottomNavigationBar: SafeArea(
        top: false,
        child: Center(
          heightFactor: 1,
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 900),
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 4, 16, 12),
              child: TrackingActionPanel(
                canStart: actions.start,
                canPause: actions.pause,
                canResume: actions.resume,
                canComplete: actions.complete,
                canEndDay: actions.endDay,
                tripMode: tripMode,
                enabled: !_busy,
                running: _running,
                nextDay: actions.nextDay,
                onStartNextDay: () => _continueTrip(waitingTrip!),
                onStart: _start,
                onPause: _pause,
                onResume: _resume,
                onComplete: _complete,
                onEndDay: _endDay,
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// The lifecycle buttons a session offers.
@immutable
final class _LifecycleActions {
  const _LifecycleActions({
    required this.start,
    required this.pause,
    required this.resume,
    required this.complete,
    required this.endDay,
    required this.nextDay,
  });

  /// Those of [session]; [waitingTrip] is the Trip whose next day can start.
  factory _LifecycleActions.of(
    TrackingSessionSnapshot? session,
    Trip? waitingTrip,
  ) {
    final allowed = session?.allowedActions;
    final track = session?.currentTrack;
    final needsSetup = allowed?.needsSetup == true;
    return _LifecycleActions(
      start: allowed?.canStartNew == true || (needsSetup && track == null),
      pause: allowed?.canPause == true,
      // Resume asks for what is missing before it resumes.
      resume: allowed?.canResume == true || (needsSetup && track != null),
      complete: allowed?.canComplete == true || waitingTrip != null,
      // A paused or interrupted day can end without going on first.
      endDay: allowed?.canComplete == true,
      nextDay: waitingTrip == null ? null : waitingTrip.legCount + 1,
    );
  }

  final bool start;
  final bool pause;
  final bool resume;
  final bool complete;
  final bool endDay;

  /// The day Start would begin of an open Trip.
  final int? nextDay;
}

/// The home page when the route database or the phone's recorder could not
/// be opened.
class _OpenFailed extends StatelessWidget {
  const _OpenFailed({required this.message, required this.onRetry});

  final String message;
  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(24),
        child: Column(
          children: <Widget>[
            Icon(Icons.error_outline, size: 40, color: theme.colorScheme.error),
            const SizedBox(height: 12),
            Text(
              'The app could not get ready',
              style: theme.textTheme.titleMedium,
            ),
            const SizedBox(height: 6),
            Text(message, textAlign: TextAlign.center),
            const SizedBox(height: 16),
            FilledButton.tonal(onPressed: onRetry, child: const Text('Retry')),
          ],
        ),
      ),
    );
  }
}
