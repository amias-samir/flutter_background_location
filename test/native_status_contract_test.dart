import 'dart:convert';
import 'dart:io';

import 'package:flutter_background_location_tracker/flutter_background_location_tracker.dart';
import 'package:flutter_test/flutter_test.dart';

import 'native_session_fake.dart';
import 'test_support.dart';

// What Android reports for each situation of its service, in one table that
// Kotlin and the fake phone of these tests both replay. An iPhone keeps one
// state and derives nothing.

void main() {
  final cases = ((jsonDecode(
    readFixture('cross_language/native_status_v1.json'),
  ) as Map<String, Object?>)['cases']! as List<Object?>)
      .cast<Map<String, Object?>>();

  for (final item in cases) {
    test(item['name']! as String, () {
      final input = item['input']! as Map<String, Object?>;
      final expected = item['expected']! as Map<String, Object?>;
      bool flag(String name) => input[name]! as bool;
      expect(
        nativeStatusOf(
          captureAlive: flag('captureAlive'),
          waitingForAccess: flag('waitingForAccess'),
          serviceAlive: flag('serviceAlive'),
          trackingEnabled: flag('trackingEnabled'),
          isPaused: flag('isPaused'),
          hasTrackId: flag('hasTrackId'),
          state: input['state']! as String,
          startFresh: flag('startFresh'),
        ),
        (
          actualState: expected['actualState'],
          lifecycle:
              TrackerLifecycle.values.byName(expected['lifecycle']! as String),
          isTracking: expected['isTracking'],
        ),
      );
    });
  }

  test('only a route being started, or recorded, keeps a button waiting', () {
    // "Starting" without a start on its way left every button disabled.
    for (final item in cases) {
      final input = item['input']! as Map<String, Object?>;
      final lifecycle =
          (item['expected']! as Map<String, Object?>)['lifecycle'];
      if (lifecycle != 'starting') continue;
      expect(input['state'], isNot('interrupted'), reason: '${item['name']}');
      expect(input['state'], isNot('failed'), reason: '${item['name']}');
    }
  });

  test('the copies of the table are byte-identical', () {
    expect(
      File('android/src/test/resources/native_status_v1.json')
          .readAsBytesSync(),
      File('test/fixtures/cross_language/native_status_v1.json')
          .readAsBytesSync(),
    );
  });
}
