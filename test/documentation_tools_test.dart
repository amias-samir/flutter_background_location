import 'package:flutter_test/flutter_test.dart';

import '../tool/quality/check_docs.dart';
import '../tool/quality/generate_error_codes.dart';

void main() {
  group('samples of a guide', () {
    test('keep their line and lose the indent of a list', () {
      final samples = samplesIn('doc/a.md', '''
Text.

- An item:

  ```dart
  if (ready) {
    start();
  }
  ```

```shell
flutter run
```
''');

      expect(samples, hasLength(1));
      expect(samples.single.place, 'doc/a.md:5');
      expect(samples.single.code, 'if (ready) {\n  start();\n}');
      expect(samples.single.leftOut, isNull);
    });

    test('continue an earlier one or are left out for a reason', () {
      final samples = samplesIn('README.md', '''
```dart
final tracking = open();
```

<!-- sample: continues tracking -->
```dart
tracking.start();
```

<!-- sample: not compiled, needs bloc -->
```dart
class RouteCubit extends Cubit<int> {}
```
''');

      expect(samples[1].code, 'final tracking = open();\ntracking.start();');
      expect(samples[2].leftOut, 'needs bloc');
    });

    test('with a marker nobody knows are an error', () {
      expect(
        () => samplesIn('README.md', '''
<!-- sample: skip -->
```dart
start();
```
'''),
        throwsFormatException,
      );
    });
  });

  group('what the guides and the example should no longer show', () {
    test('a sample knows its headings, and a comment in a block is none', () {
      final samples = samplesIn('doc/a.md', '''
# Guide

## Recording

```shell
# not a heading
```

### Start

```dart
await tracking.startNewTrack();
```

## Export

```dart
await tracking.exports.share(id);
```
''');

      expect(samples[0].headings, <String>['Guide', 'Recording', 'Start']);
      expect(samples[1].headings, <String>['Guide', 'Export']);
    });

    test('calls of 1.x count outside a section about 1.x', () {
      final samples = <DocSample>[
        ...samplesIn('doc/a.md', '''
## Recording

```dart
await tracking.pauseTrack(trackId: id);
```

<!-- sample: continues pauseTrack -->
```dart
await tracking.pause();
```

```dart
class Uploader {
  Future<void> completeTrack(Track track) async {}
}
```

## Calls from 1.x

### Ending

```dart
await tracking.completeTrack(trackId: id);
```
'''),
        ...samplesIn('MIGRATION.md', '''
```dart
await tracking.startTrack();
```
'''),
      ];

      expect(olderCallsByFile(samples), <String, int>{'doc/a.md': 1});
    });

    test('casts to an optional interface are counted by file', () {
      final casts = castsByFile(<String, String>{
        'example/lib/a.dart': '''
final trips = tracking as MultiDayTripController;
final map = (tracking as TrackingMapController).loadRouteMap(id);
final steps = tracking as StepCounterDiagnosticsController;
final text = controller as TextEditingController;
''',
        'example/lib/b.dart': 'final trips = tracking.summaries;',
      });

      expect(casts, <String, int>{'example/lib/a.dart': 3});
    });

    test('a count may only be the known one', () {
      expect(
        notAsKnown(
          'casts',
          <String, int>{'a.dart': 3, 'b.dart': 1, 'c.dart': 2},
          <String, int>{'a.dart': 2, 'b.dart': 4, 'c.dart': 2, 'd.dart': 1},
        ),
        <String>[
          'a.dart: 3 casts, 2 are known. Remove the new ones.',
          'b.dart: 1 casts, 4 are known. Lower the number in '
              'tool/quality/check_docs.dart.',
          'd.dart: 0 casts, 1 are known. Lower the number in '
              'tool/quality/check_docs.dart.',
        ],
      );
    });
  });

  test('links must lead to a file and a heading', () {
    final broken = brokenLinks(<String, String>{
      'README.md': '''
[fine](doc/a.md#two-words--more) [web](https://example.com/#x)
[no file](doc/missing.md) [no heading](doc/a.md#three)
```dart
final text = '[not a link](nowhere.md)';
```
''',
      'doc/a.md': '## Two words & more\n[back](../README.md) [here](#none)',
    });

    expect(broken, <String>[
      'README.md: link to doc/missing.md, but there is no doc/missing.md',
      'README.md: link to doc/a.md#three, but there is no such heading',
      'doc/a.md: link to #none, but there is no such heading',
    ]);
  });

  test('every option must be described, except deprecated ones', () {
    const source = '''
final class TrackingConfig {
  const TrackingConfig({
    TrackingAccuracy accuracy = TrackingAccuracy.high,
    Duration? movingInterval,
    Duration? oldName,
  }) : this._resolve();

  @Deprecated('Use movingInterval.')
  Duration get oldName => movingInterval;
}

final class TrackingConfiguration {
  const TrackingConfiguration({
    this.databaseName = 'routes.sqlite',
    required this.detail,
  });
}
''';

    expect(
      undocumentedOptions(source, '| `accuracy` | `databaseName` |'),
      <String>['TrackingConfig.movingInterval', 'TrackingConfiguration.detail'],
    );
  });

  group('the page of error codes', () {
    test('lists faults last and leaves reserved codes out', () {
      final page = errorCodesPage('''
codes:
  - code: broken_journal
    topic: Reports of a fault
    meaning: The journal is damaged.
  - code: not_ready
    topic: Starting
    meaning: 'Someone''s phone is not set up.'
    remedy: Call prepareToRecord.
  - code: unused
    reserved: true
''');

      expect(
        page,
        contains(
          "| `not_ready` | Someone's phone is not set up. | "
          'Call prepareToRecord. |',
        ),
      );
      expect(page, contains('| `broken_journal` | The journal is damaged. |'));
      expect(page, isNot(contains('unused')));
      expect(
        page.indexOf('## Starting'),
        lessThan(page.indexOf('## Reports of a fault')),
      );
    });

    test('needs a meaning for every code', () {
      expect(
        () => errorCodesPage('codes:\n  - code: not_ready\n'),
        throwsFormatException,
      );
    });
  });
}
