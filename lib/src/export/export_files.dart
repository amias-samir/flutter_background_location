import 'dart:io';

import 'package:flutter/services.dart';
import 'package:path/path.dart' as path_util;

import '../domain/tracking_error.dart';

/// Deletes the unfinished files that exports of a killed app left in
/// [directory]. Internal.
Future<void> deleteUnfinishedExports(
  Directory directory, {
  Duration olderThan = const Duration(hours: 24),
}) async {
  final threshold = DateTime.now().subtract(olderThan);
  try {
    await for (final entity in directory.list(followLinks: false)) {
      if (entity is! File || !_unfinished.hasMatch(entity.path)) continue;
      if ((await entity.lastModified()).isAfter(threshold)) continue;
      await entity.delete();
    }
  } on FileSystemException {
    // They must not prevent a new export.
  }
}

/// `route.gpx.<UUID>.tmp`; nothing else in the folder is the package's.
final _unfinished = RegExp(
  r'\.[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\.tmp$',
);

/// Moves [temporary] into its folder's place for [fileName], or for
/// `name_1.gpx` and so on when that is taken. Internal.
///
/// The name is chosen and taken without a pause in between, so that two files
/// written at the same time never replace each other.
File moveToFreeName(File temporary, String directory, String fileName) {
  final extension = path_util.extension(fileName);
  final base = path_util.basenameWithoutExtension(fileName);
  var destination = File(path_util.join(directory, fileName));
  for (var number = 1; destination.existsSync(); number += 1) {
    destination = File(path_util.join(directory, '${base}_$number$extension'));
  }
  return temporary.renameSync(destination.path);
}

/// Asks Android to do something with an export. What goes wrong comes as a
/// [TrackingExportException] with the phone's code. Internal.
Future<T?> callExport<T>(
  MethodChannel channel,
  String method,
  Map<String, Object?> arguments,
) async {
  try {
    return await channel.invokeMethod<T>(method, arguments);
  } on PlatformException catch (error) {
    throw TrackingExportException(
      code: error.code,
      message: error.message ?? 'The native export operation failed.',
      cause: error.details,
    );
  }
}

/// Deletes [fileName] from [directoryName] in Android's downloads. Internal.
///
/// The phone answers false when the file is still there afterwards: one it
/// may not delete, such as an export from before the app was installed anew.
Future<void> deleteDownloadExport(
  MethodChannel channel, {
  required String directoryName,
  required String fileName,
}) async {
  final gone = await callExport<bool>(
    channel,
    'deleteDownloadExport',
    <String, Object?>{'directoryName': directoryName, 'fileName': fileName},
  );
  if (gone == false) {
    throw const TrackingExportException(
      code: 'delete_export_failed',
      message: 'The export is still in the downloads and could not be '
          'deleted.',
    );
  }
}
