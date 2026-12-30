import 'package:flutter/foundation.dart';
import 'package:flutter_background_location_tracker/flutter_background_location_tracker.dart';

/// What went wrong, in a sentence, from the package's stable error codes.
/// The raw exception text never shows; [showCode] adds the code for
/// developers.
String friendlyMessage(Object error, {bool showCode = false}) {
  final code = switch (error) {
    TrackingException(:final code) => code,
    _ => null,
  };
  final text = switch (code) {
    'not_ready' ||
    'location_permission_denied' ||
    'background_permission_required' ||
    'precise_location_required' ||
    'notification_permission_denied' =>
      'A permission is missing. Tap the button at the bottom to set it up.',
    'location_services_disabled' => 'Location is turned off on this phone.',
    'background_restricted' =>
      'Battery use of this app is set to "Restricted". Choose "Optimized" or '
          '"Unrestricted" in the phone settings.',
    'active_track_conflict' ||
    'active_trip_conflict' ||
    'tracking_already_active' ||
    'already_tracking' => 'A route is still open. Resume or complete it first.',
    'owner_scope_conflict' ||
    'native_owner_conflict' => 'Another account is still recording here.',
    'trip_not_active' => 'This works only while the Trip is recording.',
    'trip_not_terminal' => 'Complete this Trip before you delete it.',
    'trip_not_completed' ||
    'export_trip_incomplete' ||
    'export_track_incomplete' => 'Complete it before you export it.',
    'trip_already_finalized' =>
      'This Trip is already closed on the server and cannot be continued.',
    'trip_export_too_large_for_legacy_api' =>
      'This Trip is too long for one file. Export its days instead.',
    'export_storage_permission_required' =>
      'Allow access to files to save the export.',
    'export_destination_unavailable' ||
    'export_failed' ||
    'invalid_export' => 'The file could not be saved. Is the storage full?',
    'native_journal_unavailable' ||
    'location_journal_capacity' ||
    'location_journal_failure' ||
    'location_journal_storage_full' ||
    'native_state_persistence_failed' ||
    'native_persistence_failed' => '$_cannotStorePositions, then try again.',
    'route_storage_unavailable' => _cannotStoreRoute,
    'native_call_timeout' => 'The phone did not answer. Try again.',
    'google_play_services_unavailable' =>
      'This phone has no Google Play services, which recording needs.',
    'missing_usage_description' ||
    'background_mode_missing' => 'This app is not set up for recording.',
    'permission_request_in_progress' => 'Answer the open question first.',
    'native_command_in_progress' ||
    'privacy_operation_conflict' => 'Something is still running. Try again.',
    'settings_unavailable' => 'The settings could not be opened.',
    _ => switch (error) {
      TrackingOwnershipException() => 'This belongs to another account.',
      TrackingExportException() => 'The export did not work. Try again.',
      TrackingStorageException() =>
        'The route database could not be read. Try again.',
      _ => 'Something went wrong. Try again.',
    },
  };
  return showCode && code != null ? '$text ($code)' : text;
}

const _cannotStoreRoute =
    'The route cannot be stored right now. The phone keeps new positions '
    'and tries again; free some space if it is full.';
const _cannotStorePositions =
    'The phone cannot store new positions. Free some space';
const _refreshIsOff =
    'Turn on Background App Refresh, and turn off Low Power Mode. '
    'Otherwise a recording may end when iOS closes the app.';

/// What the home screen tells the user about a health issue: a sentence,
/// whether positions are being lost meanwhile ([urgent], the issue's own
/// `blocking`), and whether a button leads to the setting that ends it.
typedef HealthNotice = ({String text, bool urgent, bool opensSettings});

/// The health issues the user should hear about without asking, the most
/// urgent first. What the recording card says already (a wait, weak GPS) is
/// not among them, and the rest is for a support screen.
const _healthNotices = <(String, String, {bool opensSettings})>[
  ('route_storage_unavailable', _cannotStoreRoute, opensSettings: false),
  (
    'native_journal_unhealthy',
    '$_cannotStorePositions on the phone.',
    opensSettings: false,
  ),
  (
    TrackingHealthIssue.deviceStorageLow,
    'The phone is almost full. Free some space, or new positions cannot be '
        'stored.',
    opensSettings: false,
  ),
  (
    'route_database_lost',
    'The stored routes were damaged, and the phone could not keep them. '
        'Routes you record from now on are stored as usual.',
    opensSettings: false,
  ),
  (
    'routes_not_restored',
    'The stored routes were damaged, and some are not complete yet. The app '
        'reads the rest when it is started the next time.',
    opensSettings: false,
  ),
  (
    'fixes_missing',
    'Some recorded positions could not be stored, so a route may have a '
        'hole.',
    opensSettings: false,
  ),
  ('background_refresh_off', _refreshIsOff, opensSettings: true),
];

/// The notice for the first of [issues] the user should hear about; null
/// when there is none.
HealthNotice? healthNotice(Iterable<TrackingHealthIssue> issues) {
  for (final (code, text, :opensSettings) in _healthNotices) {
    for (final issue in issues) {
      if (issue.code != code) continue;
      return (text: text, urgent: issue.blocking, opensSettings: opensSettings);
    }
  }
  return null;
}

/// One line of the setup check: what was checked and, when it failed, what
/// to do.
({String title, String? advice}) describeFinding(
  TrackingDoctorFinding finding,
) {
  final always = defaultTargetPlatform == TargetPlatform.iOS
      ? 'Always'
      : 'Allow all the time';
  final (title, advice) = switch (finding.code) {
    'background_tracking_capability' => (
      'This phone can record in the background',
      'It cannot, so routes stop when the screen locks.',
    ),
    'location_services' => (
      'Location is turned on',
      'Turn on location in the phone settings.',
    ),
    'always_location_permission' => (
      'Location access is set to $always',
      'Without it, recording stops when the screen locks.',
    ),
    'precise_location' => (
      'Precise location is on',
      'Without it, the route is far too rough.',
    ),
    'notification_permission' => (
      'Notifications are on',
      defaultTargetPlatform == TargetPlatform.iOS
          ? 'Without them, nobody tells you when a recording has stopped.'
          : 'Android shows one while a route is recording.',
    ),
    'background_restricted' => (
      'Battery use is not restricted',
      'Choose "Optimized" or "Unrestricted" in the phone settings.',
    ),
    'background_refresh' => ('iOS may start this app again', _refreshIsOff),
    'activity_recognition' => (
      'Movement detection is allowed',
      'Without it, stops use more battery and are found later.',
    ),
    'native_journal' => (
      'New positions can be stored',
      'Free some space on the phone.',
    ),
    'battery_optimization' => (
      'Battery saving leaves the app alone',
      'Only needed if routes stop while the phone is locked.',
    ),
    _ => (finding.code.replaceAll('_', ' '), null),
  };
  return (title: title, advice: finding.passed ? null : advice);
}
