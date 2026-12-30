import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_background_location_tracker/flutter_background_location_tracker.dart';
import 'package:flutter_background_location_tracker/flutter_background_location_tracker_testing.dart';
import 'package:flutter_background_location_tracker_example/history_page.dart';
import 'package:flutter_background_location_tracker_example/main.dart';
import 'package:flutter_background_location_tracker_example/messages.dart';
import 'package:flutter_background_location_tracker_example/recorded_trips_section.dart';
import 'package:flutter_background_location_tracker_example/recording_line.dart';
import 'package:flutter_background_location_tracker_example/route_totals.dart';
import 'package:flutter_background_location_tracker_example/setup_card.dart';
import 'package:flutter_background_location_tracker_example/tracking_dialogs.dart';
import 'package:flutter_background_location_tracker_example/ui_kit.dart';
import 'package:flutter_test/flutter_test.dart';

import 'roboto.dart';

const _owner = TrackingOwner(
  userId: 'example-user',
  organizationId: 'example-organization',
);

/// Readiness that lacks what [action] asks for; ready when null.
TrackingReadiness _needs(TrackingReadinessAction? action, [String? code]) =>
    TrackingReadiness(
      revision: 1,
      permissions: TrackingPermissionFixtures.notDetermined,
      capabilities: FakeTrackerAdapter.fullySupportedCapabilityReport,
      issues: <TrackingReadinessIssue>[
        if (action != null)
          TrackingReadinessIssue(
            code: code ?? action.name,
            action: action,
            blocking: true,
          ),
      ],
      nextAction: action ?? TrackingReadinessAction.none,
    );

/// A phone the app was just installed on; the user agrees to everything.
FakeTrackingTripController _freshInstall() =>
    FakeTrackingTripController(
        owner: _owner,
        readiness: _needs(TrackingReadinessAction.requestForegroundLocation),
      )
      ..onSetupStep = (step) => switch (step) {
        TrackingReadinessAction.requestForegroundLocation => _needs(
          TrackingReadinessAction.explainBackgroundLocation,
        ),
        TrackingReadinessAction.explainBackgroundLocation => _needs(
          TrackingReadinessAction.requestBackgroundLocation,
        ),
        TrackingReadinessAction.requestBackgroundLocation => _needs(
          TrackingReadinessAction.requestNotification,
        ),
        _ => _needs(null),
      };

void main() {
  setUpAll(loadRoboto);

  Future<void> pumpHome(
    WidgetTester tester,
    FakeTrackingController controller, {
    Size size = const Size(390, 844),
    double textScale = 1,
  }) async {
    tester.view
      ..physicalSize = size * 3
      ..devicePixelRatio = 3;
    tester.platformDispatcher.textScaleFactorTestValue = textScale;
    addTearDown(tester.view.reset);
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    await tester.pumpWidget(
      TrackingExampleApp(controllerFactory: (_, _) async => controller),
    );
    await tester.pumpAndSettle();
  }

  /// A dialog over a running command: the progress bar never settles.
  Future<void> pumpDialog(WidgetTester tester) async {
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
  }

  int called(FakeTrackingController controller, String method) =>
      controller.calls.where((call) => call.method == method).length;

  Future<void> tapAction(WidgetTester tester, String label) async {
    // A dialog's button may repeat the label below it.
    await tester.tap(find.text(label).last);
    await pumpDialog(tester);
  }

  group('setup', () {
    testWidgets('one tap on Start leads from a fresh install to recording', (
      tester,
    ) async {
      final controller = _freshInstall();
      await pumpHome(tester, controller);
      expect(find.byType(SetupCard), findsOneWidget);
      expect(find.text('Allow location'), findsOneWidget);
      expect(called(controller, 'requestNextPermission'), 0);

      await tapAction(tester, 'Start');
      // Said once, before the first question about the location.
      expect(find.text('Your location'), findsOneWidget);
      expect(called(controller, 'requestNextPermission'), 0);
      await tapAction(tester, 'Continue');

      // Every permission was asked once; the route still needs its name.
      expect(called(controller, 'requestNextPermission'), 3);
      await tester.enterText(find.byType(TextField), 'Morning walk');
      await tester.pump();
      await tester.tap(find.widgetWithText(FilledButton, 'Start').last);
      await tester.pumpAndSettle();

      expect(controller.currentStatus.lifecycle, TrackerLifecycle.tracking);
      expect(find.byType(SetupCard), findsNothing);
      expect(find.text('Pause'), findsOneWidget);
      expect(find.text('Searching for GPS…'), findsOneWidget);
    });

    testWidgets('the card alone sets the phone up', (tester) async {
      final controller = _freshInstall();
      await pumpHome(tester, controller);

      await tapAction(tester, 'Allow');
      await tapAction(tester, 'Continue');
      await tester.pumpAndSettle();

      expect(find.byType(SetupCard), findsNothing);
      expect(controller.currentSession.allowedActions.canStartNew, isTrue);
      expect(controller.currentStatus.lifecycle, TrackerLifecycle.idle);
    });

    testWidgets('a declined explanation asks for nothing more', (tester) async {
      final controller = _freshInstall();
      await pumpHome(tester, controller);

      await tapAction(tester, 'Start');
      await tapAction(tester, 'Not now');
      await tester.pumpAndSettle();

      expect(called(controller, 'requestNextPermission'), 0);
      expect(find.text('Allow location'), findsOneWidget);
    }, variant: TargetPlatformVariant.only(TargetPlatform.android));

    testWidgets('on iPhone the explanation only leads on, as Apple asks', (
      tester,
    ) async {
      await pumpHome(tester, _freshInstall());
      await tapAction(tester, 'Start');
      final dialog = find.byType(AlertDialog);
      expect(
        find.descendant(of: dialog, matching: find.byType(TextButton)),
        findsNothing,
      );
      expect(
        find.descendant(of: dialog, matching: find.text('Continue')),
        findsOneWidget,
      );
      expect(find.textContaining('closed or not in use'), findsOneWidget);
      // Neither a tap beside it nor the back gesture leaves it.
      await tester.tapAt(const Offset(5, 5));
      await tester.binding.handlePopRoute();
      await pumpDialog(tester);
      expect(dialog, findsOneWidget);
    }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

    testWidgets('a blocked permission leads to the settings', (tester) async {
      final controller = FakeTrackingTripController(
        owner: _owner,
        readiness: _needs(
          TrackingReadinessAction.openAppSettings,
          'location_permission_requires_settings',
        ),
      );
      await pumpHome(tester, controller);
      expect(find.text('Location is blocked for this app'), findsOneWidget);

      await tapAction(tester, 'Start');
      expect(called(controller, 'openSettings'), 0, reason: 'it asks first');
      await tapAction(tester, 'Open settings');
      await tester.pumpAndSettle();
      expect(called(controller, 'openSettings'), 1);
    });

    testWidgets('an interrupted route asks for what is missing, then resumes', (
      tester,
    ) async {
      final controller =
          FakeTrackingTripController(
              owner: _owner,
              readiness: _needs(
                TrackingReadinessAction.requestBackgroundLocation,
              ),
            )
            ..onSetupStep = ((_) => _needs(null))
            ..seedInterruptedTrack(routeId: 'restored_route');
      await pumpHome(tester, controller);
      expect(find.byType(SetupCard), findsOneWidget);
      expect(
        find.textContaining('Recording stopped because something is missing'),
        findsOneWidget,
      );

      await tester.tap(find.text('Resume'));
      await tester.pumpAndSettle();
      expect(controller.currentStatus.lifecycle, TrackerLifecycle.tracking);
    });

    testWidgets('a failed open explains itself and retries', (tester) async {
      var opens = 0;
      await tester.pumpWidget(
        TrackingExampleApp(
          controllerFactory: (_, _) async {
            opens += 1;
            if (opens == 1) {
              throw const TrackingStorageException(
                code: 'native_journal_unavailable',
                message: 'raw text',
              );
            }
            return FakeTrackingTripController(owner: _owner);
          },
        ),
      );
      await tester.pumpAndSettle();
      expect(find.textContaining('Free some space'), findsOneWidget);
      expect(find.textContaining('raw text'), findsNothing);

      await tester.tap(find.text('Retry'));
      await tester.pumpAndSettle();
      expect(find.widgetWithText(FilledButton, 'Start'), findsOneWidget);
    });
  });

  group('setup check', () {
    Future<void> show(
      WidgetTester tester,
      TrackingDoctorFindingSeverity severity,
    ) => tester.pumpWidget(
      MaterialApp(
        home: SetupCheckDialog(
          report: TrackingDoctorReport(
            observedAt: DateTime.utc(2026),
            findings: <TrackingDoctorFinding>[
              const TrackingDoctorFinding(
                code: 'always_location_permission',
                severity: TrackingDoctorFindingSeverity.error,
                applicable: true,
                passed: true,
              ),
              TrackingDoctorFinding(
                code: 'notification_permission',
                severity: severity,
                applicable: true,
                passed: false,
              ),
            ],
          ),
        ),
      ),
    );

    testWidgets('names missing notifications and leads to them', (
      tester,
    ) async {
      await show(tester, TrackingDoctorFindingSeverity.error);
      expect(find.text('Notifications are on'), findsOneWidget);
      expect(find.text('Set up'), findsOneWidget);
    });

    testWidgets('has nothing to set up for a mere hint', (tester) async {
      await show(tester, TrackingDoctorFindingSeverity.warning);
      expect(find.text('Notifications are on'), findsOneWidget);
      expect(find.text('Set up'), findsNothing);
    });
  });

  group('multi-day Trip', () {
    /// Presses Finish… and picks [what].
    Future<void> finish(WidgetTester tester, String what) async {
      await tapAction(tester, 'Finish…');
      await tester.tap(find.text(what).last);
      await tester.pumpAndSettle();
    }

    Future<FakeTrackingTripController> recording(WidgetTester tester) async {
      final controller = FakeTrackingTripController(owner: _owner);
      await controller.startTrip(const TripStartRequest(routeId: 'valley'));
      await pumpHome(tester, controller);
      return controller;
    }

    testWidgets('Finish asks for the day or the Trip, then offers the next', (
      tester,
    ) async {
      final controller = await recording(tester);
      expect(find.text('Day 1'), findsOneWidget);

      await tapAction(tester, 'Finish…');
      expect(find.text('What do you want to finish?'), findsOneWidget);
      await tapAction(tester, 'Not yet');
      await tester.pumpAndSettle();
      expect(controller.currentStatus.lifecycle, TrackerLifecycle.tracking);

      await finish(tester, 'Day 1');
      expect(find.text('Day 1 has ended'), findsOneWidget);
      expect(find.text('Finish'), findsOneWidget);
      expect(find.widgetWithText(FilledButton, 'Start'), findsNothing);

      await tester.tap(find.text('Start day 2'));
      await tester.pumpAndSettle();
      expect(controller.currentStatus.lifecycle, TrackerLifecycle.tracking);
      expect(find.text('Day 2'), findsOneWidget);
      final trips = await controller.listTripPage(
        const TripQuery(owner: _owner),
      );
      expect(trips.items.single.legCount, 2);
    });

    testWidgets('Finish ends the whole Trip with its open day', (tester) async {
      final controller = await recording(tester);
      await finish(tester, 'The whole Trip');
      final trips = await controller.listTripPage(
        const TripQuery(owner: _owner),
      );
      expect(trips.items.single.status, TripStatus.completed);
      expect(find.text('Ready to record'), findsOneWidget);
    });

    testWidgets('the package names the button of the notification', (
      tester,
    ) async {
      final controller = _freshInstall()..setReadiness(_needs(null));
      await pumpHome(tester, controller);
      await tapAction(tester, 'Start');
      await tester.enterText(find.byType(TextField), 'valley');
      await tester.pump();
      await tester.tap(find.widgetWithText(FilledButton, 'Start').last);
      await tester.pumpAndSettle();
      // "End day" during a Trip, "Finish" otherwise: the app names nothing.
      expect(
        controller
            .currentSession
            .currentTrack!
            .config
            .androidNotificationStopLabel,
        isNull,
      );
    });

    testWidgets('the next day records with the intent the page shows', (
      tester,
    ) async {
      final controller = await recording(tester);
      await controller.endCurrentDay();
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.text('Adaptive'));
      await tester.tap(find.text('Adaptive'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Walking').last);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Start day 2'));
      await tester.pumpAndSettle();
      expect(
        controller.currentSession.currentTrack!.config.captureIntent,
        RouteCaptureIntent.walking,
      );
    });

    testWidgets('an ended day can complete the Trip without a new day', (
      tester,
    ) async {
      final controller = await recording(tester);
      await controller.endCurrentDay();
      await tester.pumpAndSettle();

      await tapAction(tester, 'Finish');
      await tester.tap(find.widgetWithText(FilledButton, 'Finish Trip'));
      await tester.pumpAndSettle();
      final trips = await controller.listTripPage(
        const TripQuery(owner: _owner),
      );
      expect(trips.items.single.status, TripStatus.completed);
      expect(trips.items.single.legCount, 1);
      expect(find.text('Day 1 has ended'), findsNothing);
      expect(find.widgetWithText(FilledButton, 'Start'), findsOneWidget);
    });

    testWidgets('a paused day can end without going on first', (tester) async {
      final controller = await recording(tester);
      await tester.tap(find.text('Pause'));
      await tester.pumpAndSettle();

      expect(find.text('Resume'), findsOneWidget);
      expect(
        find.text('Paused. Nothing is recorded until you resume.'),
        findsOneWidget,
      );
      await tapAction(tester, 'Finish…');
      expect(find.textContaining('Recording stops'), findsNothing);
      await tester.tap(find.text('Day 1').last);
      await tester.pumpAndSettle();
      expect(find.text('Day 1 has ended'), findsOneWidget);
      expect(called(controller, 'resumeCurrentTrack'), 0);
    });

    testWidgets('an interrupted day can end too', (tester) async {
      final controller = FakeTrackingTripController(owner: _owner)
        ..seedInterruptedTrack(routeId: 'restored_route');
      await pumpHome(tester, controller);
      expect(find.text('Resume'), findsOneWidget);
      await finish(tester, 'Day 1');
      expect(find.text('Day 1 has ended'), findsOneWidget);
    });

    testWidgets('the next day records as the Trip did, unless it is changed', (
      tester,
    ) async {
      final controller = FakeTrackingTripController(owner: _owner);
      await controller.startTrip(
        const TripStartRequest(
          routeId: 'valley',
          config: TrackingConfig(accuracy: TrackingAccuracy.precised),
        ),
      );
      await controller.endCurrentDay();
      // The app was closed over night.
      await pumpHome(tester, controller);
      Future<TrackingConfig> dayConfig() async =>
          (await controller.listTrackPage(TrackQuery())).items
              .firstWhere(
                (track) =>
                    track.id == controller.currentSession.currentTrack!.id,
              )
              .config;
      expect(find.text('Precised'), findsOneWidget);
      await tester.tap(find.text('Start day 2'));
      await tester.pumpAndSettle();
      expect((await dayConfig()).accuracy, TrackingAccuracy.precised);

      await finish(tester, 'Day 2');
      await tester.ensureVisible(find.text('Precised'));
      await tester.tap(find.text('Precised'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Medium').last);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Start day 3'));
      await tester.pumpAndSettle();
      expect((await dayConfig()).accuracy, TrackingAccuracy.medium);
    });

    testWidgets('the buttons stay in place while a command runs', (
      tester,
    ) async {
      final controller =
          FakeTrackingTripController(
              owner: _owner,
              readiness: _needs(
                TrackingReadinessAction.explainBackgroundLocation,
              ),
            )
            ..seedInterruptedTrack(routeId: 'restored_route')
            ..onSetupStep = (_) => _needs(null);
      await pumpHome(tester, controller);
      // The explanation is open: Resume waits for the answer.
      await tapAction(tester, 'Resume');
      expect(find.text('Your location'), findsOneWidget);
      ButtonStyleButton button(String label) => tester.widget(
        find.ancestor(
          of: find.text(label),
          matching: find.bySubtype<ButtonStyleButton>(),
        ),
      );
      expect(button('Resuming…').onPressed, isNull);
      expect(button('Finish…').onPressed, isNull);
      expect(find.text('Start'), findsNothing);

      await tapAction(tester, 'Continue');
      await tester.pumpAndSettle();
      expect(controller.currentStatus.lifecycle, TrackerLifecycle.tracking);
      expect(button('Pause').onPressed, isNotNull);
      expect(find.text('Resuming…'), findsNothing);
    });

    testWidgets('between days the list exports but does not delete', (
      tester,
    ) async {
      final controller = await recording(tester);
      await controller.endCurrentDay();
      final trip = (await controller.listTripPage(
        const TripQuery(owner: _owner),
      )).items.single;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: RecordedTripsSection(
              trips: <RecordedTripSummary>[RecordedTripSummary(trip: trip)],
              hasMore: false,
              onLoadMore: null,
              onViewMap: (_) async {},
              onContinue: (_) async {},
              onExport: (_, _) async {},
              onDelete: (_) async {},
            ),
          ),
        ),
      );
      expect(find.text('Day 1 ended'), findsOneWidget);
      await tester.tap(find.byTooltip('Trip actions'));
      await tester.pumpAndSettle();
      bool enabled(String label) => tester
          .widget<PopupMenuItem<RecordedTripAction>>(
            find.ancestor(
              of: find.text(label),
              matching: find.byType(PopupMenuItem<RecordedTripAction>),
            ),
          )
          .enabled;
      expect(enabled('Start day 2'), isTrue);
      expect(enabled('Export GPX'), isTrue);
      expect(enabled('Delete Trip'), isFalse);
    });
  });

  testWidgets('Latest only says how many routes it deletes', (tester) async {
    final controller = FakeTrackingTripController(owner: _owner);
    for (var trip = 0; trip < 3; trip += 1) {
      final started = await controller.startTrip(
        TripStartRequest(routeId: 'trip $trip'),
      );
      await controller.completeTrip(started.trip.id);
    }
    var opens = 0;
    tester.view
      ..physicalSize = const Size(390, 844) * 3
      ..devicePixelRatio = 3;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      TrackingExampleApp(
        controllerFactory: (_, _) async {
          opens += 1;
          return controller;
        },
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('More settings'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Finished routes'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Latest only'));
    await tester.pumpAndSettle();
    expect(find.textContaining('all 3 finished routes'), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(opens, 1, reason: 'nothing changed');
  });

  group('recording line', () {
    final now = DateTime.utc(2026, 12, 25, 12);

    /// A recording whose fixes came [fixes] ago, oldest first: good ones,
    /// ones too inaccurate, and ones held at a stop.
    Future<FakeTrackingController> recording(
      List<(Duration, String)> fixes,
    ) async {
      var clock = now;
      final controller = FakeTrackingController(
        owner: _owner,
        clock: () => clock,
      );
      addTearDown(controller.dispose);
      await controller.startNewTrack(
        const TrackStartRequest(owner: _owner, routeId: 'walk'),
      );
      for (final (ago, kind) in fixes) {
        clock = now.subtract(ago);
        controller.emitPoint(
          latitude: 0.5,
          longitude: 0.5,
          accepted: kind == 'good',
          qualityFlags: kind == 'held'
              ? TrackPointQualityFlag.duringStop
              : TrackPointQualityFlag.none,
        );
      }
      clock = now;
      return controller;
    }

    Future<RecordingLineText> lineOf(
      List<(Duration, String)> fixes, [
      void Function(FakeTrackingController controller)? change,
    ]) async {
      final controller = await recording(fixes);
      change?.call(controller);
      return recordingLine(controller.currentSession, now)!;
    }

    const recent = Duration(seconds: 8);

    test('says how old the last good position is', () async {
      final line = await lineOf(<(Duration, String)>[(recent, 'good')]);
      expect(line.text, 'Last position 8 s ago');
      expect(line.needsAttention, isFalse);
    });

    test('never counts a position the route left out as good', () async {
      final short = await lineOf(<(Duration, String)>[
        (const Duration(seconds: 40), 'good'),
        (recent, 'poor'),
      ]);
      expect(short.text, 'Last position 40 s ago');
      final weak = await lineOf(<(Duration, String)>[
        (const Duration(minutes: 3), 'good'),
        (recent, 'poor'),
      ]);
      expect(weak.text, 'Weak GPS · last good position 3 min ago');
      expect(weak.needsAttention, isTrue);
      final first = await lineOf(<(Duration, String)>[(recent, 'poor')]);
      expect(first.text, 'Weak GPS · no good position yet');
    });

    test('warns when positions stop while moving, not at a stop', () async {
      final moving = await lineOf(<(Duration, String)>[
        (const Duration(minutes: 4), 'good'),
      ]);
      expect(moving.text, 'Searching for GPS · last position 4 min ago');
      expect(moving.needsAttention, isTrue);

      final still = await lineOf(<(Duration, String)>[
        (const Duration(minutes: 9), 'good'),
        (const Duration(minutes: 4), 'held'),
      ]);
      expect(still.text, 'Standing still · last position 4 min ago');
      expect(still.needsAttention, isFalse);
    });

    test('says why nothing is recorded, and where to change it', () async {
      for (final (blocker, says, action) in <(String, String, String?)>[
        (
          CaptureBlocker.locationServicesDisabled,
          'location is turned off',
          'Open settings',
        ),
        (
          CaptureBlocker.foregroundLocationRequired,
          'may not use the location',
          'Open settings',
        ),
        (
          CaptureBlocker.preciseLocationRequired,
          'only the approximate location',
          'Open settings',
        ),
        (CaptureBlocker.batterySaverStopsLocation, 'Battery Saver', null),
        ('a_code_of_a_later_version', 'goes on by itself', null),
      ]) {
        final line = await lineOf(<(Duration, String)>[
          (recent, 'good'),
        ], (controller) => controller.setCaptureBlocker(blocker));
        expect(line.text, contains(says));
        expect(line.needsAttention, isTrue);
        expect(line.action, action);
      }
    });

    test('says that a route whose recording failed is kept', () {
      final controller = FakeTrackingController(owner: _owner, clock: () => now)
        ..seedInterruptedTrack(routeId: 'walk');
      addTearDown(controller.dispose);
      final session = controller.currentSession;
      RecordingLineText? failed(Track? track) => recordingLine(
        TrackingSessionSnapshot(
          revision: 1,
          observedAt: now,
          status: TrackerStatus(
            lifecycle: TrackerLifecycle.failed,
            trackId: track?.id,
          ),
          currentTrack: track,
          activity: session.activity,
          lastPoint: null,
          readiness: session.readiness,
          allowedActions: session.allowedActions,
        ),
        now,
      );
      final line = failed(session.currentTrack);
      expect(line?.text, contains('The route so far is kept; tap Resume'));
      expect(line?.needsAttention, isTrue);
      expect(failed(null), isNull, reason: 'no route is open');
    });

    test('counts positions recorded while the app was closed', () async {
      final many = await lineOf(<(Duration, String)>[
        (recent, 'good'),
      ], (controller) => controller.setUnsavedFixCount(903));
      expect(
        many.text,
        'Storing 903 positions recorded while the app was closed…',
      );
      expect(many.needsAttention, isFalse);
      final one = await lineOf(<(Duration, String)>[
        (recent, 'good'),
      ], (controller) => controller.setUnsavedFixCount(1));
      expect(one.text, startsWith('Storing 1 position recorded'));
    });

    testWidgets('counts on without a new position', (tester) async {
      final controller = await recording(<(Duration, String)>[
        (recent, 'good'),
      ]);
      var clock = now;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: RecordingLine(
              session: controller.currentSession,
              clock: () => clock,
            ),
          ),
        ),
      );
      expect(find.text('Last position 8 s ago'), findsOneWidget);
      clock = now.add(const Duration(seconds: 3));
      await tester.pump(const Duration(seconds: 1));
      expect(find.text('Last position 11 s ago'), findsOneWidget);
    });
  });

  testWidgets('a waiting recording says so and leads to the setting', (
    tester,
  ) async {
    final controller = FakeTrackingTripController(owner: _owner);
    await controller.startTrip(const TripStartRequest(routeId: 'valley'));
    await pumpHome(tester, controller);
    expect(find.text('Recording'), findsOneWidget);

    controller.setCaptureBlocker(CaptureBlocker.locationServicesDisabled);
    await tester.pumpAndSettle();
    expect(find.text('Not recording'), findsOneWidget);
    expect(find.text('Recording'), findsNothing);
    expect(find.text('Pause'), findsOneWidget, reason: 'the route is open');
    await tester.tap(find.text('Open settings'));
    await tester.pumpAndSettle();
    expect(controller.calls.last.arguments, <String, Object?>{
      'destination': TrackingSettingsDestination.locationServices.name,
    });

    controller.setCaptureBlocker(null);
    await tester.pumpAndSettle();
    expect(find.text('Recording'), findsOneWidget);
    expect(find.text('Open settings'), findsNothing);
  });

  group('an exported file', () {
    /// Exports the Trip on the open history page.
    Future<void> export(WidgetTester tester) async {
      await tester.tap(find.byTooltip('Trip actions'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Export GPX'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Export'));
      await tester.pumpAndSettle();
    }

    Future<void> openHistory(WidgetTester tester) async {
      final controller = FakeTrackingTripController(owner: _owner);
      final started = await controller.startTrip(
        const TripStartRequest(routeId: 'valley'),
      );
      controller.emitPoint(latitude: 0.5, longitude: 0.5);
      await controller.completeTrip(started.trip.id);
      await pumpHome(tester, controller);
      await tester.tap(find.byType(RecordedHistoryTile));
      await tester.pumpAndSettle();
    }

    testWidgets('is in the Files app on iPhone and can be shared', (
      tester,
    ) async {
      final shared = <Object?>[];
      const channel = MethodChannel('tracking_example/share');
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (
        call,
      ) async {
        shared.add(call.arguments);
        return null;
      });
      await openHistory(tester);
      await export(tester);
      expect(
        find.text('Exported 1 Trip points. The file is in the Files app.'),
        findsOneWidget,
      );
      await tester.tap(find.text('Share'));
      await tester.pumpAndSettle();
      expect(
        (shared.single! as List<Object?>).single,
        startsWith('/fake/valley'),
      );

      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (
        call,
      ) async {
        throw PlatformException(code: 'no_screen');
      });
      await export(tester);
      await tester.tap(find.text('Share'));
      await tester.pumpAndSettle();
      expect(find.text('The files could not be shared.'), findsOneWidget);
    }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

    testWidgets('says where it is on Android', (tester) async {
      await openHistory(tester);
      await export(tester);
      expect(find.textContaining('Trip points to /fake/valley'), findsOne);
      expect(find.text('Copy'), findsOneWidget);
      expect(find.text('Share'), findsNothing);
    }, variant: TargetPlatformVariant.only(TargetPlatform.android));
  });

  test('a card says that its numbers are being worked out again', () {
    RouteTotals totals({required bool isPending}) => RouteTotals(
      distanceMeters: 1200,
      displayDistanceMeters: 1200,
      segmentCount: 1,
      moving: const Duration(minutes: 20),
      stopped: Duration.zero,
      stopCount: 0,
      stepCount: 1500,
      qualityEventCount: 0,
      visibleGapCount: 0,
      isPending: isPending,
    );
    expect(
      routeHistoryDetails(totals(isPending: true), showDiagnostics: false),
      <String>['Updating…', '1500 steps'],
    );
    expect(
      routeHistoryDetails(totals(isPending: false), showDiagnostics: false),
      <String>['1500 steps'],
    );
  });

  test('setup names the battery restriction and the precise location', () {
    final restricted = SetupStep.of(
      _needs(TrackingReadinessAction.openAppSettings, 'background_restricted'),
    )!;
    expect(restricted.reason, contains('Restricted'));
    expect(restricted.action, 'Open settings');
    // Android asks "Change to precise location?" in a dialog of its own.
    final precise = SetupStep.of(
      _needs(
        TrackingReadinessAction.requestForegroundLocation,
        'precise_location_required',
      ),
    )!;
    expect(precise.title, 'Allow the precise location');
    expect(precise.action, 'Allow');
  });

  group('accessibility', () {
    for (final (name, build) in <(String, FakeTrackingController Function())>[
      ('a fresh install', _freshInstall),
      ('a ready phone', () => FakeTrackingTripController(owner: _owner)),
      (
        'an interrupted route',
        () =>
            FakeTrackingTripController(owner: _owner)
              ..seedInterruptedTrack(routeId: 'restored_route'),
      ),
    ]) {
      testWidgets('home meets the contrast and tap targets with $name', (
        tester,
      ) async {
        final semantics = tester.ensureSemantics();
        await pumpHome(tester, build());
        await expectLater(tester, meetsGuideline(textContrastGuideline));
        await expectLater(tester, meetsGuideline(androidTapTargetGuideline));
        await expectLater(tester, meetsGuideline(labeledTapTargetGuideline));
        semantics.dispose();
      });

      testWidgets('200 % text cuts no label with $name', (tester) async {
        await pumpHome(
          tester,
          build(),
          size: const Size(360, 780),
          textScale: 2,
        );
        expect(tester.takeException(), isNull);
        for (final button in <Type>[FilledButton, OutlinedButton]) {
          for (final element
              in find
                  .descendant(
                    of: find.byType(button, skipOffstage: false),
                    matching: find.byType(RichText, skipOffstage: false),
                    skipOffstage: false,
                  )
                  .evaluate()) {
            final paragraph = element.renderObject! as RenderParagraph;
            expect(
              paragraph.didExceedMaxLines,
              isFalse,
              reason: paragraph.text.toPlainText(),
            );
          }
        }
      });
    }
  });

  group('messages', () {
    test('a known code reads as a sentence, the code only on request', () {
      const error = TrackingTripException(
        code: 'trip_not_terminal',
        message: 'raw',
      );
      expect(
        friendlyMessage(error),
        'Complete this Trip before you delete it.',
      );
      expect(
        friendlyMessage(error, showCode: true),
        'Complete this Trip before you delete it. (trip_not_terminal)',
      );
    });

    test('unknown errors never show their raw text', () {
      expect(
        friendlyMessage(StateError('/data/user/0/secret')),
        'Something went wrong. Try again.',
      );
    });
  });
}
