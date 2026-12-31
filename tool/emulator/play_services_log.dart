/// One request for a single position in the event log of Play services, as
/// versions from Android 12's image on write it.
final class SingleFixRequest {
  const SingleFixRequest(
      {required this.id, required this.isProbe, this.lasted});

  /// What Play services call the request; another one never has it.
  final String id;

  /// Whether it is the look for a departure from a stop, which may take 15 s.
  final bool isProbe;

  /// How long it was there, answered or not; null while it still is.
  final Duration? lasted;
}

/// The requests of [package] for a single position in [log], oldest first.
List<SingleFixRequest> singleFixRequestsIn(String log, String package) {
  final lines = RegExp(
    r'^\s*\d\d-\d\d (\d\d):(\d\d):(\d\d)\.(\d{3}): ([+-])client \d+/'
    '${RegExp.escape(package)}'
    r'/([0-9a-f]+)(?: -> Request\[(.*))?',
    multiLine: true,
  );
  final asked = <String, (Duration, bool)>{};
  final ended = <String, Duration>{};
  for (final match in lines.allMatches(log)) {
    final at = Duration(
      hours: int.parse(match[1]!),
      minutes: int.parse(match[2]!),
      seconds: int.parse(match[3]!),
      milliseconds: int.parse(match[4]!),
    );
    final id = match[6]!;
    final request = match[7] ?? '';
    if (match[5] == '-') {
      if (asked[id] case (final from, _)) {
        // The log has the time of day only.
        ended[id] = at < from ? at + const Duration(days: 1) - from : at - from;
      }
    } else if (RegExp(r'\bmaxUpdates=1\b').hasMatch(request)) {
      asked[id] = (at, RegExp(r'\bduration=\+?15s(?!\d)').hasMatch(request));
    }
  }
  return <SingleFixRequest>[
    for (final MapEntry(key: id, value: (_, isProbe)) in asked.entries)
      SingleFixRequest(id: id, isProbe: isProbe, lasted: ended[id]),
  ];
}
