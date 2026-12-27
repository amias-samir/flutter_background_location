import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import '../tool/quality/generate_physical_qualification_template.dart';
import '../tool/quality/validate_physical_qualification.dart' as qualification;

void main() {
  final protocol = (jsonDecode(
    File(
      'tool/quality/physical_qualification_protocol.json',
    ).readAsStringSync(),
  ) as Map)
      .cast<String, Object?>();

  test('accepts complete coordinate-free qualification aggregates', () {
    final evidence = _validEvidence(protocol);

    expect(
      qualification.validatePhysicalQualification(
        protocol: protocol,
        evidence: evidence,
      ),
      isEmpty,
    );
  });

  test('rejects persisted raw sensors and missing fusion coverage', () {
    final evidence = _validEvidence(protocol);
    final runs =
        (evidence['routeBenchmarks']! as List).cast<Map<String, Object?>>();
    for (final run in runs.where((run) => run['platform'] == 'android')) {
      run['motionFusionMode'] = 'platformActivityOnly';
    }
    (runs.first['metrics']!
        as Map<String, Object?>)['rawSensorEventsPersisted'] = 1;

    final errors = qualification.validatePhysicalQualification(
      protocol: protocol,
      evidence: evidence,
    );

    expect(errors, contains(contains('persisted raw sensor events')));
    expect(
      errors,
      contains(contains('motionFusionMode=lowPowerSensorFusion')),
    );
    expect(
      errors,
      contains(contains('motionFusionMode=enhancedSensorFusion')),
    );
  });

  test('rejects sensitive coordinate-shaped evidence keys', () {
    final evidence = _validEvidence(protocol)
      ..['deviceCoordinates'] = <String, Object?>{'value': 'redacted'};

    final errors = qualification.validatePhysicalQualification(
      protocol: protocol,
      evidence: evidence,
    );

    expect(errors, contains(contains('Forbidden sensitive key')));
  });

  group('the release tier', () {
    List<String> validate(void Function(Map<String, Object?> evidence) edit) {
      final evidence = _validReleaseEvidence(protocol);
      edit(evidence);
      return qualification.validateReleaseQualification(
        protocol: protocol,
        evidence: evidence,
      );
    }

    List<Map<String, Object?>> phones(Map<String, Object?> evidence) =>
        evidence['phones']! as List<Map<String, Object?>>;

    test('accepts results at their limits', () {
      expect(validate((evidence) {}), isEmpty);
    });

    test('refuses the empty template', () {
      final errors = qualification.validateReleaseQualification(
        protocol: protocol,
        evidence: releaseEvidenceTemplate(protocol),
      );
      expect(errors, contains('candidateCommit is required.'));
      expect(errors, contains('android-1 has no result for missingFixes.'));
      expect(errors, contains(startsWith('0 recorded days of 8 hours,')));
    });

    test('refuses a phone that missed a limit or a check', () {
      final errors = validate((evidence) {
        final results = phones(evidence).first['results']! as Map;
        results['missingFixes'] = 1;
        results['timedStops'] = 19;
        results['longestUiBlockMs'] = -1;
        results.remove('knownRoadErrorPercent');
      });
      expect(errors, <String>[
        'android-1 missingFixes is 1, at most 0 passes.',
        'android-1 longestUiBlockMs must not be negative.',
        'android-1 has no result for knownRoadErrorPercent.',
        'android-1 timedStops is 19, at least 20 passes.',
      ]);
    });

    test('refuses too few phones and days', () {
      final errors = validate((evidence) {
        phones(evidence).removeWhere((phone) => phone['platform'] == 'ios');
      });
      expect(errors, contains('0 ios phones, at least 1 are needed.'));
      expect(errors, contains('A recorded day names no known phone.'));
      expect(
        errors,
        contains(
          '0 recorded days of 8 hours on ios, at least 10 are needed.',
        ),
      );
    });

    test('a short day or another preset does not count', () {
      final errors = validate((evidence) {
        final days = evidence['recordedDays']! as List<Map<String, Object?>>;
        days[0]['hours'] = 7.9;
        days[1]['preset'] = 'low';
      });
      expect(errors, <String>[
        'A recorded day has invalid preset: low.',
        '28 recorded days of 8 hours, at least 30 are needed.',
      ]);
    });

    test('refuses a guide a new integrator needs too many steps for', () {
      expect(
        validate((evidence) {
          evidence['newIntegratorSteps'] = <String, Object?>{
            'android': 6,
            'ios': 7,
          };
        }),
        <String>[
          'A new integrator needed 6 steps on android, at most 5 pass.',
        ],
      );
    });
  });
}

/// 30 days over three phones, every result exactly at its limit.
Map<String, Object?> _validReleaseEvidence(Map<String, Object?> protocol) {
  final evidence = releaseEvidenceTemplate(protocol);
  final tier = (protocol['releaseTier']! as Map).cast<String, Object?>();
  final checks = (tier['phoneChecks']! as List).cast<Map<String, Object?>>();
  for (final phone in evidence['phones']! as List<Map<String, Object?>>) {
    final results = phone['results']! as Map<String, Object?>;
    for (final check in checks) {
      if (!results.containsKey(check['id'])) continue;
      results[check['id']! as String] = check['maximum'] ?? check['minimum'];
    }
  }
  const phones = <String>['android-1', 'android-2', 'ios-1'];
  const presets = <String>['high', 'precised'];
  return evidence
    ..addAll(<String, Object?>{
      'candidateCommit': 'candidate',
      'toolchainId': 'toolchain',
      'approvedBaselineCommit': 'baseline',
      'recordedDays': <Map<String, Object?>>[
        for (var day = 0; day < 30; day += 1)
          <String, Object?>{
            'phone': phones[day % 3],
            'preset': presets[day % 2],
            'hours': 8,
          },
      ],
      'newIntegratorSteps': tier['newIntegratorSteps'],
      'appStorePrivacyWordingApproved': true,
      'googlePlayDataSafetyWordingApproved': true,
    });
}

Map<String, Object?> _validEvidence(Map<String, Object?> protocol) {
  final modes = _strings(protocol['motionFusionModes']);
  final intents = _strings(protocol['captureIntents']);
  final carryStates = _strings(protocol['carryStates']);
  final powerStates = _strings(protocol['powerStates']);
  final metricKeys = _strings(protocol['requiredMetricKeys']);
  final runs = <Map<String, Object?>>[];
  var index = 0;
  for (final platform in _strings(protocol['platforms'])) {
    for (final preset in _strings(protocol['presets'])) {
      for (final scenario in _strings(protocol['routeScenarios'])) {
        runs.add(<String, Object?>{
          'platform': platform,
          'preset': preset,
          'scenario': scenario,
          'motionFusionMode': modes[index % modes.length],
          'captureIntent': intents[index % intents.length],
          'carryState': carryStates[index % carryStates.length],
          'powerState': powerStates[index % powerStates.length],
          'repetitions': protocol['minimumComparableRouteRuns'],
          'metrics': <String, Object?>{
            for (final key in metricKeys) key: _validMetric(key),
          },
          'batteryRegressionPercent': 0,
        });
        index += 1;
      }
    }
  }
  return <String, Object?>{
    'schemaVersion': protocol['schemaVersion'],
    'candidateCommit': 'candidate',
    'toolchainId': 'toolchain',
    'approvedBaselineCommit': 'baseline',
    'routeBenchmarks': runs,
    'iosTerminationRecovery': <Map<String, Object?>>[
      for (final scenario in _strings(protocol['iosRecoveryScenarios']))
        <String, Object?>{
          'scenario': scenario,
          'repetitions': protocol['minimumTerminationRecoveryRuns'],
          'outcomesRecorded': protocol['minimumTerminationRecoveryRuns'],
          'automaticRecoveryObserved': false,
        },
    ],
    'appStorePrivacyWordingApproved': true,
    'googlePlayDataSafetyWordingApproved': true,
  };
}

num _validMetric(String key) => switch (key) {
      'acceptedFixRatio' => 0.9,
      'sensorProbeDutyCyclePercent' => 1,
      'rawSensorEventsPersisted' => 0,
      _ => 1,
    };

List<String> _strings(Object? value) =>
    value is List ? value.whereType<String>().toList() : const <String>[];
