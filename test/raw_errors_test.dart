import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// What can go wrong at run time reaches a host as a `TrackingException`
/// with a registered code: a route that ended by itself a moment ago, a phone
/// that records another route, a storage that is full. An error of another
/// kind tells the host nothing it can react to.
///
/// So the application layer throws another kind only for a mistake in the
/// calling code, or where no host ever gets it. Each such place is listed
/// here with its reason; a new one fails this test until it is either given a
/// registered code or added with a reason.
const _allowed = <String, String>{
  "tracking_client.dart: StateError 'Call initialize() first.'":
      'calling mistake: a call before open() or initialize()',
  "tracking_client.dart: StateError 'TrackingClient is disposed.'":
      'calling mistake: a call after dispose()',
  "tracking_client.dart: StateError 'Health is unavailable before "
          "initialization.'":
      'calling mistake: a call before open() or initialize()',
  "tracking_client.dart: StateError 'The owner-bound controller is not "
      "initialized.'": 'calling mistake: a call before open() or initialize()',
  "tracking_client.dart: StateError 'Active track has no current segment.'":
      'internal: the point pipeline catches it; the fix stays on the phone '
          'or is set aside',
  "route_upkeep.dart: StateError 'Route upkeep has stopped.'":
      'internal: ends the background queue after dispose()',
  "derived_geometry_service.dart: StateError 'The route could not be "
      "cleaned.'": 'internal: the cleaning isolate ended without an answer',
  "tracking_features.dart: UnsupportedError '\$runtimeType does not "
          "implement \$T. Controllers from '":
      'calling mistake: a feature of a controller the host wrote itself',
};

final _throw = RegExp(
  r"throw\s+(?:const\s+)?([A-Z]\w*(?:\.\w+)?)\(\s*(?:'([^']*)')?",
);

/// Kinds a host can handle, or that name a mistake in an argument.
final _fine = RegExp(r'^(Tracking\w*Exception|ArgumentError(\.\w+)?)$');

void main() {
  test('the application layer throws raw errors only where listed', () {
    final found = <String>{};
    final files = Directory('lib/src/application')
        .listSync(recursive: true)
        .whereType<File>()
        .where((file) => file.path.endsWith('.dart'));
    for (final file in files) {
      final name = file.uri.pathSegments.last;
      for (final match in _throw.allMatches(file.readAsStringSync())) {
        final kind = match.group(1)!;
        if (_fine.hasMatch(kind)) continue;
        found.add("$name: $kind '${match.group(2) ?? ''}'");
      }
    }
    expect(
      found.difference(_allowed.keys.toSet()),
      isEmpty,
      reason: 'Give these a registered code (tool/quality/error_codes.yaml), '
          'or list them here with the reason.',
    );
    expect(
      _allowed.keys.toSet().difference(found),
      isEmpty,
      reason: 'These are gone; remove them from the list.',
    );
  });
}
