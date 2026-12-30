import 'package:flutter/rendering.dart' show RenderParagraph;
import 'package:material_ui/material_ui.dart';
import 'package:flutter_background_location_tracker/flutter_background_location_tracker.dart';
import 'package:flutter_background_location_tracker/flutter_background_location_tracker_testing.dart';
import 'package:flutter_background_location_tracker_example/main.dart';
import 'package:flutter_background_location_tracker_example/messages.dart';
import 'package:flutter_background_location_tracker_example/recorded_tracks_section.dart';
import 'package:flutter_background_location_tracker_example/recording_card.dart';
import 'package:flutter_background_location_tracker_example/tracking_controls.dart';
import 'package:flutter_background_location_tracker_example/tracking_dialogs.dart';
import 'package:flutter_background_location_tracker_example/ui_kit.dart';
import 'package:flutter_test/flutter_test.dart';

import 'roboto.dart';

// The home page shows the session, the preferences and the route controls
// on one screen; it scrolls only when it cannot fit.

void main() {
  setUpAll(loadRoboto);

  const owner = TrackingOwner(
    userId: 'example-user',
    organizationId: 'example-organization',
  );

  Future<void> pumpHome(
    WidgetTester tester, {
    required Size size,
    double textScale = 1,
    FakeTrackingController? controller,
  }) async {
    tester.view
      ..physicalSize = size * 3
      ..devicePixelRatio = 3;
    tester.platformDispatcher.textScaleFactorTestValue = textScale;
    addTearDown(tester.view.reset);
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    final tracking = controller ?? FakeTrackingController(owner: owner);
    await tester.pumpWidget(
      TrackingExampleApp(
        key: UniqueKey(),
        controllerFactory: (_, _) async => tracking,
      ),
    );
    await tester.pumpAndSettle();
  }

  double homeScrollExtent(WidgetTester tester) => tester
      .state<ScrollableState>(
        find
            .descendant(
              of: find.byType(SingleChildScrollView),
              matching: find.byType(Scrollable),
            )
            .first,
      )
      .position
      .maxScrollExtent;

  Future<FakeTrackingTripController> recording() async {
    final controller = FakeTrackingTripController(owner: owner);
    await controller.startTrip(const TripStartRequest(routeId: 'valley walk'));
    controller.emitPoint(latitude: 0.5, longitude: 0.5);
    final track = controller.currentSession.currentTrack!;
    controller.setRouteSummary(
      RouteSummary(
        trackId: track.id,
        startedAt: track.startedAt,
        distanceMeters: 0,
        acceptedPointCount: 1,
        rejectedPointCount: 0,
        segmentCount: 1,
        recording: const Duration(hours: 1, minutes: 23),
        moving: const Duration(hours: 1),
        stopped: const Duration(minutes: 23),
        stopCount: 2,
        stepCount: 4321,
        qualityEventCount: 0,
        visibleGapCount: 0,
        stopEvidenceRunCount: 0,
        stopsSource: TrackStopSource.recorded,
        updatedAt: track.startedAt,
      ),
    );
    return controller;
  }

  for (final (name, size) in <(String, Size)>[
    ('390×844', const Size(390, 844)),
    ('360×640', const Size(360, 640)),
  ]) {
    testWidgets('home fits $name without scrolling, idle and recording', (
      tester,
    ) async {
      await pumpHome(tester, size: size);
      expect(homeScrollExtent(tester), 0);
      expect(find.text('Ready to record'), findsOneWidget);
      expect(find.byType(TrackingConfigurationControls), findsOneWidget);
      expect(find.widgetWithText(FilledButton, 'Start'), findsOneWidget);
      expect(find.text('Recorded routes · 0'), findsOneWidget);

      await pumpHome(tester, size: size, controller: await recording());
      expect(homeScrollExtent(tester), 0);
      expect(find.byType(RecordingCard), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  }

  for (final scale in <double>[1.3, 2]) {
    testWidgets('text at ${(scale * 100).round()} % is never cut', (
      tester,
    ) async {
      for (final controller in <FakeTrackingController>[
        FakeTrackingTripController(owner: owner),
        await recording(),
        (await recording())
          ..setCaptureBlocker(CaptureBlocker.locationServicesDisabled),
        // The longest notice, and the one with a button.
        (await recording())..setHealthIssues(const <TrackingHealthIssue>[
          TrackingHealthIssue(code: 'routes_not_restored', blocking: false),
        ]),
        FakeTrackingTripController(
          owner: owner,
        )..setHealthIssues(const <TrackingHealthIssue>[
          TrackingHealthIssue(code: 'background_refresh_off', blocking: false),
        ]),
      ]) {
        await pumpHome(
          tester,
          size: const Size(360, 640),
          textScale: scale,
          controller: controller,
        );
        expect(tester.takeException(), isNull);
        for (final element
            in find
                .descendant(
                  of: find.byType(Scaffold),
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

  testWidgets('a warning of the package reaches the screen', (tester) async {
    const full = TrackingHealthIssue(
      code: TrackingHealthIssue.deviceStorageLow,
      blocking: false,
    );
    const hole = TrackingHealthIssue(code: 'fixes_missing', blocking: false);
    final controller = await recording()
      ..setHealthIssues(const <TrackingHealthIssue>[hole, full]);
    await pumpHome(tester, size: const Size(390, 844), controller: controller);

    // One notice, for the most urgent, under the open route.
    expect(find.byType(HealthNoticeCard), findsOneWidget);
    expect(find.textContaining('The phone is almost full.'), findsOneWidget);
    expect(find.textContaining('may have a hole'), findsNothing);
    expect(
      tester.getTopLeft(find.byType(HealthNoticeCard)).dy,
      greaterThan(tester.getBottomLeft(find.byType(RecordingCard)).dy),
    );
    expect(find.text('Open settings'), findsNothing);

    // It follows the package without a restart.
    controller.setHealthIssues(const <TrackingHealthIssue>[hole]);
    await tester.pumpAndSettle();
    expect(find.textContaining('may have a hole'), findsOneWidget);

    // What the recording card says already, or what only support needs, is
    // no notice.
    controller.setHealthIssues(const <TrackingHealthIssue>[
      TrackingHealthIssue(code: 'native_fix_stale', blocking: false),
      TrackingHealthIssue(code: 'recovery_incomplete', blocking: false),
    ]);
    await tester.pumpAndSettle();
    expect(find.byType(HealthNoticeCard), findsNothing);

    // Positions that cannot be stored look like an error.
    controller.setHealthIssues(const <TrackingHealthIssue>[
      full,
      TrackingHealthIssue(code: 'route_storage_unavailable', blocking: true),
    ]);
    await tester.pumpAndSettle();
    expect(
      find.textContaining('The route cannot be stored right now.'),
      findsOneWidget,
    );
    final context = tester.element(find.byType(HealthNoticeCard));
    expect(
      tester
          .widget<Card>(
            find.descendant(
              of: find.byType(HealthNoticeCard),
              matching: find.byType(Card),
            ),
          )
          .color,
      Theme.of(context).colorScheme.errorContainer,
    );

    // A setting that may end the recording comes with the way to it.
    controller.setHealthIssues(const <TrackingHealthIssue>[
      TrackingHealthIssue(code: 'background_refresh_off', blocking: false),
    ]);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Open settings'));
    await tester.pumpAndSettle();
    expect(
      controller.calls.where((call) => call.method == 'openSettings').length,
      1,
    );
    expect(tester.takeException(), isNull);
  });

  test('every notice has a sentence, the most urgent first', () {
    HealthNotice? of(List<String> codes) => healthNotice(<TrackingHealthIssue>[
      for (final code in codes)
        TrackingHealthIssue(code: code, blocking: code.startsWith('route_s')),
    ]);

    const order = <String>[
      'route_storage_unavailable',
      'native_journal_unhealthy',
      TrackingHealthIssue.deviceStorageLow,
      'route_database_lost',
      'routes_not_restored',
      'fixes_missing',
      'background_refresh_off',
    ];
    final texts = <String>{};
    for (var index = 0; index < order.length; index += 1) {
      // Whatever else the package reports, in whatever order.
      final notice = of(order.sublist(index).reversed.toList())!;
      expect(texts.add(notice.text), isTrue, reason: order[index]);
      expect(notice.text, endsWith('.'), reason: order[index]);
      expect(notice.opensSettings, order[index] == 'background_refresh_off');
      expect(notice.urgent, order[index] == 'route_storage_unavailable');
    }
    expect(of(<String>['uploads_failing', 'native_queue_pressure']), isNull);
    expect(of(<String>[]), isNull);
  });

  testWidgets('the open route shows how far, how long and which day', (
    tester,
  ) async {
    final controller = await recording();
    final semantics = tester.ensureSemantics();
    await pumpHome(tester, size: const Size(360, 640), controller: controller);

    expect(find.text('valley walk'), findsOneWidget, reason: 'no UTC time');
    expect(find.text('Day 1'), findsOneWidget);
    expect(find.bySemanticsLabel('Distance 0.00 kilometres'), findsOneWidget);
    expect(find.text('1 h 23 min'), findsOneWidget);
    expect(find.text('2'), findsOneWidget);
    expect(find.text('4321'), findsOneWidget);
    // The preferences count for the next route only.
    expect(find.byType(TrackingConfigurationControls), findsNothing);
    // What the phone senses is folded away.
    expect(find.text('Confidence'), findsNothing);
    await tester.tap(find.text('Details'));
    await tester.pumpAndSettle();
    expect(find.text('Confidence'), findsOneWidget);
    expect(find.text('Travel mode'), findsOneWidget);
    semantics.dispose();
  });

  testWidgets('a screen reader hears that the recording changed', (
    tester,
  ) async {
    Future<void> show(String label) => tester.pumpWidget(
      MaterialApp(
        home: AnnouncedStatus(label: label, color: Colors.teal),
      ),
    );
    await show('Recording');
    expect(tester.takeAnnouncements(), isEmpty);
    await show('Not recording');
    expect(tester.takeAnnouncements().single.message, 'Not recording');
  });

  testWidgets('a small phone shows the whole hint of a dialog', (tester) async {
    Future<void> expectWhole(Widget dialog, String title, String hint) async {
      await tester.pumpWidget(MaterialApp(home: dialog));
      await tester.pumpAndSettle();
      expect(find.text(title), findsOneWidget);
      final shown = tester.renderObject<RenderParagraph>(find.text(hint));
      expect(shown.didExceedMaxLines, isFalse, reason: hint);
    }

    tester.view
      ..physicalSize = const Size(720, 1280)
      ..devicePixelRatio = 2;
    addTearDown(tester.view.reset);
    await expectWhole(
      const RouteIdentifierDialog(),
      'Name this route',
      'Optional. A date and time is added, so names never clash.',
    );
    for (final (format, title) in <(TrackExportFormat, String)>[
      (TrackExportFormat.geoJson, 'Export GeoJSON'),
      (TrackExportFormat.kml, 'Export KML'),
      (TrackExportFormat.gpx, 'Export GPX'),
    ]) {
      await expectWhole(
        ExportNameDialog(
          key: ValueKey<TrackExportFormat>(format),
          format: format,
          initialFileName: 'route',
        ),
        title,
        'Characters a file name cannot have are replaced.',
      );
    }
  });

  testWidgets('the history tile opens the recorded routes', (tester) async {
    await pumpHome(tester, size: const Size(390, 844));

    await tester.tap(find.text('Recorded routes · 0'));
    await tester.pumpAndSettle();

    expect(find.byType(RecordedTracksSection), findsOneWidget);
    expect(find.text('No routes recorded yet'), findsOneWidget);
    expect(find.byTooltip('Refresh'), findsOneWidget);
  });

  group('route controls', () {
    Future<void> pumpPanel(
      WidgetTester tester, {
      bool canStart = false,
      bool canPause = false,
      bool canResume = false,
      bool canFinish = false,
      bool finishAsks = false,
      int? nextDay,
    }) => tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Center(
            child: SizedBox(
              width: 328,
              child: TrackingActionPanel(
                canStart: canStart,
                canPause: canPause,
                canResume: canResume,
                canFinish: canFinish,
                finishAsks: finishAsks,
                nextDay: nextDay,
                onStart: () {},
                onPause: () {},
                onResume: () {},
                onFinish: () {},
              ),
            ),
          ),
        ),
      ),
    );

    List<String> labels(WidgetTester tester) => <String>[
      for (final text in tester.widgetList<Text>(find.byType(Text))) text.data!,
    ];

    testWidgets('idle shows Start only', (tester) async {
      await pumpPanel(tester, canStart: true);
      expect(labels(tester), <String>['Start']);
    });

    testWidgets('nothing allowed shows a disabled Start', (tester) async {
      await pumpPanel(tester);
      expect(labels(tester), <String>['Start']);
      expect(
        tester
            .widget<FilledButton>(find.widgetWithText(FilledButton, 'Start'))
            .onPressed,
        isNull,
      );
    });

    testWidgets('an open route shows two buttons at most', (tester) async {
      await pumpPanel(tester, canPause: true, canFinish: true);
      expect(labels(tester), <String>['Pause', 'Finish']);
      await pumpPanel(tester, canResume: true, canFinish: true);
      expect(labels(tester), <String>['Resume', 'Finish']);
      await pumpPanel(
        tester,
        canPause: true,
        canFinish: true,
        finishAsks: true,
      );
      expect(labels(tester), <String>['Pause', 'Finish…']);
    });

    testWidgets('between two days the next one leads', (tester) async {
      await pumpPanel(tester, canStart: true, canFinish: true, nextDay: 3);
      expect(labels(tester), <String>['Start day 3', 'Finish']);
    });
  });
}
