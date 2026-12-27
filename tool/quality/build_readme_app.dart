import 'dart:io';

import 'check_docs.dart' show samplesIn;

/// Makes a new app from the README's own steps, tests it and builds it: what
/// somebody gets who follows the README and nothing else.
///
/// ```shell
/// dart run tool/quality/build_readme_app.dart FOLDER [apk] [ios]
/// ```
///
/// FOLDER must not exist yet. Without a platform the app is only analyzed and
/// tested.
Future<void> main(List<String> arguments) async {
  if (arguments.isEmpty || Directory(arguments.first).existsSync()) {
    stderr.writeln('Name a folder that does not exist yet.');
    exitCode = 64;
    return;
  }
  final package = Directory.current.absolute.path;
  final readme = File('README.md').readAsStringSync();
  final app = Directory(arguments.first).absolute.path;

  Future<void> run(String command, List<String> arguments) async {
    stdout.writeln('\n> $command ${arguments.join(' ')}');
    final process = await Process.start(
      command,
      arguments,
      workingDirectory: app,
      mode: ProcessStartMode.inheritStdio,
    );
    final code = await process.exitCode;
    if (code != 0) exit(code);
  }

  Directory(app).createSync(recursive: true);
  await run('flutter', <String>[
    'create',
    '--platforms=android,ios',
    '--project-name=readme_app',
    '.',
  ]);

  // Installation: the version is not on pub.dev yet, so from this folder.
  await run('flutter', <String>[
    'pub',
    'add',
    'flutter_background_location_tracker:{"path":"$package"}',
  ]);

  // Platform setup: the keys of the README's Info.plist block.
  final info = File('$app/ios/Runner/Info.plist');
  final keys = RegExp(r'^```xml\n([\s\S]*?)^```', multiLine: true)
      .firstMatch(readme)![1]!;
  final plist = info.readAsStringSync();
  final end = plist.lastIndexOf('</dict>');
  info.writeAsStringSync(plist.replaceRange(end, end, keys));

  // Quick start: the complete app.
  final source = samplesIn('README.md', readme)
      .singleWhere((sample) => sample.code.contains(' main() '))
      .code;
  final hasMaterialUi =
      File('$app/pubspec.yaml').readAsStringSync().contains('material_ui:');
  File('$app/lib/main.dart').writeAsStringSync(
    hasMaterialUi
        ? source
        : source.replaceFirst('material_ui/material_ui', 'flutter/material'),
  );
  File('$app/test/widget_test.dart').writeAsStringSync(_test);

  await run('flutter', <String>['analyze', '--no-pub']);
  await run('flutter', <String>['test', '--no-pub']);
  final platforms = arguments.skip(1).toSet();
  if (platforms.contains('apk')) {
    await run('flutter', <String>['build', 'apk', '--debug']);
  }
  if (platforms.contains('ios')) {
    await run('flutter', <String>['build', 'ios', '--debug', '--no-codesign']);
  }
}

/// Taps through the app with a phone that grants what it is asked for.
const _test = '''
import 'package:flutter_background_location_tracker/flutter_background_location_tracker.dart';
import 'package:flutter_background_location_tracker/flutter_background_location_tracker_testing.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:readme_app/main.dart' as readme;

void main() {
  testWidgets('a new install records a route and exports it', (tester) async {
    final phone = FakeTrackingController();
    final ready = phone.currentSession.readiness;
    TrackingReadiness missing(TrackingReadinessAction action) =>
        TrackingReadiness(
          revision: 1,
          permissions: TrackingPermissionFixtures.notDetermined,
          capabilities: ready.capabilities,
          issues: <TrackingReadinessIssue>[
            TrackingReadinessIssue(
              code: action.name,
              action: action,
              blocking: true,
            ),
          ],
          nextAction: action,
        );
    phone
      ..setReadiness(missing(TrackingReadinessAction.requestForegroundLocation))
      ..onSetupStep = (_) => ready;
    addTearDown(phone.dispose);

    await tester.pumpWidget(readme.app(phone));
    expect(find.text('Ready'), findsOneWidget);

    await tester.tap(find.text('Start'));
    await tester.pumpAndSettle();
    expect(find.textContaining('collects your location'), findsOneWidget);
    expect(phone.currentSession.currentTrack, isNull);
    await tester.tap(find.text('Continue'));
    await tester.pumpAndSettle();
    expect(find.text('Recording'), findsOneWidget);

    await tester.tap(find.text('Pause'));
    await tester.pumpAndSettle();
    expect(find.text('Paused'), findsOneWidget);
    await tester.tap(find.text('Resume'));
    await tester.pumpAndSettle();
    phone.setCaptureBlocker(CaptureBlocker.locationServicesDisabled);
    await tester.pumpAndSettle();
    expect(find.text('Waiting for location'), findsOneWidget);
    phone.setCaptureBlocker(null);
    await tester.pumpAndSettle();
    expect(find.text('Recording'), findsOneWidget);

    await tester.tap(find.text('Finish'));
    await tester.pumpAndSettle();
    expect(find.textContaining('Saved '), findsOneWidget);
    expect(find.text('Start'), findsOneWidget);
  });
}
''';
