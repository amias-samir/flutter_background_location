import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as path_util;
import 'package:path_provider/path_provider.dart';

import '../application/native_calls.dart';
import '../domain/native_tracking_protocol.dart';
import '../domain/tracking_error.dart';

/// The folder [directoryName] for the files Dart exports itself, on every
/// platform but Android.
///
/// An iPhone app may create nothing beside its Documents folder, which is
/// also the one the Files app can show. Backups of the phone skip the folder,
/// as they skip the routes, unless [includeInBackup].
Future<Directory> exportFolder(
  String directoryName, {
  required MethodChannel channel,
  required bool includeInBackup,
  @visibleForTesting bool? onIphone,
}) async {
  if (!(onIphone ?? Platform.isIOS)) {
    final root = await getDownloadsDirectory() ??
        await getApplicationDocumentsDirectory();
    return Directory(path_util.join(root.path, directoryName));
  }
  final documents = await getApplicationDocumentsDirectory();
  final folder = Directory(path_util.join(documents.path, directoryName));
  try {
    final protocol = NativeTrackingProtocol.fromMap(
      await askPhone(
            () => channel.invokeMapMethod<Object?, Object?>('getProtocolInfo'),
          ) ??
          const <Object?, Object?>{},
    );
    if (protocol.supports(NativeTrackingCapabilities.exportFolder)) {
      await askPhone(
        () => channel.invokeMethod<Object?>(
          'prepareExportFolder',
          <String, Object?>{
            'path': folder.path,
            'includeInBackup': includeInBackup,
          },
        ),
      );
    }
  } on MissingPluginException {
    // An older native build: an export in the backup is better than none.
  } on PlatformException {
    // The same.
  } on TrackingNativeException {
    // The phone did not answer. The same.
  }
  return folder;
}

/// Where the export that was written to [path] lies now, with today's
/// [folder] for exports.
///
/// iOS gives an app's files another place with every update of the app, so
/// what a stored path says above Documents is out of date by then.
String currentExportPath(String path, Directory folder) {
  final root = path_util.split(folder.path);
  if (root.length < 2) return path;
  final parts = path_util.split(path_util.normalize(path));
  final documents = root[root.length - 2];
  for (var at = parts.length - 2; at > 0; at -= 1) {
    if (parts[at] != root.last || parts[at - 1] != documents) continue;
    if (path_util.equals(path_util.joinAll(parts.take(at + 1)), folder.path) ||
        File(path).existsSync()) {
      return path;
    }
    return path_util.joinAll(<String>[folder.path, ...parts.skip(at + 1)]);
  }
  return path;
}
