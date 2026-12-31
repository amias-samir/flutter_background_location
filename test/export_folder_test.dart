import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_background_location_tracker/flutter_background_location_tracker.dart';
import 'package:flutter_background_location_tracker/src/application/native_calls.dart';
import 'package:flutter_background_location_tracker/src/export/export_folder.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';

import 'test_support.dart';

const _owner = TrackingOwner(userId: 'user-1', organizationId: 'org-1');

/// An iPhone app's folders, as path_provider names them.
final class _IphoneFolders extends PathProviderPlatform {
  _IphoneFolders(this.container);

  final String container;

  @override
  Future<String?> getApplicationDocumentsPath() async => '$container/Documents';

  /// iOS names it, but lets no app create it.
  @override
  Future<String?> getDownloadsPath() async => '$container/Downloads';
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('test/export-folder');
  late Directory phone;
  final calls = <MethodCall>[];

  setUp(() async {
    phone = await Directory.systemTemp.createTemp('fbl-iphone-');
    calls.clear();
  });
  tearDown(() async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
    await phone.delete(recursive: true);
  });

  void native(Object? Function(MethodCall call) answer) =>
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
        calls.add(call);
        return answer(call);
      });

  Object? current(MethodCall call) => call.method == 'getProtocolInfo'
      ? <String, Object?>{
          'version': 2,
          'capabilityCodes': <String>[NativeTrackingCapabilities.exportFolder],
        }
      : true;

  Future<Directory> iphoneFolder({bool includeInBackup = false}) =>
      exportFolder(
        'exports',
        channel: channel,
        includeInBackup: includeInBackup,
        onIphone: true,
      );

  for (final include in <bool>[false, true]) {
    test(
        'an iPhone exports into Documents, ${include ? 'in' : 'left out of'} '
        'backups', () async {
      final before = PathProviderPlatform.instance;
      PathProviderPlatform.instance = _IphoneFolders(phone.path);
      addTearDown(() => PathProviderPlatform.instance = before);
      native(current);

      final folder = await iphoneFolder(includeInBackup: include);
      expect(folder.path, '${phone.path}/Documents/exports');
      expect(calls.last.method, 'prepareExportFolder');
      expect(calls.last.arguments, <String, Object?>{
        'path': folder.path,
        'includeInBackup': include,
      });
    });
  }

  test('an older native build, or one that fails, still exports', () async {
    final before = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _IphoneFolders(phone.path);
    addTearDown(() => PathProviderPlatform.instance = before);

    expect((await iphoneFolder()).path, '${phone.path}/Documents/exports');
    native((call) => <String, Object?>{'version': 2});
    expect((await iphoneFolder()).path, '${phone.path}/Documents/exports');
    expect(calls.map((call) => call.method), <String>['getProtocolInfo']);
    native((call) => call.method == 'prepareExportFolder'
        ? throw PlatformException(code: 'ios_error')
        : current(call));
    expect((await iphoneFolder()).path, '${phone.path}/Documents/exports');

    nativeCallLimit = const Duration(milliseconds: 10);
    addTearDown(() => nativeCallLimit = null);
    native((call) => Completer<Object?>().future);
    expect((await iphoneFolder()).path, '${phone.path}/Documents/exports');
  });

  test('a stored path is found again after an app update', () {
    final today = Directory('/phone/NEW/Documents/exports');
    String now(String stored) => currentExportPath(stored, today);
    expect(
      now('/phone/OLD/Documents/exports/route.gpx'),
      '/phone/NEW/Documents/exports/route.gpx',
    );
    for (final unchanged in <String>[
      '/phone/NEW/Documents/exports/route.gpx',
      '/elsewhere/exports/route.gpx',
      '/phone/OLD/Documents/route.gpx',
      '/phone/OLD/Documents/exports',
      '/phone/OLD/Documents/exports/../../secret',
    ]) {
      expect(now(unchanged), unchanged);
    }
  });

  test('an export can be shared and deleted after an app update', () async {
    final harness = RepositoryHarness();
    await harness.initialize();
    addTearDown(harness.repository.close);
    final trackId = await harness.createActiveTrack(trackId: 'exported');
    await harness.append(trackId: trackId, latitude: 27.7, longitude: 85.3);
    await harness.repository.completeTrack(trackId, reason: 'finished');
    var container = Directory('${phone.path}/OLD');
    TrackExportServiceV2 service() => TrackExportServiceV2(
          repository: harness.repository,
          owner: _owner,
          useAndroidNativeDestination: false,
          exportDirectoryProvider: () async =>
              Directory('${container.path}/Documents'),
          shareCacheDirectoryProvider: () async =>
              Directory('${phone.path}/cache'),
        );
    final result = await (await service().exportTrackV2(
      TrackExportRequest(trackId: trackId, format: TrackExportFormat.gpx),
    ))
        .result;

    container = await container.rename('${phone.path}/NEW');
    final listed = (await service().listManagedExports(trackId)).single;
    final path = listed.destination!.localFilePath!;
    expect(path, startsWith('${phone.path}/NEW/Documents/'));
    expect(File(path).existsSync(), isTrue);

    final shared = await service().prepareExportForSharing(result);
    expect(
      File(shared.path).readAsStringSync(),
      File(path).readAsStringSync(),
    );
    final deletion = await service().deleteManagedExport(listed.id);
    expect(deletion.status, 'deleted');
    expect(File(path).existsSync(), isFalse);
  });
}
