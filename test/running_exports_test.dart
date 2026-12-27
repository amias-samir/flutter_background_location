import 'dart:async';

import 'package:flutter_background_location_tracker/src/export/running_exports.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('erasing waits for exports, and exports for erasing', () async {
    final exports = RunningExports();
    final log = <String>[];
    final writing = Completer<void>();
    final plain = exports.run(() async {
      await writing.future;
      log.add('plain');
    });
    final managed = await exports.begin();
    managed.cancel = () async {
      log.add('cancelled');
      managed.end();
    };
    final erased = Completer<void>();
    final erasing = exports.without((allEnded) async {
      log.add('erasing $allEnded');
      await erased.future;
    });
    final late = exports.run(() async => log.add('late'));
    await pumpEventQueue();
    expect(log, <String>['cancelled']);

    writing.complete();
    await plain;
    await pumpEventQueue();
    expect(log, <String>['cancelled', 'plain', 'erasing true']);

    erased.complete();
    await erasing;
    await late;
    expect(log.last, 'late');
  });

  test('an export that hangs does not keep anybody from erasing', () async {
    final exports = RunningExports(limit: const Duration(milliseconds: 20));
    final hanging = await exports.begin();
    expect(await exports.without((allEnded) async => allEnded), isFalse);
    hanging.end();
    await pumpEventQueue();
    expect(await exports.without((allEnded) async => allEnded), isTrue);
  });

  test('a failed export or erase lets the next one run', () async {
    final exports = RunningExports();
    await expectLater(
      exports.run<void>(() async => throw StateError('full')),
      throwsStateError,
    );
    await expectLater(
      exports.without<void>((_) async => throw StateError('locked')),
      throwsStateError,
    );
    expect(await exports.run(() async => 1), 1);
  });
}
