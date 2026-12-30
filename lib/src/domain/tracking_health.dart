import 'dart:collection';

import 'native_tracking_protocol.dart';
import 'permission_state.dart';
import 'tracker_status.dart';
import 'tracking_readiness.dart';
import 'tracking_settings.dart';

enum TrackingFixState { idle, acquiringFix, healthy, firstFixTimedOut, stale }

/// A stable, coordinate-free diagnostic finding.
final class TrackingHealthIssue {
  const TrackingHealthIssue({
    required this.code,
    required this.blocking,
    this.message,
  });

  /// The phone has almost no free space left. Apple lets this stay on the
  /// phone only, so [TrackingHealthSnapshot.toRedactedMap] leaves it out.
  static const deviceStorageLow = 'device_storage_low';

  final String code;
  final bool blocking;
  final String? message;
}

/// Coordinate-free status for every durable tracking pipeline boundary.
final class TrackingHealthSnapshot {
  TrackingHealthSnapshot({
    required this.observedAt,
    required this.status,
    required this.readiness,
    required this.nativeProtocol,
    this.nativeServiceState = 'unknown',
    this.providerState = 'unknown',
    this.fixState = TrackingFixState.idle,
    this.lastNativeFixAt,
    this.lastJournaledAt,
    this.lastCommittedAt,
    this.lastAcceptedAt,
    this.pendingNativeEvents,
    this.pendingNativeBytes,
    Iterable<TrackingHealthIssue> issues = const <TrackingHealthIssue>[],
  }) : issues = UnmodifiableListView<TrackingHealthIssue>(
          List<TrackingHealthIssue>.of(issues),
        );

  final DateTime observedAt;
  final TrackerStatus status;
  final TrackingReadiness readiness;
  final NativeTrackingProtocol nativeProtocol;
  final String nativeServiceState;
  final String providerState;
  final TrackingFixState fixState;
  final DateTime? lastNativeFixAt;
  final DateTime? lastJournaledAt;
  final DateTime? lastCommittedAt;
  final DateTime? lastAcceptedAt;
  final int? pendingNativeEvents;
  final int? pendingNativeBytes;
  final UnmodifiableListView<TrackingHealthIssue> issues;

  bool get canStart => readiness.canStart;
  bool get hasActiveNativeTrack =>
      status.lifecycle == TrackerLifecycle.tracking ||
      status.lifecycle == TrackerLifecycle.starting;
  bool get healthy => issues.every((issue) => !issue.blocking);

  /// Redacted transport data suitable for support diagnostics.
  Map<String, Object?> toRedactedMap() => <String, Object?>{
        'observedAt': observedAt.toIso8601String(),
        'lifecycle': status.lifecycle.name,
        'nativeServiceState': nativeServiceState,
        'providerState': providerState,
        'fixState': fixState.name,
        'lastNativeFixAt': lastNativeFixAt?.toIso8601String(),
        'lastJournaledAt': lastJournaledAt?.toIso8601String(),
        'lastCommittedAt': lastCommittedAt?.toIso8601String(),
        'lastAcceptedAt': lastAcceptedAt?.toIso8601String(),
        'pendingNativeEvents': pendingNativeEvents,
        'pendingNativeBytes': pendingNativeBytes,
        'issues': issues
            .where(
                (issue) => issue.code != TrackingHealthIssue.deviceStorageLow)
            .map((issue) => <String, Object?>{
                  'code': issue.code,
                  'blocking': issue.blocking,
                })
            .toList(growable: false),
      };
}

enum TrackingDoctorFindingSeverity { information, warning, error }

final class TrackingDoctorFinding {
  const TrackingDoctorFinding({
    required this.code,
    required this.severity,
    required this.applicable,
    required this.passed,
    this.troubleshootingAnchor,
  });

  final String code;
  final TrackingDoctorFindingSeverity severity;
  final bool applicable;
  final bool passed;
  final String? troubleshootingAnchor;
}

final class TrackingDoctorReport {
  TrackingDoctorReport({
    required this.observedAt,
    required Iterable<TrackingDoctorFinding> findings,
  }) : findings = UnmodifiableListView<TrackingDoctorFinding>(
          List<TrackingDoctorFinding>.of(findings),
        );

  final DateTime observedAt;
  final UnmodifiableListView<TrackingDoctorFinding> findings;
  bool get passed =>
      findings.where((finding) => finding.applicable).every((finding) =>
          finding.passed ||
          finding.severity != TrackingDoctorFindingSeverity.error);
}

/// Sanitized support data with no route/owner IDs, coordinates, filenames,
/// command tokens, or raw native exception details.
final class TrackingSupportReport {
  TrackingSupportReport({
    required this.createdAt,
    required this.protocolVersion,
    required Iterable<String> capabilities,
    required this.health,
    required this.batteryOptimization,
    this.packageVersion,
    Map<String, Object?> device = const <String, Object?>{},
    Iterable<Map<String, Object?>> recordingDays =
        const <Map<String, Object?>>[],
  })  : capabilities = UnmodifiableListView<String>(
          List<String>.of(capabilities)..sort(),
        ),
        device = UnmodifiableMapView<String, Object?>(
          <String, Object?>{
            for (final key in _deviceKeys)
              if (device[key] case final value?) key: value,
          },
        ),
        recordingDays = List<Map<String, int>>.unmodifiable(
          <Map<String, int>>[
            for (final day in recordingDays)
              if (day['epochDay'] is int)
                Map<String, int>.unmodifiable(<String, int>{
                  for (final key in _recordingDayKeys)
                    if (day[key] case final int value) key: value,
                }),
          ],
        );

  /// What a report says about the phone. Anything else is left out.
  static const _deviceKeys = <String>[
    'platform',
    'osVersion',
    'apiLevel',
    'manufacturer',
    'model',
    'lastExitReason',
    'lastExitAt',
    'processorHeldBecause',
  ];

  /// What a report says about a day of recording. Anything else is left out.
  static const _recordingDayKeys = <String>[
    'epochDay',
    'recordingMs',
    'processorHeldMs',
    'stopProfileMs',
    'deliveries',
    'lateDeliveries',
    'slowestDeliveryMs',
    'alarms',
    'lateAlarms',
    'slowestAlarmMs',
    'lowPowerMs',
    'satelliteWakes',
    'lateSatelliteWakes',
    'slowestSatelliteWakeMs',
    'asleepMs',
    'uncoveredWork',
    'asleepAtStopMs',
    'readings',
    'batchesGivenUp',
    'noticesDue',
    'lateRenewals',
  ];

  final DateTime createdAt;
  final int protocolVersion;
  final UnmodifiableListView<String> capabilities;
  final TrackingHealthSnapshot health;
  final BatteryOptimizationState batteryOptimization;

  /// Version of this package.
  final String? packageVersion;

  /// The phone and why its system last ended the app: `platform`,
  /// `osVersion`, `apiLevel`, `manufacturer`, `model`, `lastExitReason` and
  /// `lastExitAt` (milliseconds since the epoch), as far as they are known.
  /// `processorHeldBecause` says why a recording keeps this Android phone's
  /// processor awake instead of letting it sleep: `late_fixes`,
  /// `late_alarms`, `silent_while_asleep` or `uncovered_work`.
  final UnmodifiableMapView<String, Object?> device;

  /// What recording cost the phone on the last days it recorded, at most
  /// seven, oldest first. Each has `epochDay` (days since 1970, UTC),
  /// `recordingMs` and `stopProfileMs` (recording with the settings for
  /// stops). Android adds `processorHeldMs` (the app kept the processor
  /// awake), `deliveries`, `lateDeliveries` and `slowestDeliveryMs` of fixes,
  /// `alarms`, `lateAlarms` and `slowestAlarmMs`, `lowPowerMs` (long stops
  /// without satellites), and how long the satellites took to answer when one
  /// ended: `satelliteWakes`, `lateSatelliteWakes`, `slowestSatelliteWakeMs`.
  /// `asleepMs` is how long the phone slept while it recorded,
  /// `asleepAtStopMs` how much of that at stops, and `uncoveredWork` counts
  /// work of this package that ran without keeping it awake, which should
  /// stay 0. `readings` counts the activity readings, each of which wakes
  /// the phone, and `batchesGivenUp` how often a recording stopped asking
  /// for fixes in batches because the phone dropped most of them.
  ///
  /// An iPhone adds `noticesDue`, how often the notice "Recording may have
  /// stopped" came due while the recording went on (it appeared, if the user
  /// allows notices, and went away again), and `lateRenewals`, how often the
  /// app did not run for more than six minutes without that.
  final List<Map<String, int>> recordingDays;

  Map<String, Object?> toRedactedMap() => <String, Object?>{
        'createdAt': createdAt.toIso8601String(),
        'packageVersion': packageVersion,
        'device': device,
        'recordingDays': recordingDays,
        'protocolVersion': protocolVersion,
        'capabilities': capabilities,
        'health': health.toRedactedMap(),
        'batteryOptimization': <String, Object?>{
          'supported': batteryOptimization.supported,
          'ignoringOptimizations':
              batteryOptimization.isIgnoringBatteryOptimizations,
        },
      };
}

/// Additive diagnostics capability implemented by the owner-bound facade.
abstract interface class TrackingDiagnosticsController {
  TrackingHealthSnapshot get currentHealth;
  Stream<TrackingHealthSnapshot> get healthStream;
  Future<TrackingDoctorReport> runSetupDoctor();
  Future<TrackingSupportReport> createSupportReport();
  Future<BatteryOptimizationState> batteryOptimizationState();
}

/// Optional raw native state capability used to build typed health snapshots.
abstract interface class NativeTrackingHealthAdapter {
  Future<Map<String, Object?>> nativeHealthState();
}

DateTime? trackingHealthDate(Object? value) {
  if (value is num) {
    return DateTime.fromMillisecondsSinceEpoch(value.toInt(), isUtc: true);
  }
  if (value is String) return DateTime.tryParse(value)?.toUtc();
  return null;
}

String providerStateForPermission(TrackingPermissionState permission) {
  if (!permission.locationServiceEnabled) return 'disabled';
  if (permission.location == LocationPermissionLevel.denied ||
      permission.location == LocationPermissionLevel.deniedForever) {
    return 'unauthorized';
  }
  if (!permission.preciseLocation) return 'reduced_accuracy';
  return 'available';
}
