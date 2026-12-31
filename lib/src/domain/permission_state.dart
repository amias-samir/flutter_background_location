import 'tracking_error.dart';

/// Normalized foreground/background location authorization level.
enum LocationPermissionLevel {
  /// Authorization has not been determined or could not be read.
  unknown,

  /// Location authorization is currently denied.
  denied,

  /// Authorization requires a manual change in system settings.
  deniedForever,

  /// Location is allowed only while the app is in use.
  whileInUse,

  /// Location is authorized for background tracking.
  always
}

/// Read-only snapshot of platform prerequisites for background tracking.
final class TrackingPermissionState {
  /// Creates a normalized permission and service snapshot.
  const TrackingPermissionState({
    this.platform = 'unknown',
    required this.location,
    required this.locationServiceEnabled,
    this.preciseLocation = true,
    this.activityRecognitionGranted = false,
    this.notificationGranted = true,
    this.requiresSettings = false,
    this.canRequestBackground = false,
    this.notificationRequiresSettings = false,
    this.activityRequiresSettings = false,
    this.notificationRequired = true,
    this.backgroundRestricted = false,
    this.batterySaverStopsLocation = false,
    this.canRequestPreciseLocation = false,
    this.backgroundRefreshAvailable = true,
    this.message,
  });

  /// Native platform identifier, such as `android` or `ios`.
  final String platform;

  /// Current location authorization level.
  final LocationPermissionLevel location;

  /// Whether the device's system-wide location service is enabled.
  final bool locationServiceEnabled;

  /// Whether full/precise rather than approximate location is enabled.
  final bool preciseLocation;

  /// Whether motion/activity recognition is authorized.
  final bool activityRecognitionGranted;

  /// Whether the tracking notification can be displayed when required.
  final bool notificationGranted;

  /// Whether the next permission step must be completed in Settings.
  final bool requiresSettings;

  /// Whether the platform can still show a background-location prompt.
  final bool canRequestBackground;

  /// Whether the notification permission was denied for good, so a request
  /// would show nothing.
  final bool notificationRequiresSettings;

  /// Whether the motion/activity permission was denied for good.
  final bool activityRequiresSettings;

  /// Whether recording needs the notification permission. Android shows the
  /// recording in a notification; on iPhone notifications only tell the user
  /// when a recording has stopped, so a refusal blocks nothing.
  final bool notificationRequired;

  /// Whether the user set this app's battery use to "Restricted" (Android 9
  /// and later). The system then stops a recording soon after it starts.
  final bool backgroundRestricted;

  /// Whether Android's Battery Saver is on and delivers no location while the
  /// screen is off (Android 9 to 11).
  final bool batterySaverStopsLocation;

  /// Whether a request can still change the approximate location to the
  /// precise one.
  final bool canRequestPreciseLocation;

  /// Whether iOS may start the app again after it ended it during a
  /// recording. False while Background App Refresh is off for this app, or
  /// for every app in Low Power Mode. Always true on Android.
  final bool backgroundRefreshAvailable;

  /// Optional platform guidance suitable for display to the user.
  final String? message;

  /// Whether mandatory background-capture prerequisites are currently met.
  bool get canTrackInBackground =>
      location == LocationPermissionLevel.always &&
      locationServiceEnabled &&
      preciseLocation &&
      !backgroundRestricted &&
      (notificationGranted || !notificationRequired);

  /// Decodes a native permission-state payload.
  factory TrackingPermissionState.fromMap(Map<Object?, Object?> map) {
    final raw = (map['location'] ?? map['locationPermission'] ?? 'unknown')
        .toString()
        .toLowerCase()
        .replaceAll('_', '');
    final location = switch (raw) {
      'always' ||
      'authorizedalways' ||
      'granted' =>
        LocationPermissionLevel.always,
      'whileinuse' ||
      'wheninuse' ||
      'authorizedwheninuse' =>
        LocationPermissionLevel.whileInUse,
      'deniedforever' || 'restricted' => LocationPermissionLevel.deniedForever,
      'denied' => LocationPermissionLevel.denied,
      _ => LocationPermissionLevel.unknown,
    };
    return TrackingPermissionState(
      platform: map['platform'] as String? ?? 'unknown',
      location: location,
      locationServiceEnabled: map['locationServiceEnabled'] as bool? ??
          map['serviceEnabled'] as bool? ??
          true,
      preciseLocation: map['preciseLocation'] as bool? ?? true,
      activityRecognitionGranted:
          map['activityRecognitionGranted'] as bool? ?? false,
      notificationGranted: map['notificationGranted'] as bool? ?? true,
      requiresSettings: map['requiresSettings'] as bool? ?? false,
      canRequestBackground: map['canRequestBackground'] as bool? ?? false,
      notificationRequiresSettings:
          map['notificationRequiresSettings'] as bool? ?? false,
      activityRequiresSettings:
          map['activityRequiresSettings'] as bool? ?? false,
      notificationRequired: map['notificationRequired'] as bool? ?? true,
      backgroundRestricted: map['backgroundRestricted'] as bool? ?? false,
      batterySaverStopsLocation:
          map['batterySaverStopsLocation'] as bool? ?? false,
      canRequestPreciseLocation:
          map['canRequestPreciseLocation'] as bool? ?? false,
      backgroundRefreshAvailable:
          map['backgroundRefreshAvailable'] as bool? ?? true,
      message: map['message'] as String?,
    );
  }
}

/// Error raised when a tracking command lacks required authorization. Its
/// [code] is `not_ready`, like that of [TrackingNotReadyException].
final class TrackingPermissionException extends TrackingException {
  /// Creates an exception containing the state that blocked tracking.
  const TrackingPermissionException(this.state)
      : super(
          code: 'not_ready',
          message: 'A permission or phone setting for recording is missing.',
          recoveryAction: TrackingRecoveryActions.refresh,
        );

  /// Permission snapshot observed when the command was rejected.
  final TrackingPermissionState state;

  /// Returns concise user-facing guidance for the blocking prerequisite.
  @override
  String toString() {
    if (state.message != null) return state.message!;
    if (!state.locationServiceEnabled) return 'Location services are disabled.';
    if (!state.preciseLocation) return 'Precise location is required.';
    if (state.location == LocationPermissionLevel.whileInUse) {
      return 'Always/background location permission is required.';
    }
    if (state.backgroundRestricted) {
      return 'The battery use of this app is set to "Restricted".';
    }
    if (state.notificationRequired && !state.notificationGranted) {
      return 'Notification permission is required for background tracking.';
    }
    return 'Background location permission is not ready.';
  }
}
