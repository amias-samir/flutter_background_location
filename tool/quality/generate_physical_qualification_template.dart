import 'dart:convert';
import 'dart:io';

const _protocolPath = 'tool/quality/physical_qualification_protocol.json';
const _defaultOutputPath = 'build/quality/physical_qualification_template.json';

/// Writes an empty evidence file for the full protocol, or with `--release`
/// for the smaller tier a release needs.
void main(List<String> arguments) {
  final isRelease = arguments.contains('--release');
  final paths = <String>[
    for (final argument in arguments)
      if (argument != '--release') argument,
  ];
  final outputPath = paths.isEmpty ? _defaultOutputPath : paths.single;
  final protocolFile = File(_protocolPath);
  if (!protocolFile.existsSync()) {
    stderr.writeln('Missing $_protocolPath');
    exitCode = 66;
    return;
  }
  final protocol = (jsonDecode(protocolFile.readAsStringSync()) as Map)
      .cast<String, Object?>();
  final evidence =
      isRelease ? releaseEvidenceTemplate(protocol) : _fullTemplate(protocol);
  final output = File(outputPath);
  output.parent.createSync(recursive: true);
  output.writeAsStringSync(
    '${const JsonEncoder.withIndent('  ').convert(evidence)}\n',
    flush: true,
  );
  stdout.writeln(
    'Wrote an intentionally incomplete, coordinate-free qualification '
    'template to $outputPath.',
  );
}

/// One day and one phone of each kind to copy, with every check still open.
Map<String, Object?> releaseEvidenceTemplate(Map<String, Object?> protocol) {
  final tier = (protocol['releaseTier']! as Map).cast<String, Object?>();
  final checks = (tier['phoneChecks']! as List).cast<Map<String, Object?>>();
  final minimumPhones = (tier['minimumPhones']! as Map).cast<String, Object?>();
  return <String, Object?>{
    'schemaVersion': protocol['schemaVersion'],
    'templateOnly': true,
    'candidateCommit': '',
    'toolchainId': '',
    'approvedBaselineCommit': '',
    'recordedDays': <Map<String, Object?>>[
      for (final platform in minimumPhones.keys)
        <String, Object?>{
          'phone': '$platform-1',
          'preset': _strings(tier['presets']).first,
          'hours': null,
        },
    ],
    'phones': <Map<String, Object?>>[
      for (final MapEntry(key: platform, value: count) in minimumPhones.entries)
        for (var number = 1; number <= (count! as int); number += 1)
          <String, Object?>{
            'id': '$platform-$number',
            'platform': platform,
            'model': '',
            'osVersion': '',
            'results': <String, Object?>{
              for (final check in checks)
                if (check['platform'] == null || check['platform'] == platform)
                  check['id']! as String: null,
            },
          },
    ],
    'newIntegratorSteps': <String, Object?>{
      for (final platform in minimumPhones.keys) platform: null,
    },
    'appStorePrivacyWordingApproved': false,
    'googlePlayDataSafetyWordingApproved': false,
  };
}

Map<String, Object?> _fullTemplate(Map<String, Object?> protocol) {
  final routeBenchmarks = <Map<String, Object?>>[];
  var coverageIndex = 0;
  for (final platform in _strings(protocol['platforms'])) {
    for (final preset in _strings(protocol['presets'])) {
      for (final scenario in _strings(protocol['routeScenarios'])) {
        routeBenchmarks.add(<String, Object?>{
          'platform': platform,
          'preset': preset,
          'scenario': scenario,
          'motionFusionMode': _cycled(
            protocol['motionFusionModes'],
            coverageIndex,
          ),
          'captureIntent': _cycled(protocol['captureIntents'], coverageIndex),
          'carryState': _cycled(protocol['carryStates'], coverageIndex),
          'powerState': _cycled(protocol['powerStates'], coverageIndex),
          'repetitions': protocol['minimumComparableRouteRuns'],
          'metrics': <String, Object?>{
            for (final key in _strings(protocol['requiredMetricKeys']))
              key: null,
          },
          'batteryRegressionPercent': null,
          'regressionReviewApproved': false,
          'reviewNotes': '',
        });
        coverageIndex += 1;
      }
    }
  }
  return <String, Object?>{
    'schemaVersion': protocol['schemaVersion'],
    'templateOnly': true,
    'candidateCommit': '',
    'toolchainId': '',
    'approvedBaselineCommit': '',
    'routeBenchmarks': routeBenchmarks,
    'iosTerminationRecovery': <Map<String, Object?>>[
      for (final scenario in _strings(protocol['iosRecoveryScenarios']))
        <String, Object?>{
          'scenario': scenario,
          'repetitions': protocol['minimumTerminationRecoveryRuns'],
          'outcomesRecorded': 0,
          'automaticRecoveryObserved': false,
          'reviewNotes': '',
        },
    ],
    'appStorePrivacyWordingApproved': false,
    'googlePlayDataSafetyWordingApproved': false,
  };
}

String _cycled(Object? values, int index) {
  final options = _strings(values);
  return options[index % options.length];
}

List<String> _strings(Object? value) =>
    value is List ? value.whereType<String>().toList() : const <String>[];
