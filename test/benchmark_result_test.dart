import 'package:flutter_test/flutter_test.dart';

import '../tool/quality/benchmark_result.dart';

String _log(List<String> lines) => <String>[
      for (final line in lines)
        '12-28 10:00:00.000  4321  4350 I flutter : benchmark: $line',
      '12-28 10:00:01.000  4321  4350 I flutter : something else',
    ].join('\n');

void main() {
  test('a run within its limits passes', () {
    final run = newestBenchmarkRun(
      _log(<String>[
        'Started',
        'Recording 100 short routes',
        'ok   Starting a route: 12.3 ms, limit 300.0',
        'ok   Opening the app: 410.0 ms, limit 1000.0',
        'Finished',
      ]),
    )!;

    expect(run.passed, isTrue);
    expect(run.over, isEmpty);
    expect(run.lines, hasLength(4));
  });

  test('a number over its limit fails the run', () {
    final run = newestBenchmarkRun(
      _log(<String>[
        'Started',
        'ok   Starting a route: 12.3 ms, limit 300.0',
        'OVER Opening the app: 1410.0 ms, limit 1000.0',
        'Finished, 1 over the limit',
      ]),
    )!;

    expect(run.passed, isFalse);
    expect(run.over, <String>['OVER Opening the app: 1410.0 ms, limit 1000.0']);
    expect(run.verdict, 'Finished, 1 over the limit');
  });

  test('a run that failed or did not end fails', () {
    final failed = newestBenchmarkRun(
      _log(<String>['Started', 'Failed: 12 fixes were not stored.']),
    )!;
    expect(failed.passed, isFalse);
    expect(failed.verdict, startsWith('Failed'));

    // Killed in the middle, or still running.
    final open = newestBenchmarkRun(
      _log(<String>['Started', 'Recording 100 short routes']),
    )!;
    expect(open.passed, isFalse);
    expect(open.verdict, isNull);

    expect(newestBenchmarkRun(_log(const <String>[])), isNull);
  });

  test('only the newest run counts', () {
    final run = newestBenchmarkRun(
      _log(<String>[
        'Started',
        'OVER Opening the app: 1410.0 ms, limit 1000.0',
        'Finished, 1 over the limit',
        'Started',
        'ok   Opening the app: 410.0 ms, limit 1000.0',
        'Finished',
      ]),
    )!;

    expect(run.passed, isTrue);
    expect(run.lines, hasLength(2));
  });
}
