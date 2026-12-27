import 'dart:io';

import 'package:flutter/services.dart';
import 'package:path/path.dart' as path_util;

import '../domain/tracking_error.dart';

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
