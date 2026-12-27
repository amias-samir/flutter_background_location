import 'dart:async';

import 'package:flutter_background_location_tracker/flutter_background_location_tracker.dart';
import 'package:flutter_background_location_tracker/src/application/sleep_proof_timers.dart';
import 'package:flutter_background_location_tracker/src/application/upload_cadence.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final start = DateTime.utc(2026, 7, 20, 8);
  DateTime at(int seconds) => start.add(Duration(seconds: seconds));

  UploadCadence cadence([TrackingConfig? config]) => UploadCadence(
        trackId: 'route',
        config: config ?? TrackingConfig(),
        startedAt: start,
      )..sent(start);

  group('upload cadence', () {
    test('its defaults are those of a route', () {
      final config = TrackingConfig();
      expect(config.batchPointCount, UploadCadence.defaultPointCount);
      expect(config.batchMaxAge, UploadCadence.defaultMaxAge);
    });

    test('points left over from before are due after one interval', () {
      final fresh = UploadCadence(
        trackId: 'route',
        config: TrackingConfig(),
        startedAt: start,
      );
      expect(fresh.dueIn(start, hidden: false), const Duration(minutes: 2));
    });

    test('nothing is due without new points', () {
      expect(cadence().dueIn(at(9999), hidden: false), isNull);
      expect(cadence().dueIn(at(9999), hidden: true), isNull);
    });

    test('in sight, points or time decide, and an upload restarts both', () {
      final uploads = cadence()..add(24);
      expect(uploads.dueIn(at(60), hidden: false), const Duration(minutes: 1));
      uploads.add(3);
      expect(uploads.dueIn(at(61), hidden: false), Duration.zero);
      uploads.sent(at(61));
      uploads.add(1);
      expect(uploads.dueIn(at(121), hidden: false), const Duration(minutes: 1));
      expect(uploads.dueIn(at(999), hidden: false), Duration.zero);
    });

    test('hidden, a day needs an upload every five minutes', () {
      var count = 0;
      final uploads = cadence();
      for (var second = 0; second < 3600; second += 5) {
        uploads.add(1);
        if (uploads.dueIn(at(second), hidden: true) == Duration.zero) {
          count += 1;
          uploads.sent(at(second));
        }
      }
      expect(count, 11);
    });

    test("a host's own values also hold while the app is hidden", () {
      for (final config in <TrackingConfig>[
        TrackingConfig(batchMaxAge: const Duration(seconds: 30)),
        TrackingConfig(batchPointCount: 5),
      ]) {
        final uploads = cadence(config)..add(4);
        expect(
          uploads.dueIn(start, hidden: true),
          uploads.dueIn(start, hidden: false),
        );
        expect(
          uploads.dueIn(start, hidden: true),
          lessThan(UploadCadence.hiddenInterval),
        );
      }
    });

    test('a clock that was set back starts the interval over', () {
      final uploads = cadence()..add(1);
      expect(
          uploads.dueIn(at(-7200), hidden: false), UploadCadence.defaultMaxAge);
      expect(uploads.dueIn(at(-7200 + 120), hidden: false), Duration.zero);
    });
  });

  group('timers of a phone that sleeps', () {
    late DateTime now;
    late SleepProofTimers timers;
    setUp(() {
      now = start;
      timers = SleepProofTimers(() => now);
    });

    test('fire once when they are overdue, and not before', () {
      var fired = 0;
      final timer = timers.start(const Duration(minutes: 3), () => fired += 1);
      now = at(179);
      timers.catchUp();
      expect(fired, 0);
      expect(timer.isActive, isTrue);
      now = at(180);
      timers
        ..catchUp()
        ..catchUp();
      expect(fired, 1);
      expect(timer.isActive, isFalse);
    });

    test('fire by themselves while the phone is awake', () async {
      var fired = 0;
      timers.start(const Duration(milliseconds: 1), () => fired += 1);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      now = at(180);
      timers.catchUp();
      expect(fired, 1);
    });

    test('may start and cancel each other', () {
      final fired = <String>[];
      late final Timer other;
      timers.start(const Duration(seconds: 1), () {
        fired.add('first');
        other.cancel();
        timers.start(const Duration(minutes: 1), () => fired.add('next'));
      });
      other =
          timers.start(const Duration(seconds: 2), () => fired.add('other'));
      now = at(10);
      timers.catchUp();
      expect(fired, <String>['first']);
      timers.cancelAll();
      now = at(999);
      timers.catchUp();
      expect(fired, <String>['first']);
    });
  });
}
