import 'package:material_ui/material_ui.dart';
import 'package:flutter_background_location_tracker/flutter_background_location_tracker.dart';
import 'package:flutter_background_location_tracker/flutter_background_location_tracker_testing.dart';
import 'package:flutter_background_location_tracker_example/history_page.dart';
import 'package:flutter_background_location_tracker_example/main.dart';
import 'package:flutter_background_location_tracker_example/ui_kit.dart';
import 'package:flutter_test/flutter_test.dart';

const _owner = TrackingOwner(
  userId: 'example-user',
  organizationId: 'example-organization',
);

void main() {
  /// Opens the history of [trips] finished Trips.
  Future<FakeTrackingTripController> openHistory(
    WidgetTester tester,
    int trips,
  ) async {
    var now = DateTime.utc(2026, 12, 1);
    final controller = FakeTrackingTripController(
      owner: _owner,
      clock: () => now = now.add(const Duration(minutes: 1)),
    );
    for (var number = 1; number <= trips; number += 1) {
      final started = await controller.startTrip(
        TripStartRequest(routeId: 'trip$number'),
      );
      await controller.completeTrip(started.trip.id);
    }
    // Tall enough to show every card.
    tester.view
      ..physicalSize = const Size(390, 16000)
      ..devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      TrackingExampleApp(controllerFactory: (_, _) async => controller),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byType(RecordedHistoryTile));
    await tester.pumpAndSettle();
    return controller;
  }

  /// The names of the Trips on the page, in order.
  List<String> shown(WidgetTester tester) => <String>[
    for (final card in tester.widgetList<RouteHistoryCard>(
      find.byType(RouteHistoryCard),
    ))
      card.title.split('_').first,
  ];

  List<String> newest(int count, {required int of}) => <String>[
    for (var number = of; number > of - count; number -= 1) 'trip$number',
  ];

  testWidgets('a double tap loads one more page', (tester) async {
    await openHistory(tester, 60);
    expect(shown(tester), hasLength(25));
    // The second tap comes while the first one's page is being read.
    final button = tester.widget<TextButton>(
      find.ancestor(
        of: find.text('Load more'),
        matching: find.bySubtype<TextButton>(),
      ),
    );
    button.onPressed!();
    button.onPressed!();
    await tester.pumpAndSettle();
    expect(shown(tester), newest(50, of: 60));
    await tester.tap(find.text('Load more'));
    await tester.pumpAndSettle();
    expect(shown(tester), newest(60, of: 60));
    expect(find.text('Load more'), findsNothing);
  });

  testWidgets('a change keeps the pages that were loaded', (tester) async {
    final controller = await openHistory(tester, 60);
    await tester.tap(find.text('Load more'));
    await tester.pumpAndSettle();
    await controller.startTrip(const TripStartRequest(routeId: 'trip61'));
    await tester.pumpAndSettle();
    expect(shown(tester), newest(50, of: 61));
    await tester.tap(find.byTooltip('Refresh'));
    await tester.pumpAndSettle();
    expect(shown(tester), newest(50, of: 61));
  });

  testWidgets('says why the history could not be loaded', (tester) async {
    final controller = await openHistory(tester, 30);
    // Someone else signed in: the list of the first user is refused.
    const other = TrackingOwner(
      userId: 'other-user',
      organizationId: 'example-organization',
    );
    await controller.switchOwner(other);
    for (final reload in <Future<void> Function()>[
      () => tester.tap(find.text('Load more')),
      () => tester.tap(find.byTooltip('Refresh')),
      () => controller.startNewTrack(const TrackStartRequest(owner: other)),
    ]) {
      await reload();
      await tester.pump();
      await tester.pump();
      expect(find.textContaining('Another account'), findsOneWidget);
      await tester.pumpAndSettle();
      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();
      expect(find.textContaining('Another account'), findsNothing);
    }
    expect(shown(tester), newest(25, of: 30), reason: 'the list stays');
  });
}
