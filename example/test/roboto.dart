import 'dart:io';

import 'package:flutter/services.dart';

/// The test font draws every letter as a full square; the SDK's Roboto shows
/// what fits on a phone.
Future<void> loadRoboto() async {
  final file = File(
    '${Platform.environment['FLUTTER_ROOT']}'
    '/bin/cache/artifacts/material_fonts/Roboto-Regular.ttf',
  );
  final font = FontLoader('Roboto')
    ..addFont(
      Future<ByteData>.value(file.readAsBytesSync().buffer.asByteData()),
    );
  await font.load();
}
