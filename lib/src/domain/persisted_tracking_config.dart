import 'dart:convert';

import 'tracking_config.dart';
import 'tracking_configuration_epoch.dart';

/// Decodes a [TrackingConfig] that this package persisted.
///
/// [TrackingConfig.fromMap] resolves a missing key like the constructor, which
/// is right for host-supplied maps. A stored configuration without
/// `motionPolicyVersion` was written before the key existed, so it keeps
/// [TrackingPolicyVersions.legacyMotionPolicy]: a route that was recording
/// across a package upgrade resumes with the state machine it started with.
/// Likewise one without `turnCaptureDegrees` keeps sampling without turn
/// capture, one without `samplingPolicyVersion` keeps
/// [TrackingPolicyVersions.legacySamplingPolicy], and one without
/// `iosTerminationRecoveryMode`, which used to be left out for its default,
/// keeps [IosTerminationRecoveryMode.interrupted].
TrackingConfig decodePersistedTrackingConfig(String json) {
  // A route's stored configuration is read with every track row, several
  // times per fix; the result is immutable and depends only on the text.
  final cached = _decodedConfigs.remove(json);
  if (cached != null) {
    _decodedConfigs[json] = cached;
    return cached;
  }
  final config = _decode(json);
  _decodedConfigs[json] = config;
  if (_decodedConfigs.length > _decodedConfigCacheSize) {
    _decodedConfigs.remove(_decodedConfigs.keys.first);
  }
  return config;
}

/// [recorded], an earlier route's configuration, for a route that starts now,
/// such as the next day of a Trip an older version of the package began: the
/// host's choices stay, the current rules apply, and options the older
/// version did not store get their defaults.
TrackingConfig configForNewRoute(TrackingConfig recorded) {
  final json = _storedAs[recorded];
  if (json == null) return recorded;
  final map = _stored(json);
  // What High meant before preset definition 7, not a choice of the host.
  if (recorded.samplingPolicyVersion < 3 &&
      recorded.accuracy == TrackingAccuracy.high &&
      recorded.stationaryInterval == const Duration(seconds: 20) &&
      recorded.stationaryDistanceFilterMeters == 20) {
    map
      ..remove('stationaryIntervalMs')
      ..remove('stationaryDistanceFilterMeters');
  }
  return TrackingConfig.fromMap(
    map
      ..remove('motionPolicyVersion')
      ..remove('samplingPolicyVersion'),
  );
}

final Map<String, TrackingConfig> _decodedConfigs = <String, TrackingConfig>{};
const _decodedConfigCacheSize = 32;

/// The stored text of each decoded configuration: only it tells which
/// options were not stored.
final Expando<String> _storedAs = Expando<String>();

Map<String, Object?> _stored(String json) => Map<String, Object?>.of(
      (jsonDecode(json) as Map).cast<String, Object?>(),
    );

TrackingConfig _decode(String json) {
  final map = _stored(json)
    ..putIfAbsent(
      'motionPolicyVersion',
      () => TrackingPolicyVersions.legacyMotionPolicy,
    )
    ..putIfAbsent('turnCaptureDegrees', () => 0.0)
    ..putIfAbsent(
      'samplingPolicyVersion',
      () => TrackingPolicyVersions.legacySamplingPolicy,
    )
    ..putIfAbsent(
      'iosTerminationRecoveryMode',
      () => IosTerminationRecoveryMode.interrupted.name,
    );
  final config = TrackingConfig.fromMap(map);
  _storedAs[config] = json;
  return config;
}
