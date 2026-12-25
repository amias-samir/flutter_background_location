import 'dart:io';

import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_background_location_tracker/flutter_background_location_tracker.dart';
import 'package:flutter_background_location_tracker/flutter_background_location_tracker_testing.dart';
import 'package:flutter_background_location_tracker_example/main.dart';
import 'package:flutter_background_location_tracker_example/messages.dart';
import 'package:flutter_background_location_tracker_example/recorded_trips_section.dart';
import 'package:flutter_background_location_tracker_example/recording_line.dart';
import 'package:flutter_background_location_tracker_example/setup_card.dart';
import 'package:flutter_test/flutter_test.dart';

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
  setUpAll(_loadRoboto);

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
      expect(find.text('Allow background location'), findsOneWidget);
      expect(called(controller, 'requestNextPermission'), 1);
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

      expect(called(controller, 'requestNextPermission'), 1);
      expect(find.text('Allow location in the background'), findsOneWidget);
    });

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

  group('multi-day Trip', () {
    Future<FakeTrackingTripController> recording(WidgetTester tester) async {
      final controller = FakeTrackingTripController(owner: _owner);
      await controller.startTrip(const TripStartRequest(routeId: 'valley'));
      await pumpHome(tester, controller);
      return controller;
    }

    testWidgets('End day asks, then offers the next day and Complete Trip', (
      tester,
    ) async {
      final controller = await recording(tester);

      await tapAction(tester, 'End day');
      expect(find.text('End day 1?'), findsOneWidget);
      await tapAction(tester, 'Cancel');
      expect(controller.currentStatus.lifecycle, TrackerLifecycle.tracking);

      await tester.pumpAndSettle();
      await tapAction(tester, 'End day');
      await tapAction(tester, 'End day 1');
      await tester.pumpAndSettle();
      expect(find.text('Day 1 has ended'), findsOneWidget);
      expect(find.text('Complete Trip'), findsOneWidget);
      expect(find.widgetWithText(FilledButton, 'Start'), findsNothing);

      await tester.tap(find.text('Start day 2'));
      await tester.pumpAndSettle();
      expect(controller.currentStatus.lifecycle, TrackerLifecycle.tracking);
      final trips = await controller.listTripPage(
        const TripQuery(owner: _owner),
      );
      expect(trips.items.single.legCount, 2);
    });

    testWidgets('an ended day can complete the Trip without a new day', (
      tester,
    ) async {
      final controller = await recording(tester);
      await controller.endCurrentDay();
      await tester.pumpAndSettle();

      await tapAction(tester, 'Complete Trip');
      await tester.tap(find.widgetWithText(FilledButton, 'Complete Trip'));
      await tester.pumpAndSettle();
      final trips = await controller.listTripPage(
        const TripQuery(owner: _owner),
      );
      expect(trips.items.single.status, TripStatus.completed);
      expect(trips.items.single.legCount, 1);
      expect(find.text('Day 1 has ended'), findsNothing);
      expect(find.widgetWithText(FilledButton, 'Start'), findsOneWidget);
    });

    testWidgets('a paused day offers no End day', (tester) async {
      await recording(tester);
      await tester.tap(find.text('Pause'));
      await tester.pumpAndSettle();

      expect(find.text('Resume'), findsOneWidget);
      expect(find.text('Complete Trip'), findsOneWidget);
      expect(find.text('End day'), findsNothing);
      expect(
        find.text('Paused. Nothing is recorded until you resume.'),
        findsOneWidget,
      );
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

    await tester.tap(find.text('Latest only'));
    await tester.pumpAndSettle();
    expect(find.textContaining('all 3 finished routes'), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(opens, 1, reason: 'nothing changed');
  });

  group('recording line', () {
    final now = DateTime.utc(2026, 12, 25, 12);

    Future<TrackingSessionSnapshot> session({
      Duration? lastFix,
      SamplingProfile profile = SamplingProfile.moving,
    }) async {
      final controller = FakeTrackingController(
        owner: _owner,
        clock: () => now.subtract(lastFix ?? Duration.zero),
      );
      await controller.startNewTrack(
        const TrackStartRequest(owner: _owner, routeId: 'walk'),
      );
      if (lastFix != null) {
        controller.emitPoint(latitude: 0.5, longitude: 0.5);
      }
      final current = controller.currentSession;
      return TrackingSessionSnapshot(
        revision: 1,
        observedAt: now,
        status: TrackerStatus(
          lifecycle: TrackerLifecycle.tracking,
          trackId: current.currentTrack!.id,
          samplingProfile: profile,
        ),
        currentTrack: current.currentTrack,
        activity: current.activity,
        lastPoint: current.lastPoint,
        readiness: current.readiness,
        allowedActions: current.allowedActions,
      );
    }

    test('says how old the last position is', () async {
      final line = recordingLine(
        await session(lastFix: const Duration(seconds: 8)),
        now,
      )!;
      expect(line.text, 'Last position 8 s ago');
      expect(line.needsAttention, isFalse);
    });

    test('warns when positions stop while moving, not while still', () async {
      final moving = recordingLine(
        await session(lastFix: const Duration(minutes: 4)),
        now,
      )!;
      expect(moving.text, 'Searching for GPS · last position 4 min ago');
      expect(moving.needsAttention, isTrue);

      final still = recordingLine(
        await session(
          lastFix: const Duration(minutes: 4),
          profile: SamplingProfile.stationary,
        ),
        now,
      )!;
      expect(still.text, 'Standing still · last position 4 min ago');
      expect(still.needsAttention, isFalse);
    });

    testWidgets('counts on without a new position', (tester) async {
      final value = await session(lastFix: const Duration(seconds: 8));
      var clock = now;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: RecordingLine(session: value, clock: () => clock),
          ),
        ),
      );
      expect(find.text('Last position 8 s ago'), findsOneWidget);
      clock = now.add(const Duration(seconds: 3));
      await tester.pump(const Duration(seconds: 1));
      expect(find.text('Last position 11 s ago'), findsOneWidget);
    });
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

/// The test font draws every letter as a full square; the SDK's Roboto shows
/// what fits on a phone.
Future<void> _loadRoboto() async {
  final file = File(
    '${Platform.environment['FLUTTER_ROOT']}'
    '/bin/cache/artifacts/material_fonts/Roboto-Regular.ttf',
  );
  final font = FontLoader('Roboto')
    ..addFont(
      Future<ByteData>.value(file.readAsBytesSync().buffer.asByteData()),
    );
  await font.load();
}
