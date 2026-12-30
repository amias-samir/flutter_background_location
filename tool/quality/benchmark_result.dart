import 'dart:io';

const _usage = '''
Reads what the benchmark app wrote into an Android phone's log, and fails when
a number is over its limit or the run did not end. It reads only the lines of
the benchmark; nothing is installed or changed on the phone.

  (cd example && flutter build apk --profile -t integration_test/benchmark_app.dart)
  adb -s SERIAL install -r example/build/app/outputs/flutter-apk/app-profile.apk
  # Open the app on the phone and wait until it says "Finished".
  dart run tool/quality/benchmark_result.dart SERIAL
''';

/// What one run of the benchmark app said.
final class BenchmarkRun {
  const BenchmarkRun({required this.lines, required this.verdict});

  /// Everything the run wrote, without the log's own prefix.
  final List<String> lines;

  /// The last line: `Finished`, `Finished, 2 over the limit` or
  /// `Failed: ...`; null while the run goes on, or when it was cut off.
  final String? verdict;

  /// The numbers that are over their limit.
  List<String> get over => <String>[
        for (final line in lines)
          if (line.startsWith('OVER')) line,
      ];

  bool get passed => verdict == 'Finished' && over.isEmpty;
}

final _line = RegExp(r'benchmark: (.*)$');

/// The newest run in [log], or null when the app did not run.
BenchmarkRun? newestBenchmarkRun(String log) {
  List<String>? lines;
  for (final raw in log.split('\n')) {
    final text = _line.firstMatch(raw.trimRight())?.group(1);
    if (text == null) continue;
    if (text == 'Started') {
      lines = <String>[];
    } else {
      lines?.add(text);
    }
  }
  if (lines == null) return null;
  final last = lines.lastOrNull ?? '';
  final ended = last.startsWith('Finished') || last.startsWith('Failed');
  return BenchmarkRun(lines: lines, verdict: ended ? last : null);
}

Future<void> main(List<String> arguments) async {
  if (arguments.length != 1) {
    stderr.writeln(_usage);
    exitCode = 64;
    return;
  }
  final log = await Process.run(
    'adb',
    <String>['-s', arguments.single, 'logcat', '-d', '-s', 'flutter'],
  );
  if (log.exitCode != 0) {
    stderr.writeln('${log.stderr}'.trim());
    exitCode = 69;
    return;
  }
  final run = newestBenchmarkRun('${log.stdout}');
  if (run == null) {
    stderr.writeln('The log has no run of the benchmark app.');
    exitCode = 1;
    return;
  }
  run.lines.forEach(stdout.writeln);
  if (run.verdict == null) {
    stderr.writeln('The benchmark has not ended.');
    exitCode = 1;
  } else if (!run.passed) {
    stderr.writeln(
      run.over.isEmpty
          ? run.verdict
          : '${run.over.length} of the numbers are over their limit.',
    );
    exitCode = 1;
  }
}
