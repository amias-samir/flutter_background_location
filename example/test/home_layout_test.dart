import 'package:flutter/rendering.dart' show RenderParagraph;
import 'package:material_ui/material_ui.dart';
import 'package:flutter_background_location_tracker/flutter_background_location_tracker.dart';
import 'package:flutter_background_location_tracker/flutter_background_location_tracker_testing.dart';
import 'package:flutter_background_location_tracker_example/main.dart';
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
