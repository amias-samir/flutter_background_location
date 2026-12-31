import 'package:flutter_test/flutter_test.dart';

import '../tool/emulator/play_services_log.dart';

const _app = 'com.example.app';

String _line(String time, String event) => '    12-31 $time: $event';

String _asked(String time, String id, String options, {String app = _app}) =>
    _line(
      time,
      '+client 10145/$app/$id -> Request[@1s HIGH_ACCURACY, '
      'minUpdateInterval=500ms, maxCachedUpdateAge=0s, $options, '
      'GRANULARITY_FINE, WorkSource{10145 $app}]',
    );

String _ended(String time, String id) => _line(time, '-client 10145/$_app/$id');

void main() {
  test('requests for one position are told from the recording and the probe',
      () {
    final requests = singleFixRequestsIn(
      <String>[
        '  Event Log:',
        _line(
          '10:42:02.397',
          '+client 10145/$_app/fc4f204 -> Request[@1s HIGH_ACCURACY, '
              'maxCachedUpdateAge=0s, GRANULARITY_FINE]',
        ),
        _asked('10:42:03.437', 'bcef77ce', 'duration=15s, maxUpdates=1'),
        _ended('10:42:06.443', 'bcef77ce'),
        _asked('10:44:54.010', 'aa01', 'duration=2s985ms, maxUpdates=1'),
        _line('10:44:55.000', 'engine request = Request[@1s HIGH_ACCURACY]'),
        _ended('10:44:57.002', 'aa01'),
        _ended('10:44:57.003', 'fc4f204'),
        _asked('10:44:57.500', 'bb02', 'duration=3s, maxUpdates=1'),
      ].join('\n'),
      _app,
    );
    expect(requests.map((request) => request.id), ['bcef77ce', 'aa01', 'bb02']);
    expect(requests.map((request) => request.isProbe), [true, false, false]);
    expect(
      requests.map((request) => request.lasted?.inMilliseconds),
      [3006, 2992, null],
    );
  });

  test('another app and several positions do not count', () {
    final requests = singleFixRequestsIn(
      <String>[
        _asked('10:00:00.000', 'cc03', 'maxUpdates=1', app: 'com.example.app2'),
        _asked('10:00:01.000', 'dd04', 'maxUpdates=10'),
      ].join('\n'),
      _app,
    );
    expect(requests, isEmpty);
  });

  test('a request over midnight has its length', () {
    final requests = singleFixRequestsIn(
      <String>[
        _asked('23:59:58.500', 'ee05', 'duration=3s, maxUpdates=1'),
        _ended('00:00:01.400', 'ee05'),
      ].join('\n'),
      _app,
    );
    expect(requests.single.lasted, const Duration(milliseconds: 2900));
  });
}
