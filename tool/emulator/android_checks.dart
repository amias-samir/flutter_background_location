import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'play_services_log.dart';

const _usage = '''
Checks on an Android emulator what no unit test can: the phone taking location
away, killing the app and restarting. It installs the test app anew, so it
refuses to run on a phone.

  (cd example && flutter build apk --debug -t integration_test/android_checks_app.dart)
  dart run tool/emulator/android_checks.dart emulator-5554 [check ...]
''';

const _apk = 'example/build/app/outputs/flutter-apk/app-debug.apk';
const _package = 'com.samir.flutter_background_location_example';
const _native = 'com.samir.flutter_background_location';

// The numbers of the notices in RecordingAlert.kt.
const _pausedNotice = 45004;
const _waitingNotice = 45005;
const _fine = 'android.permission.ACCESS_FINE_LOCATION';
const _coarse = 'android.permission.ACCESS_COARSE_LOCATION';
const _background = 'android.permission.ACCESS_BACKGROUND_LOCATION';

/// Each check gets a route that is recording, and ends it.
final _checks = <String, Future<void> Function(_Phone phone)>{
  'activity_readings': _activityReadings,
  'hidden_app': _hiddenApp,
  'location_switch': _locationSwitch,
  'precise_location': _preciseLocation,
  'permission_withdrawn': _permissionWithdrawn,
  'settings_in_background': _settingsInBackground,
  'process_kill': _processKill,
  'killed_while_waiting': _killedWhileWaiting,
  'killed_before_waiting': _killedBeforeWaiting,
  'killed_repeatedly': _killedRepeatedly,
  'app_updated': _appUpdated,
  'reboot': _reboot,
  'reboot_while_waiting': _rebootWhileWaiting,
  'stopped_by_user': _stoppedByUser,
  'stop_in_notification': _stopInNotification,
  'pause_in_notification': _pauseInNotification,
  'waiting_alert': _waitingAlert,
  'pause_at_a_stop': _pauseAtAStop,
  'export_name_taken': _exportNameTaken,
  'phone_may_sleep': _phoneMaySleep,
};

/// Takes a quarter of an hour, so it runs only when it is named.
const _onlyWhenNamed = <String>{'phone_may_sleep'};

/// What Play services tell about the movement reaches the route, also after
/// the app was killed. Nothing else would show that it no longer does.
Future<void> _activityReadings(_Phone phone) async {
  Future<int> readings({required int after}) async {
    final app = await phone.until(
      'an activity reading after $after others',
      (app) => (app['readings'] as int? ?? 0) > after,
    );
    return app['readings']! as int;
  }

  final before = await readings(after: 0);
  await phone.kill();
  await phone.untilServiceIsBack();
  await phone.launch();
  await readings(after: before);
}

/// While nobody looks at the app its fixes may be held back for 30 s, and for
/// 5 s again when it is opened. Opening and pausing fetch those still held
/// back. How long Play services really wait is theirs to decide: the slim images
/// always wait half a minute, Android 7's sometimes only ten seconds.
Future<void> _hiddenApp(_Phone phone) async {
  Future<int> longestWait({required int seconds}) async {
    var accepted = -1;
    var longest = 0;
    final since = Stopwatch()..start();
    final limit = Stopwatch()..start();
    while (limit.elapsed.inSeconds < seconds) {
      final now = (await phone.state())?['accepted'] as int? ?? accepted;
      if (now != accepted) {
        accepted = now;
        since.reset();
      }
      longest = max(longest, since.elapsed.inSeconds);
      await Future<void>.delayed(const Duration(milliseconds: 500));
    }
    return longest;
  }

  Future<void> isWhole(String when) async {
    final gap = (await phone.state())!['recentGap']! as int;
    if (gap > 12) throw _Failure('$when, the route has a gap of $gap s');
  }

  await phone.shell('input keyevent KEYCODE_HOME');
  await phone.untilAsked(holdBack: 30);
  final hidden = await longestWait(seconds: 80);
  if (hidden > 40) {
    throw _Failure('hidden, the longest wait for a fix was $hidden s');
  }
  await isWhole('hidden');
  await phone.launch();
  await phone.untilAsked(holdBack: 5);
  await Future<void>.delayed(const Duration(seconds: 15));
  await isWhole('opened');
  await phone.shell('input keyevent KEYCODE_HOME');
  await Future<void>.delayed(const Duration(seconds: 35));
  // On the phone's clock, which its fixes have too.
  final pausedAt = int.parse(await phone.shell('date +%s'));
  await phone.command('pause');
  final paused = await phone.until(
    'the route is paused',
    (app) => app['status'] == 'paused' && app['unsaved'] == 0,
  );
  final missing = pausedAt - (paused['newestFixAt']! as int);
  if (missing > 10) {
    throw _Failure('the newest fix is from $missing s before the pause');
  }
  await phone.launch();
  await phone.command('resume');
  await phone.recordsOn(from: paused, segments: 2);
  await phone.untilAsked(holdBack: 5);
  await phone.nothingUncovered();
}

/// Once the phone has proved for ten minutes that it wakes in time, the
/// package lets it sleep between two deliveries.
Future<void> _phoneMaySleep(_Phone phone) async {
  Future<double> held({required int seconds}) async {
    var seen = 0;
    var looks = 0;
    final limit = Stopwatch()..start();
    while (limit.elapsed.inSeconds < seconds) {
      final locks = await phone.shell('dumpsys power');
      if (locks.contains(RegExp('PARTIAL_WAKE_LOCK .*active_capture'))) {
        seen += 1;
      }
      looks += 1;
      await Future<void>.delayed(const Duration(seconds: 1));
    }
    return seen / looks;
  }

  final before = (await phone.state())!;
  await phone.shell('input keyevent KEYCODE_HOME');
  final proving = await held(seconds: 20);
  if (proving < 1) {
    throw _Failure('the lock was let go before the phone proved itself');
  }
  await Future<void>.delayed(const Duration(minutes: 11));
  final released = await held(seconds: 90);
  if (released > 0.5) {
    throw _Failure('the lock is still held ${(released * 100).round()} % '
        'of the time');
  }
  await phone.launch();
  await phone.recordsOn(from: before, segments: 1);
  await phone.nothingUncovered();
}

/// Location off: the route waits, says why and goes on by itself.
Future<void> _locationSwitch(_Phone phone) async {
  await phone.setLocation(on: false);
  final waiting = await phone.untilWaiting();
  _expect('lifecycle', waiting['lifecycle'], 'tracking');
  _expect('recording', waiting['recording'], false);
  _expect('canPause', waiting['canPause'], true);
  _expect('canComplete', waiting['canComplete'], true);
  await phone.untilNotification('Not recording');
  await phone.ridesOn();
  await phone.setLocation(on: true);
  await phone.recordsOn(from: waiting, segments: 2);
}

/// Precise location off, which also ends the app's process.
Future<void> _preciseLocation(_Phone phone) async {
  await phone.shell('pm revoke $_package $_fine');
  await Future<void>.delayed(const Duration(seconds: 5));
  await phone.launch();
  final waiting = await phone.until(
    'the route waits for precise location',
    (app) => app['blocker'] == 'precise_location_required',
  );
  _expect('lifecycle', waiting['lifecycle'], 'tracking');
  _expect('status', waiting['status'], 'active');
  await phone.untilNotification('Not recording');
  await phone.shell('pm grant $_package $_fine');
  await phone.recordsOn(from: waiting, segments: 2);
}

/// The app may not use the location at all any more, which ends its process.
Future<void> _permissionWithdrawn(_Phone phone) async {
  final before = (await phone.state())!;
  final permissions = <String>[
    if (phone.api >= 29) _background,
    _fine,
    _coarse,
  ];
  for (final permission in permissions) {
    await phone.shell('pm revoke $_package $permission');
  }
  await Future<void>.delayed(const Duration(seconds: 5));
  await phone.launch();
  final waiting = await phone.until(
    'the route waits for the permission',
    (app) => app['blocker'] == 'foreground_location_required',
  );
  _expect('lifecycle', waiting['lifecycle'], 'tracking');
  _expect('canComplete', waiting['canComplete'], true);
  await phone.untilNotification('Not recording');
  for (final permission in permissions.reversed) {
    await phone.shell('pm grant $_package $permission');
  }
  await phone.recordsOn(from: before, segments: 2);
}

/// New settings while the app is not on the screen, where Android 12 and
/// later refuse to start a service: the route records on without a break.
Future<void> _settingsInBackground(_Phone phone) async {
  await phone.shell('input keyevent KEYCODE_HOME');
  await Future<void>.delayed(const Duration(seconds: 15));
  await phone.command('settings');
  final changed = (await phone.state())!;
  _expect('accuracy', changed['accuracy'], 'medium');
  await phone.recordsOn(from: changed, segments: 1);
}

/// The system kills the app: the phone records on without it.
Future<void> _processKill(_Phone phone) async {
  final before = await phone.state();
  await phone.kill();
  await phone.untilServiceIsBack();
  await Future<void>.delayed(const Duration(seconds: 15));
  await phone.launch();
  await phone.recordsOnAfterRestart(from: before!);
}

/// Killed while the route waits for the location switch: it waits on.
Future<void> _killedWhileWaiting(_Phone phone) async {
  await phone.setLocation(on: false);
  final waiting = await phone.untilWaiting();
  await phone.kill();
  await phone.untilServiceIsBack();
  await phone.untilNotification('Not recording');
  await phone.ridesOn();
  await phone.setLocation(on: true);
  await phone.untilNotification('Moving');
  await phone.launch();
  await phone.recordsOn(from: waiting, segments: 2);
}

/// Killed while it records, then Location off and on: the notification of the
/// service Android started again says why nothing is recorded, and stops
/// saying so.
Future<void> _killedBeforeWaiting(_Phone phone) async {
  final before = (await phone.state())!;
  await phone.kill();
  await phone.untilServiceIsBack();
  await Future<void>.delayed(const Duration(seconds: 15));
  await phone.setLocation(on: false);
  await phone.untilNotification('Not recording');
  await phone.ridesOn();
  await phone.setLocation(on: true);
  await phone.untilNotification('Moving');
  await phone.launch();
  await phone.recordsOnAfterRestart(from: before, captures: 3);
}

/// Killed again and again: Android waits longer each time before it starts the
/// service again, in the end about a minute. An activity reading ends the wait,
/// but would make Android 12 and 13 forget the restart.
Future<void> _killedRepeatedly(_Phone phone) async {
  final before = (await phone.state())!;
  for (var kill = 0; kill < 4; kill += 1) {
    await phone.kill();
    await phone.untilServiceIsBack();
  }
  await Future<void>.delayed(const Duration(seconds: 15));
  await phone.launch();
  await phone.recordsOn(from: before);
}

/// An update of the app, as a store installs it: the route goes on before
/// anyone opens the app.
Future<void> _appUpdated(_Phone phone) async {
  final before = await phone.state();
  await phone.shell('input keyevent KEYCODE_HOME');
  await phone.update();
  await phone.untilServiceIsBack();
  await Future<void>.delayed(const Duration(seconds: 15));
  await phone.launch();
  await phone.recordsOnAfterRestart(from: before!);
}

/// A restart of the phone: the route goes on before anyone opens the app.
Future<void> _reboot(_Phone phone) async {
  final before = await phone.state();
  await phone.reboot();
  await phone.untilServiceIsBack();
  await Future<void>.delayed(const Duration(seconds: 15));
  await phone.launch();
  await phone.recordsOnAfterRestart(from: before!);
}

/// The same with location off: the route waits after the restart as well.
/// From Android 14 on no location service may start then, so the user is
/// asked to go on.
Future<void> _rebootWhileWaiting(_Phone phone) async {
  await phone.setLocation(on: false);
  final waiting = await phone.untilWaiting();
  await phone.reboot();
  if (phone.api >= 34) {
    await phone.untilNotification('Recording stopped');
    await phone.setLocation(on: true);
    await phone.launch();
    return phone.resumeInterrupted();
  }
  await phone.untilServiceIsBack();
  await phone.untilNotification('Not recording');
  await phone.setLocation(on: true);
  await Future<void>.delayed(const Duration(seconds: 15));
  await phone.launch();
  await phone.recordsOn(from: waiting, segments: 2);
}

/// "Stop" in Android's list of running apps is the user's own: nothing starts
/// again until they open the app.
Future<void> _stoppedByUser(_Phone phone) async {
  if (phone.api < 33) throw const _Skipped('Android 13 or later');
  await phone.shell('cmd activity stop-app $_package');
  await Future<void>.delayed(const Duration(seconds: 20));
  _expect('service', await phone.service(), null);
  if (phone.isRoot) {
    // The alarm of the package's watchdog, which survives the stop.
    await phone.shell(
      'am broadcast -n $_package/$_native.CaptureWatchdogReceiver',
    );
    await phone.untilNotification('Recording stopped');
    _expect('service', await phone.service(), null);
  }
  await phone.launch();
  await phone.resumeInterrupted();
}

/// "Stop" in the notification while the app is closed, and the app opened
/// right after it: the route ends whole, and the next one can start.
Future<void> _stopInNotification(_Phone phone) async {
  if (!phone.isRoot) throw const _Skipped('an image with root access');
  final before = (await phone.state())!;
  await phone.kill();
  await phone.untilServiceIsBack();
  await Future<void>.delayed(const Duration(seconds: 15));
  // On the phone's clock, which its fixes have too.
  final stoppedAt = int.parse(await phone.shell('date +%s'));
  await phone.shell(
    'am startservice -n $_package/$_native.LocationTrackingService '
    '-a $_native.action.STOP --es command_source notification '
    '--es action_reason notification_stopped '
    '--es stop_reason notification_stopped',
  );
  await phone.launch();
  final app = await phone.until(
    'the route is complete',
    (app) => app['status'] == 'completed' && app['unsaved'] == 0,
  );
  _expect('route', app['route'], before['route']);
  _expect('issues', '${app['issues']}', '[]');
  // A fix every 5 s, and stopping fetches those Android still holds back.
  final silence = stoppedAt - (app['newestFixAt']! as int);
  if (silence > 10) {
    throw _Failure('the newest fix is from $silence s before the stop');
  }
  await phone.startRoute();
}

/// "Pause" in the notification takes the notification away with it: a notice
/// says that a route waits to be resumed, until it is.
Future<void> _pauseInNotification(_Phone phone) async {
  if (!phone.isRoot) throw const _Skipped('an image with root access');
  await phone.shell('input keyevent KEYCODE_HOME');
  await phone.shell(
    'am startservice -n $_package/$_native.LocationTrackingService '
    '-a $_native.action.PAUSE --es command_source notification '
    '--es action_reason notification_paused',
  );
  await phone.untilAlert(_pausedNotice, 'Recording paused');
  await phone.launch();
  await phone.until(
    'the route is paused',
    (app) => app['status'] == 'paused' && app['canResume'] == true,
  );
  await phone.command('resume');
  await phone.until('it records again', (app) => app['recording'] == true);
  await phone.untilAlert(_pausedNotice, 'Recording paused', shown: false);
}

/// Location goes off while nobody looks at the app: the recording
/// notification only changes its text, so a notice with a sound says it too,
/// and goes when recording continues.
Future<void> _waitingAlert(_Phone phone) async {
  await phone.shell('input keyevent KEYCODE_HOME');
  await Future<void>.delayed(const Duration(seconds: 3));
  await phone.setLocation(on: false);
  await phone.untilWaiting();
  await phone.untilAlert(_waitingNotice, 'Not recording');
  await phone.setLocation(on: true);
  await phone.until(
    'it records again',
    (app) => app['recording'] == true && app['blocker'] == null,
  );
  await phone.untilAlert(_waitingNotice, 'Not recording', shown: false);

  // The other order: the screen that goes dark is often what makes it wait.
  await phone.launch();
  await phone.shell(
    '${phone.locationCommand(on: false)}; input keyevent KEYCODE_HOME',
  );
  await phone.untilWaiting();
  await phone.untilAlert(_waitingNotice, 'Not recording');
  await phone.setLocation(on: true);
  await phone.until(
    'it records once more',
    (app) => app['recording'] == true && app['blocker'] == null,
  );
  await phone.untilAlert(_waitingNotice, 'Not recording', shown: false);
}

/// A phone that lies still delivers no fix, so before a pause ends the
/// recording Android asks for one more: the stop then lasts until the pause.
Future<void> _pauseAtAStop(_Phone phone) async {
  phone.rides = false;
  try {
    final still = await phone.until(
      'the phone lies still and delivers nothing',
      (app) =>
          app['recording'] == true &&
          app['unsaved'] == 0 &&
          (app['writtenAt']! as int) - (app['newestStoredAt'] as int? ?? 0) >
              45,
      seconds: 420,
    );
    final earlier = <String>{
      for (final request in await phone.singleFixRequests()) request.id,
    };
    final pausedAt = int.parse(await phone.shell('date +%s'));
    final pausing = Stopwatch()..start();
    await phone.command('pause');
    pausing.stop();
    final app = await phone.until(
      'the route is paused',
      (app) => app['status'] == 'paused' && app['unsaved'] == 0,
    );
    final before = pausedAt - (app['newestStoredAt']! as int);
    if (before > 5) {
      // At once: the service asked for none. After 3 s: nobody answered.
      // Another fix than before: the answer has an old time.
      final another = app['newestStoredAt'] != still['newestStoredAt'];
      final asked = <Duration>[
        for (final request in await phone.singleFixRequests())
          if (!earlier.contains(request.id) && !request.isProbe)
            request.lasted ?? Duration.zero,
      ];
      // Play services of 2021, which Android 12's image has, take 1.6 to 3.3 s
      // for one position while GPS runs every second, and longer at a stop.
      // A pause has 3 s. There it is enough that the service asked and gave
      // them that time; every other version must answer.
      final unanswered = !phone.mayHoldBack &&
          !another &&
          asked.any((time) => time >= const Duration(milliseconds: 2500));
      if (unanswered) {
        stdout.writeln('note     pause_at_a_stop: these old Play services did '
            'not answer within ${asked.last.inMilliseconds} ms');
      } else {
        throw _Failure('the newest fix is from $before s before the pause, '
            'which took ${pausing.elapsedMilliseconds} ms and stored '
            '${another ? 'another' : 'no other'} fix; requests for a last one: '
            '$asked\n  ${await phone.whatPlayServicesDid()}');
      }
    }
  } finally {
    phone.rides = true;
  }
  await phone.command('resume');
  await phone.until('it records again', (app) => app['recording'] == true);
}

/// The name of an export is taken by a file that is not the app's, as after
/// the app was installed anew: the export tells the name the system gave it,
/// and a file the app may no longer delete is not said to be deleted.
Future<void> _exportNameTaken(_Phone phone) async {
  if (phone.api < 30) throw const _Skipped('Android 11 or later');
  const folder = '/sdcard/Download/flutter_background_location';
  Future<Set<String>> files() async => (await phone.shell('ls -1 $folder'))
      .split('\n')
      .map((name) => name.trim())
      .where((name) => name.isNotEmpty)
      .toSet();
  // Written by the shell, which is another app to Android.
  Future<void> foreign(List<String> names) => phone.shell(
        <String>[
          'mkdir -p $folder',
          for (final name in names)
            'rm -f "$folder/$name"; echo x > "$folder/$name"',
        ].join('; '),
      );

  await phone.completeRoute();
  // Android does not note in its list of files what root does to one: a file
  // the shell put in the place of an export would still be the app's.
  await phone.root(on: false);
  await phone.shell('rm -rf $folder');
  try {
    const taken = <String>['checks.gpx', 'checks.geojson'];
    await foreign(taken);
    final names = ((await phone.command('export'))['exports']! as List)
        .cast<String>()
        .toSet();
    if (names.length != 2 || names.any(taken.contains)) {
      throw _Failure('the exports are said to be $names beside $taken');
    }
    // Some phones number a taken name behind its extension.
    if (names.any((name) => !RegExp(r'\.(gpx|geojson)$').hasMatch(name))) {
      throw _Failure('an export lost its extension: $names');
    }
    _expect('files', '${(await files()).toList()..sort()}',
        '${<String>[...taken, ...names]..sort()}');
    await phone.command('deleteExport');
    _expect('files after a delete', (await files()).length, 3);
    _expect('foreign files', (await files()).containsAll(taken), true);

    // Two at once: the second does not see the first until it is published.
    final both =
        ((await phone.command('exportTwice'))['exports']! as List).toSet();
    if (both.length != 2 || both.any((name) => !'$name'.endsWith('.gpx'))) {
      throw _Failure('two exports at once are said to be $both');
    }
    _expect('both files', (await files()).containsAll(both), true);
    // The user renames one of them: it still is the app's export.
    await phone.shell('mv "$folder/${both.first}" "$folder/by hand.gpx"');
    _expect('renamed', (await files()).contains('by hand.gpx'), true);
    await phone.command('deleteTwice');
    _expect(
      'exports after both were deleted',
      (await files()).intersection(<Object?>{...both, 'by hand.gpx'}).length,
      0,
    );

    // The app's own files become files of another app.
    await phone.command('export');
    final mine = await files()
      ..removeAll(taken);
    await foreign(mine.toList());
    _expect(
      'erase with files of another app',
      (await phone.command('erase'))['erased'],
      'partial',
    );
    _expect('files kept', (await files()).containsAll(mine), true);
    await phone.shell('rm -rf $folder');
    _expect(
      'erase once they are gone',
      (await phone.command('erase'))['erased'],
      'completed',
    );
  } finally {
    await phone.shell('rm -rf $folder');
    await phone.root(on: true);
  }
  await phone.startRoute();
}

Future<void> main(List<String> arguments) async {
  final serial = arguments.firstOrNull ?? '';
  final chosen = arguments.skip(1).toSet();
  if (!serial.startsWith('emulator-') ||
      chosen.any((name) => !_checks.containsKey(name)) ||
      !File(_apk).existsSync()) {
    stderr.writeln('$_usage\nChecks: ${_checks.keys.join(', ')}');
    exitCode = 64;
    return;
  }
  final phone = _Phone(serial);
  await phone.prepare();
  final position = phone.moveOn();
  stdout.writeln('Android API ${phone.api}${phone.isRoot ? ', root' : ''}');
  var failed = 0;
  for (final MapEntry(key: name, value: check) in _checks.entries) {
    if (chosen.isEmpty
        ? _onlyWhenNamed.contains(name)
        : !chosen.contains(name)) {
      continue;
    }
    final time = Stopwatch()..start();
    try {
      await phone.startRoute();
      await check(phone);
      await phone.completeRoute();
      stdout.writeln('ok       $name (${time.elapsed.inSeconds} s)');
    } on _Skipped catch (reason) {
      await phone.completeRoute();
      stdout.writeln('skipped  $name: needs ${reason.need}');
    } on Object catch (error) {
      failed += 1;
      stdout
        ..writeln('FAILED   $name (${time.elapsed.inSeconds} s): $error')
        ..writeln('  the app shows ${jsonEncode(await phone.state())}')
        ..writeln('  ${await phone.howItRuns()}');
      await phone.install();
    }
  }
  position.cancel();
  phone.close();
  if (failed > 0) exitCode = 1;
}

void _expect(String what, Object? actual, Object? expected) {
  if (actual != expected) {
    throw _Failure('$what is $actual instead of $expected');
  }
}

final class _Failure implements Exception {
  const _Failure(this.message);
  final String message;
  @override
  String toString() => message;
}

final class _Skipped implements Exception {
  const _Skipped(this.need);
  final String need;
}

typedef _State = Map<String, Object?>;

/// An emulator with the test app.
final class _Phone {
  _Phone(this.serial);

  final String serial;
  late final int api;
  late final bool isRoot;

  /// Whether Play services may be asked to hold back fixes. Those of Android
  /// 12's image would hand over only the newest one.
  late final bool mayHoldBack;
  late final Socket _console;
  var _commands = 0;

  /// Whether the phone moves; while it does not, it lies on a table.
  bool rides = true;

  Future<String> adb(List<String> arguments) async {
    final result =
        await Process.run('adb', <String>['-s', serial, ...arguments]);
    return '${result.stdout}${result.stderr}'.trim();
  }

  Future<String> shell(String command) => adb(<String>['shell', command]);

  Future<String> _inApp(String command) =>
      shell('run-as $_package sh -c \'$command\'');

  Future<void> prepare() async {
    await _untilConnected();
    await _openConsole();
    await adb(<String>['root']);
    await _untilConnected();
    await _untilBooted();
    api = int.parse(await shell('getprop ro.build.version.sdk'));
    isRoot = (await shell('id -u')) == '0';
    final services = await shell('dumpsys package com.google.android.gms');
    final version = RegExp(r'versionCode=(\d+)').firstMatch(services)?.group(1);
    mayHoldBack = api < 31 || int.parse(version ?? '0') >= 230000000;
    // Soon after the first boot Play services restart themselves and lose what
    // apps asked for; the package asks again after five minutes. On Android 12
    // they then drop every position, because that image's GPS uses the wrong
    // clock, until Location is switched off and on.
    stdout.writeln('waiting for Play services to settle');
    while (await _uptime() < const Duration(minutes: 3)) {
      await Future<void>.delayed(const Duration(seconds: 2));
    }
    await setLocation(on: false);
    await install();
  }

  /// The console of the emulator itself, which stays open when its phone
  /// restarts. `adb emu` would start a program for every movement.
  Future<void> _openConsole() async {
    final home = Platform.environment['HOME'] ??
        Platform.environment['USERPROFILE'] ??
        '';
    final token = File('$home/.emulator_console_auth_token');
    _console =
        await Socket.connect('localhost', int.parse(serial.split('-').last))
          ..listen((_) {});
    if (token.existsSync()) {
      _console.writeln('auth ${token.readAsStringSync().trim()}');
    }
  }

  void close() => _console.destroy();

  Future<Duration> _uptime() async {
    final seconds = (await shell('cat /proc/uptime')).split('.').first;
    return Duration(seconds: int.tryParse(seconds) ?? 0);
  }

  Future<void> install() async {
    await setLocation(on: true);
    await adb(<String>['uninstall', _package]);
    await _install('-g');
  }

  /// Puts the app over itself, which ends its process.
  Future<void> update() => _install('-r');

  Future<void> _install(String option) async {
    final result = await adb(<String>['install', option, _apk]);
    if (!result.contains('Success')) throw _Failure('install: $result');
  }

  /// Rides along at 12 m/s until cancelled, and shakes: an emulator lies
  /// still, and activity recognition would say so against every position.
  Timer moveOn() {
    // In knots, which Android 7's emulated GPS takes for metres per second.
    final speed = (api < 28 ? 12 : 12 * 1.944).toStringAsFixed(1);
    final random = Random(1);
    double jolt(double most) => (random.nextDouble() * 2 - 1) * most;
    var latitude = 27.0;
    var ticks = 0;
    return Timer.periodic(const Duration(milliseconds: 200), (_) {
      if (ticks % 5 == 0) {
        if (rides) latitude += 12 / 111320;
        _console.writeln('geo fix 85.0 ${latitude.toStringAsFixed(7)} '
            '100 10 ${rides ? speed : '0.0'}');
      }
      ticks += 1;
      final shake = <double>[
        if (rides) ...<double>[
          jolt(2),
          9.8 + jolt(3),
          jolt(2)
        ] else ...<double>[
          0,
          9.8,
          0
        ],
      ].map((force) => force.toStringAsFixed(2)).join(':');
      _console.writeln('sensor set acceleration $shake');
    });
  }

  Future<void> setLocation({required bool on}) =>
      shell(locationCommand(on: on));

  /// What switches Location [on] or off on this version of Android.
  String locationCommand({required bool on}) {
    if (api >= 30) return 'cmd location set-location-enabled $on';
    if (api >= 28) return 'settings put secure location_mode ${on ? 3 : 0}';
    // A list of what may be used, instead of one switch.
    return <String>[
      for (final source in const <String>['gps', 'network'])
        'settings put secure location_providers_allowed '
            '${on ? '+' : '-'}$source',
    ].join('; ');
  }

  Future<int?> pid() async {
    // Android 7 lists only the shell's own processes without -A, later ones
    // refuse nothing.
    final processes = await shell('ps -A 2>/dev/null; ps');
    for (final line in processes.split('\n')) {
      final columns = line.trim().split(RegExp(r'\s+'));
      if (columns.last == _package) return int.tryParse(columns[1]);
    }
    return null;
  }

  /// Ends the process as the system does when memory is short.
  Future<void> kill() async {
    await shell('input keyevent KEYCODE_HOME');
    await Future<void>.delayed(const Duration(seconds: 2));
    final id = await pid();
    if (id == null) throw const _Failure('the app does not run');
    await (isRoot ? shell('kill -9 $id') : _inApp('kill -9 $id'));
    await Future<void>.delayed(const Duration(milliseconds: 500));
    if (await pid() == id) throw const _Failure('the app survived kill -9');
  }

  Future<void> reboot() async {
    const bootId = 'cat /proc/sys/kernel/random/boot_id';
    final before = await shell(bootId);
    // Android saves some changes up to ten seconds late, such as a setting or
    // that a new app was opened, and an emulator restarts without waiting.
    await Future<void>.delayed(const Duration(seconds: 11));
    await shell('sync');
    await adb(<String>['reboot']);
    final limit = Stopwatch()..start();
    while (true) {
      await Future<void>.delayed(const Duration(seconds: 2));
      final now = await shell(bootId);
      if (RegExp(r'^[0-9a-f-]{36}$').hasMatch(now) && now != before) break;
      if (limit.elapsed.inMinutes >= 5) {
        throw const _Failure('the emulator did not come back');
      }
    }
    if (isRoot) {
      await adb(<String>['root']);
      await _untilConnected();
    }
    await _untilBooted();
  }

  /// Gives up root access for a while, on an image that has it.
  Future<void> root({required bool on}) async {
    if (!isRoot) return;
    final limit = Stopwatch()..start();
    do {
      if (limit.elapsed.inMinutes >= 1) {
        throw _Failure('adb does not change to ${on ? 'root' : 'the shell'}');
      }
      await adb(<String>[if (on) 'root' else 'unroot']);
      await _untilConnected();
    } while ((await shell('id -u') == '0') != on);
  }

  /// Waits until adb reaches the emulator, also after it changed to root.
  Future<void> _untilConnected() async {
    final limit = Stopwatch()..start();
    do {
      if (limit.elapsed.inMinutes >= 3) {
        throw _Failure('adb does not reach $serial');
      }
      await Future<void>.delayed(const Duration(seconds: 1));
    } while (await adb(<String>['get-state']) != 'device');
  }

  Future<void> _untilBooted() async {
    final limit = Stopwatch()..start();
    while (await shell('getprop sys.boot_completed') != '1') {
      if (limit.elapsed.inMinutes >= 5) {
        throw const _Failure('the emulator did not finish starting');
      }
      await Future<void>.delayed(const Duration(seconds: 1));
    }
  }

  /// The service as Android lists it: null when there is none, false while
  /// Android waits before it starts it again.
  Future<bool?> service() async {
    final services = await shell('dumpsys activity services $_package');
    if (!services.contains('LocationTrackingService')) return null;
    return services.contains('app=ProcessRecord');
  }

  /// Waits until the app has one request at Play services, which may hold
  /// back fixes for that many seconds.
  Future<void> untilAsked({required int holdBack}) async {
    final expected = mayHoldBack ? holdBack : 0;
    var requests = <int>[];
    try {
      await _wait('one request', () async {
        requests = await _requests();
        return requests.length == 1 && requests.single == expected;
      });
    } on _Failure {
      throw _Failure('the app asks Play services for fixes held back '
          '$requests s instead of [$expected]');
    }
  }

  /// How long each request of the app lets Play services hold back fixes.
  Future<List<int>> _requests() async {
    final state = await _playServices();
    final request = api < 28
        ? RegExp(
            r'Request\[PRIORITY_\w+ requested=\d+ms fastest=\d+ms'
            '(?: maxWait=(\\d+)000ms)?\\].*:$_package\\]',
          )
        : RegExp(
            '^\\s*\\d+/$_package/\\w+ '
            r'\(\w+\) Request\[@\w+(?:/(\d+)s)?',
            multiLine: true,
          );
    return <int>[
      for (final match in request.allMatches(state))
        int.parse(match.group(1) ?? '0'),
    ];
  }

  Future<String> _playServices() => shell(
        'dumpsys activity service com.google.android.gms/'
        'com.google.android.location.internal.GoogleLocationManagerService',
      );

  /// The app's requests for one position that Play services still remember.
  /// Android 7's version writes no such log.
  Future<List<SingleFixRequest>> singleFixRequests() async =>
      singleFixRequestsIn(await _playServices(), _package);

  /// The app's latest requests as Play services logged them, and the phone's
  /// time.
  Future<String> whatPlayServicesDid() async {
    final log = (await _playServices())
        .split('\n')
        .where(
          (line) =>
              line.contains('client ') && line.contains('/$_package/') ||
              line.contains('engine request = '),
        )
        .toList();
    return <String>[
      'now ${await shell('date +%H:%M:%S')}',
      ...log.skip(max(0, log.length - 40)),
    ].join('\n  ');
  }

  Future<void> untilServiceIsBack() =>
      _wait('the service is back', () async => await service() ?? false);

  Future<void> untilNotification(String text) => _wait(
        'the notification "$text"',
        () async => (await _notices(text)).isNotEmpty,
      );

  /// The notifications of the app that say [text]. Only what a notification
  /// shows counts: Android lists the names of the channels too, and the one
  /// for alerts is named "Recording stopped".
  Future<List<String>> _notices(String text) async => <String>[
        for (final item in (await shell('dumpsys notification --noredact'))
            .split('NotificationRecord(')
            .skip(1))
          if (item.contains(_package) &&
              item.split('\n').any(
                    (line) =>
                        RegExp(r'^\s*(extras=\{)?\s*android\.')
                            .hasMatch(line) &&
                        line.contains(text),
                  ))
            item,
      ];

  /// Waits until the notice with the number [id] and [text] is [shown], or
  /// gone. Not by its channel: Android 7 has none.
  Future<void> untilAlert(int id, String text, {bool shown = true}) => _wait(
        'the notice "$text" is ${shown ? 'shown' : 'gone'}',
        () async =>
            (await _notices(text)).any((item) => item.contains(' id=$id ')) ==
            shown,
      );

  /// What the app wrote last, or null when nothing can be read.
  Future<_State?> state() async {
    try {
      final text = await _inApp('cat files/checks_state.json');
      return (jsonDecode(text) as Map).cast<String, Object?>();
    } on FormatException {
      return null;
    }
  }

  Future<_State> until(
    String what,
    bool Function(_State app) test, {
    int seconds = 120,
  }) async {
    late _State seen;
    await _wait(
      what,
      () async {
        final app = await state();
        if (app == null || !test(app)) return false;
        seen = app;
        return true;
      },
      seconds: seconds,
    );
    return seen;
  }

  /// What tells a waiting app from one that no longer runs: the state it wrote
  /// last stays there.
  Future<String> howItRuns() async {
    final id = await pid();
    final written = (await state())?['writtenAt'] as int?;
    final now = int.tryParse(await shell('date +%s'));
    final granted = RegExp(r'permission\.ACCESS_(\w+)_LOCATION: granted=(\w+)')
        .allMatches(await shell('dumpsys package $_package'))
        .map((match) => '${match.group(1)} ${match.group(2)}')
        .toSet();
    final ends = RegExp(
      r'reason=\d+ \(([^)]*)\).*?description=([^\n]*?) state=',
      dotAll: true,
    )
        .allMatches(await shell('dumpsys activity exit-info $_package'))
        .take(3)
        .map((end) => '${end.group(1)}: ${end.group(2)}');
    return <String>[
      'process $id, service ${await service()}, state written '
          '${written == null || now == null ? '?' : now - written} s ago',
      'permissions: ${granted.join(', ')}',
      'ended before by: ${ends.join('; ')}',
      await shell('logcat -d -b crash -t 25'),
      if (id != null) await shell('logcat -d --pid=$id -t 40'),
    ].join('\n  ');
  }

  Future<_State> untilWaiting() => until(
        'the route waits for the location switch',
        (app) => app['blocker'] == 'location_services_disabled',
      );

  Future<void> _wait(
    String what,
    Future<bool> Function() test, {
    int seconds = 120,
  }) async {
    final limit = Stopwatch()..start();
    while (!await test()) {
      if (limit.elapsed.inSeconds >= seconds) {
        throw _Failure('$what: not within $seconds s');
      }
      await Future<void>.delayed(const Duration(milliseconds: 500));
    }
  }

  /// Opens the app and waits until it shows its state.
  Future<void> launch() async {
    await _inApp('rm -f files/checks_state.json');
    await shell('am start -W -n $_package/.MainActivity');
    await until('the app opens', (app) => true);
  }

  /// Runs [name] in the app and returns what the app shows after it.
  Future<_State> command(String name) async {
    _commands += 1;
    final line = '$name $_commands';
    await _inApp('echo $line > files/checks_command');
    final app = await until('$name is done', (app) => app['command'] == line);
    if (app['error'] != null) throw _Failure('$name: ${app['error']}');
    return app;
  }

  Future<void> startRoute() async {
    await launch();
    await command('start');
    await until(
      'the route records',
      (app) => app['recording'] == true && (app['accepted']! as int) >= 3,
    );
  }

  /// Goes on with a route that ended without the user.
  Future<void> resumeInterrupted() async {
    await until(
      'the route can be resumed',
      (app) => app['status'] == 'interrupted' && app['canResume'] == true,
    );
    await command('resume');
    await until('it records again', (app) => app['recording'] == true);
  }

  /// Waits until the route of [from] has grown by itself, in [segments].
  Future<_State> recordsOn({
    required _State from,
    int? segments,
    int captures = 1,
  }) async {
    final parts = segments == null ? '' : ' in $segments parts';
    final app = await until(
      'the route goes on by itself$parts',
      (app) =>
          app['recording'] == true &&
          app['unsaved'] == 0 &&
          (app['accepted'] as int? ?? 0) > (from['accepted']! as int) + 2 &&
          (app['captures'] as int? ?? 0) >= captures &&
          (app['segments'] as int? ?? 0) >= (segments ?? 0),
    );
    _expect('route', app['route'], from['route']);
    if (segments != null) _expect('segments', app['segments'], segments);
    if ((app['seenStatuses']! as List).contains('interrupted')) {
      throw const _Failure('the route was marked as interrupted');
    }
    return app;
  }

  /// The same after the app was killed, which makes a new capture and so a new
  /// part. Android is back within seconds, and shaken like this an emulator
  /// sometimes seems to lie still: a first fix near the last one was then held
  /// back as one of a stop, which rightly goes on in the same part.
  Future<void> recordsOnAfterRestart({
    required _State from,
    int captures = 2,
  }) async {
    final app = await recordsOn(from: from, captures: captures);
    final parts = app['segments']! as int;
    if (parts == captures) return;
    if (app['held'] == 0 || parts != captures - 1) {
      throw _Failure('segments is $parts instead of $captures');
    }
  }

  /// Everything the package did while it recorded kept the phone awake for
  /// it. Work that did not would be put off on a phone that sleeps.
  ///
  /// The phone saves its counts once a minute. So this waits until the report
  /// lists more recording time than at first: a report without a day, or one
  /// from before the last step of the check, would prove nothing.
  Future<void> nothingUncovered() async {
    int recorded(_State app) => app['recordedMs'] as int? ?? 0;
    var app = await command('report');
    final first = recorded(app);
    final limit = Stopwatch()..start();
    while (recorded(app) <= first) {
      if (limit.elapsed.inSeconds >= 150) {
        throw _Failure('the support report counts no recording time: '
            '${recorded(app)} ms after 150 s, $first ms before');
      }
      await Future<void>.delayed(const Duration(seconds: 5));
      app = await command('report');
    }
    final uncovered = app['uncoveredWork'];
    if (uncovered != 0) {
      throw _Failure('work ran without keeping the phone awake: $uncovered');
    }
  }

  /// Rides far enough that no fix can be at the place of the last one.
  Future<void> ridesOn() => Future<void>.delayed(const Duration(seconds: 12));

  Future<void> completeRoute() async {
    await setLocation(on: true);
    await command('complete');
    final app = await until(
      'the route is complete',
      (app) => app['status'] == 'completed' && app['unsaved'] == 0,
    );
    if ((app['issues']! as List).contains('fixes_missing')) {
      throw const _Failure('fixes are missing');
    }
    await _wait('the service has ended', () async => await service() == null);
  }
}
