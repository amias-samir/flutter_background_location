import 'dart:convert';
import 'dart:io';

/// Checks the README and the guides: every Dart sample compiles, every link
/// to a file or heading of this repository leads somewhere, and every
/// configuration option is described.
///
/// ```shell
/// dart run tool/quality/check_docs.dart
/// ```
///
/// A sample may be a whole file or the inside of a function, and may use the
/// host names in `doc_samples_prelude.dart`. One that uses a name from an
/// earlier sample of the same page says which in the line above it, and one
/// that needs a package this repository does not have says why it is left out:
///
/// ```text
/// <!-- sample: continues preparePermissions -->
/// <!-- sample: not compiled, needs flutter_riverpod -->
/// ```
Future<void> main() async {
  final samples = <DocSample>[
    for (final path in _documents()) ...samplesIn(path, _read(path)),
  ];
  final skipped = samples.where((sample) => sample.leftOut != null).toList();
  final compiled = samples.where((sample) => sample.leftOut == null).toList();

  final folder = Directory('.dart_tool/doc_samples');
  if (folder.existsSync()) folder.deleteSync(recursive: true);
  folder.createSync(recursive: true);
  // Its own options, so the package's exclusions and style rules stay out.
  File('${folder.path}/analysis_options.yaml')
      .writeAsStringSync('analyzer:\n  errors:\n'
          '    unused_local_variable: ignore\n'
          '    unused_element: ignore\n');
  File('tool/quality/doc_samples_prelude.dart')
      .copySync('${folder.path}/prelude.dart');
  for (final (index, sample) in compiled.indexed) {
    for (final form in _Form.values) {
      File('${folder.path}/${_name(index, form)}')
          .writeAsStringSync(form.wrap(sample.code));
    }
  }

  // A file the analyzer must object to. If it does not, it did not look at
  // the folder, and its silence about the samples says nothing.
  File('${folder.path}/$_knownError').writeAsStringSync(
    "int notANumber = 'text';\n",
  );

  final result = await Process.run(
    Platform.resolvedExecutable,
    <String>['analyze', '--format=machine', folder.path],
    stdoutEncoding: utf8,
    stderrEncoding: utf8,
  );
  final problems = _problemsByFile('${result.stdout}\n${result.stderr}');
  final broken = <String>[
    if (!problems.containsKey(_knownError))
      'No sample was checked: the analyzer (exit code ${result.exitCode}) '
          'did not report the error it was given.',
    ...brokenLinks(<String, String>{
      for (final path in _documents()) path: _read(path),
    }),
    ...undocumentedOptions(
      _read('lib/src/domain/tracking_config.dart'),
      _read('doc/configuration.md'),
    ).map((option) => 'doc/configuration.md: $option is not described'),
    ...notAsKnown(
      'casts to an optional interface (use the getters of TrackingFeatures '
      'or openWithTrips)',
      castsByFile(<String, String>{
        for (final path in _exampleSources()) path: _read(path),
      }),
      _knownCasts,
    ),
    ...notAsKnown(
      'samples that call startTrack, pauseTrack or completeTrack outside a '
      'section about 1.x',
      olderCallsByFile(samples),
      _knownOlderCalls,
    ),
  ];
  if (broken.isNotEmpty) {
    broken.forEach(stderr.writeln);
    exitCode = 1;
  }
  final failures = <String>[];
  final failing = <DocSample>{};
  for (final (index, sample) in compiled.indexed) {
    final forms = <List<String>>[
      for (final form in _Form.values)
        problems[_name(index, form)] ?? const <String>[],
    ]..sort((a, b) => a.length.compareTo(b.length));
    if (forms.first.isEmpty) continue;
    failing.add(sample);
    failures.add('${sample.place}\n    ${forms.first.take(4).join('\n    ')}');
  }
  for (final sample in samples) {
    if (_cast.firstMatch(sample.code)?.group(0) case final cast?) {
      failing.add(sample);
      failures.add('${sample.place}\n    casts "$cast"; use the getters of '
          'TrackingFeatures');
    }
  }
  if (failures.isNotEmpty) {
    stderr.writeln('${failing.length} of ${samples.length} samples fail:\n');
    failures.forEach(stderr.writeln);
    exitCode = 1;
    return;
  }
  stdout.writeln('${compiled.length} samples compile.');
  for (final sample in skipped) {
    stdout.writeln('Left out: ${sample.place} (${sample.leftOut})');
  }
}

/// Links in [pages] (path to text) to files or headings that do not exist.
List<String> brokenLinks(Map<String, String> pages) {
  final link = RegExp(r'\]\(([^)\s]+)\)');
  final broken = <String>[];
  for (final MapEntry(key: page, value: text) in pages.entries) {
    for (final match in link.allMatches(_withoutCode(text))) {
      final target = match[1]!;
      if (target.contains(':')) continue;
      final [path, ...anchor] = target.split('#');
      final folder = page.contains('/') ? 'doc/' : '';
      final file = path.isEmpty
          ? page
          : Uri.parse('$folder$path').normalizePath().toString();
      final linked = pages[file];
      if (linked == null &&
          FileSystemEntity.typeSync(file) == FileSystemEntityType.notFound) {
        broken.add('$page: link to $target, but there is no $file');
      } else if (anchor.isNotEmpty &&
          linked != null &&
          !_anchorsIn(linked).contains(anchor.first)) {
        broken.add('$page: link to $target, but there is no such heading');
      }
    }
  }
  return broken;
}

/// The anchors GitHub gives the headings of [text].
Set<String> _anchorsIn(String text) => <String>{
      for (final match in RegExp(r'^#+ (.+)$', multiLine: true)
          .allMatches(_withoutCode(text)))
        match[1]!
            .replaceAllMapped(RegExp(r'\[([^\]]*)\]\([^)]*\)'), (m) => m[1]!)
            .toLowerCase()
            .replaceAll(RegExp(r'[^\w\- ]'), '')
            .replaceAll(' ', '-'),
    };

String _withoutCode(String text) =>
    text.replaceAll(RegExp(r'^```[\s\S]*?^```', multiLine: true), '');

/// Options of the two configuration classes in [source] that [guide] does not
/// name. Deprecated ones are left out; the guide names what replaced them.
List<String> undocumentedOptions(String source, String guide) {
  final option = RegExp(r'^    (?:required )?(?:this\.|[\w<>?]+ )(\w+)[ ,]',
      multiLine: true);
  final missing = <String>[];
  for (final name in <String>['TrackingConfig', 'TrackingConfiguration']) {
    final start =
        RegExp('^  const $name\\(\\{', multiLine: true).firstMatch(source)!.end;
    final parameters = source.substring(start, source.indexOf('  })', start));
    final options = option.allMatches(parameters).map((match) => match[1]!);
    for (final option in options) {
      final deprecated = RegExp(
        '@Deprecated\\([^)]*\\)\\s+\\S+ (?:get )?$option\\b',
      ).hasMatch(source);
      if (!deprecated && !guide.contains('`$option`')) {
        missing.add('$name.$option');
      }
    }
  }
  return missing;
}

final _cast = RegExp(
  r'\bas (?:Tracking\w*Controller|MultiDayTripController|'
  r'StepCounterDiagnosticsController)\b',
);

final _olderCall = RegExp(r'\.(?:startTrack|pauseTrack|completeTrack)\(');

/// Casts the example app still has, by file, until it uses the getters.
///
/// A number here only goes down. The check fails on one cast more, and on one
/// fewer until the number is corrected, so the list stays true.
const _knownCasts = <String, int>{
  'example/lib/main.dart': 16,
  'example/lib/route_map_page.dart': 10,
};

/// Samples that still teach the calls of 1.x, by file, until the guide's
/// lifecycle section is rewritten. A number here only goes down.
const _knownOlderCalls = <String, int>{
  'doc/integration_guide.md': 1,
};

/// How many casts to an optional interface each of [sources] (path to text)
/// has. Files without one are left out.
Map<String, int> castsByFile(Map<String, String> sources) => <String, int>{
      for (final MapEntry(key: path, value: text) in sources.entries)
        if (_cast.allMatches(text).length case final count when count > 0)
          path: count,
    };

/// How many of [samples] call a route by a name of 1.x, by file. The
/// migration guide may show them, and so may a section whose heading, or one
/// above it, names 1.x.
Map<String, int> olderCallsByFile(List<DocSample> samples) {
  final counts = <String, int>{};
  for (final sample in samples) {
    if (sample.headings.any((heading) => heading.contains('1.x'))) continue;
    if (!_olderCall.hasMatch(sample.own)) continue;
    final path = sample.place.substring(0, sample.place.lastIndexOf(':'));
    if (path == 'MIGRATION.md') continue;
    counts[path] = (counts[path] ?? 0) + 1;
  }
  return counts;
}

/// Where [found] differs from what is [known], in words that say [what] was
/// counted.
List<String> notAsKnown(
  String what,
  Map<String, int> found,
  Map<String, int> known,
) =>
    <String>[
      for (final path
          in <String>{...found.keys, ...known.keys}.toList()..sort())
        if ((found[path] ?? 0, known[path] ?? 0) case (final now, final before)
            when now != before)
          now > before
              ? '$path: $now $what, $before are known. Remove the new ones.'
              : '$path: $now $what, $before are known. Lower the number in '
                  'tool/quality/check_docs.dart.',
    ];

/// One fenced Dart block.
final class DocSample {
  const DocSample(
    this.place,
    this.code, {
    this.leftOut,
    String? own,
    this.headings = const <String>[],
  }) : own = own ?? code;

  /// File and line, for a message.
  final String place;

  /// The code, with that of the samples it continues before it.
  final String code;

  /// The code of this block alone.
  final String own;

  /// The headings it stands under, the page's first.
  final List<String> headings;

  /// Why it is not compiled.
  final String? leftOut;
}

/// How a sample stands in a file of its own.
enum _Form {
  file,
  body;

  String wrap(String code) {
    final imports = <String>[
      "import 'dart:async';",
      "import 'dart:isolate';",
      "import 'package:flutter/widgets.dart';",
      "import 'package:flutter_background_location_tracker/"
          "flutter_background_location_tracker.dart';",
      "import 'prelude.dart';",
    ];
    final rest = <String>[];
    for (final line in const LineSplitter().convert(code)) {
      if (!line.startsWith('import ')) {
        rest.add(line);
      } else if (line.contains('material_ui')) {
        // New apps have this package, this repository doesn't.
        imports
          ..remove("import 'package:flutter/widgets.dart';")
          ..insertAll(0, <String>[
            '// ignore: deprecated_member_use',
            "import 'package:flutter/material.dart';",
          ]);
      } else if (!imports.contains(line)) {
        imports.insert(0, line);
      }
    }
    return <String>[
      '// ignore_for_file: unused_import, unnecessary_import',
      ...imports,
      if (this == body) 'Future<Object?> sample() async {',
      ...rest,
      if (this == body) ...<String>['return null;', '}'],
    ].join('\n');
  }
}

String _name(int index, _Form form) =>
    'sample_${'$index'.padLeft(3, '0')}_${form.name}.dart';

List<String> _documents() => <String>[
      'README.md',
      'MIGRATION.md',
      for (final file in Directory('doc').listSync().whereType<File>())
        if (file.path.endsWith('.md')) file.path,
    ]..sort();

List<String> _exampleSources() => <String>[
      for (final file in Directory('example/lib')
          .listSync(recursive: true)
          .whereType<File>())
        if (file.path.endsWith('.dart')) file.path,
    ]..sort();

String _read(String path) => File(path).readAsStringSync();

/// The Dart blocks of [document], read from [path].
List<DocSample> samplesIn(String path, String document) {
  final samples = <DocSample>[];
  final lines = const LineSplitter().convert(document);
  // The heading of each level the line stands under.
  final above = <int, String>{};
  var otherBlock = false;
  for (var line = 0; line < lines.length; line += 1) {
    if (lines[line].trim() != '```dart') {
      if (lines[line].trimLeft().startsWith('```')) {
        otherBlock = !otherBlock;
      } else if (!otherBlock) {
        final heading = RegExp(r'^(#+) (.+)$').firstMatch(lines[line]);
        if (heading != null) {
          final level = heading[1]!.length;
          above
            ..removeWhere((deeper, _) => deeper >= level)
            ..[level] = heading[2]!;
        }
      }
      continue;
    }
    final headings = <String>[
      for (final level in above.keys.toList()..sort()) above[level]!,
    ];
    final indent = lines[line].indexOf('`');
    final start = line + 1;
    line = lines.indexWhere((text) => text.trim() == '```', start);
    if (line < 0) throw FormatException('$path:$start: block without an end');
    final code = lines
        .sublist(start, line)
        .map((text) => text.length > indent ? text.substring(indent) : '')
        .join('\n');
    final note = start < 2 ? '' : lines[start - 2];
    final marker = RegExp('<!-- sample: (.*?) -->').firstMatch(note)?.group(1);
    samples.add(switch (marker) {
      null => DocSample('$path:$start', code, headings: headings),
      _ when marker.startsWith('continues ') => DocSample(
          '$path:$start',
          '${_earlier(samples, marker.substring(10), '$path:$start')}\n$code',
          own: code,
          headings: headings,
        ),
      _ when marker.startsWith('not compiled, ') => DocSample(
          '$path:$start',
          code,
          leftOut: marker.substring(14),
          headings: headings,
        ),
      _ => throw FormatException('$path:$start: unknown marker "$marker"'),
    });
  }
  return samples;
}

/// The newest of [samples] that has [name].
String _earlier(List<DocSample> samples, String name, String place) =>
    samples.reversed
        .firstWhere(
          (sample) => sample.code.contains(name),
          orElse: () => throw FormatException('$place: no sample has "$name"'),
        )
        .code;

const _knownError = 'known_error.dart';

/// Errors and uses of deprecated names, by file.
Map<String, List<String>> _problemsByFile(String output) {
  final problems = <String, List<String>>{};
  for (final line in const LineSplitter().convert(output)) {
    // severity|type|code|path|line|column|length|message
    final parts = line.split('|');
    if (parts.length < 8) continue;
    if (parts[0] != 'ERROR' && !parts[2].startsWith('DEPRECATED')) continue;
    problems
        .putIfAbsent(parts[3].split(RegExp(r'[/\\]')).last, () => <String>[])
        .add(parts.sublist(7).join('|'));
  }
  return problems;
}
