import 'dart:io';

import 'package:flutter_background_location_tracker/src/domain/package_version.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('support reports name the version that is released', () {
    String version(String path, RegExp line) =>
        line.firstMatch(File(path).readAsStringSync())!.group(1)!;
    expect(
      version('pubspec.yaml', RegExp(r'^version: (\S+)$', multiLine: true)),
      packageVersion,
    );
    expect(
      version(
        'ios/flutter_background_location_tracker.podspec',
        RegExp(r"s\.version\s*=\s*'([^']+)'"),
      ),
      packageVersion,
    );
  });
}
