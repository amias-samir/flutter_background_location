# Integration guide

The full integration path for a single-day `TrackingController`: streams,
permissions, diagnostics, lifecycle commands, uploads, tests and
troubleshooting. Back to the [README](../README.md). Multi-day journeys are
covered in [Multi-day Trips](multi_day_trips.md).

- [Open the controller and listen](#open-the-controller-and-listen)
- [Permissions](#permissions)
- [Diagnostics and setup doctor](#diagnostics-and-setup-doctor)
- [Owner conflicts](#owner-conflicts)
- [Start, pause, resume, and complete](#start-pause-resume-and-complete)
- [Recommended UI state](#recommended-ui-state)
- [Optional upload integration](#optional-upload-integration)
- [Runtime configuration updates](#runtime-configuration-updates)
- [Host application tests](#host-application-tests)
- [Trying it on an emulator](#trying-it-on-an-emulator)
- [Disposing the client](#disposing-the-client)
- [Common issues](#common-issues)

## Open the controller and listen

Prefer one awaited, owner-bound `TrackingController` for the application
lifetime. The legacy constructor remains available for existing integrations.

Routes belong to the owner the package was opened for, and no other owner sees
them. An app without accounts leaves `owner` out everywhere; the package then
uses `TrackingOwner.local`. In an app with accounts pass the signed-in user to
`open()` (and `switchOwner()`), or everybody on the phone sees the same routes.
A `TrackStartRequest` or `TripQuery` then needs no owner: it means the one the
package was opened for. One that names another owner is refused with
`owner_scope_conflict`.

```dart
import 'package:flutter_background_location_tracker/flutter_background_location_tracker.dart';

late final TrackingController tracking;

Future<void> initializeTracking() async {
  tracking = await TrackingClient.open(
    owner: const TrackingOwner(
      userId: 'user-42',
      organizationId: 'organization-7',
    ),
  );

  tracking.statusStream.listen((status) {
    print('state=${status.lifecycle.name} track=${status.trackId}');
  });

  tracking.activityStream.listen((activity) {
    print(
      'activity=${activity.type.value} confidence=${activity.confidence}',
    );
  });

  tracking.pointStream.listen((point) {
    print(
      'point=${point.sequence} accepted=${point.accepted} '
      'mock=${point.mockAssessment.name}',
    );
  });
}
```

Use the replaying session snapshot to drive lifecycle buttons:

```dart
final sessionSubscription = tracking.sessionStream.listen((session) {
  startButton.enabled = session.allowedActions.canStartNew;
  pauseButton.enabled = session.allowedActions.canPause;
  resumeButton.enabled = session.allowedActions.canResume;
  completeButton.enabled = session.allowedActions.canComplete;
  setupButton.visible = session.allowedActions.needsSetup;
});
```

## Permissions

`prepareToRecord()` takes the user from a fresh install to a phone that can
record. Call it from a tap, such as the Start button:

```dart
Future<bool> preparePermissions(BuildContext context) async {
  final readiness = await tracking.prepareToRecord(
    explainBackground: () async {
      // Say why the app needs the location in the background. Google Play
      // requires this before the first question about the location.
      final agreed = await showBackgroundLocationDialog(context);
      return agreed ?? false;
    },
  );
  if (readiness.canStart) return true;
  if (readiness.needsSettings) {
    // No system dialog would appear any more. Say what is missing
    // (readiness.nextAction), then on the user's tap:
    await tracking.openSetupSettings();
  }
  return false;
}
```

- Your explanation comes once, before the first question about the location
  ([what it must say](store_release.md#the-text-before-the-first-question)).
- It asks for location, precise location when the user allowed only the
  approximate one, background location, notifications (Android 13 and later,
  and iOS) and activity, one system dialog at a time and in the order the
  platform requires.
- Android needs the notification permission to record. On iOS notifications
  only tell the user that a recording has stopped, so a refusal never blocks
  Start.
- Each permission is asked at most once per call. After a refusal it returns,
  and `readiness.nextAction` names what is missing.
- When the user does not agree in `explainBackground`, nothing is asked.
- The activity permission is optional: a refusal never blocks recording. Pass
  `askForActivity: false` to leave it out.
- `readiness.needsSettings` is true once the platform shows no more dialogs,
  such as after a second refusal on Android.

The session checks readiness again when the user returns to the app, so a
change made in Settings shows up by itself. While
`session.allowedActions.needsSetup` is true, a missing permission or setting
is the only thing that stops the user from starting or resuming: show a
**Set up** button that calls `preparePermissions` instead of a disabled Start
or Resume.

### Your own setup screen

For a screen with one row per permission, use the single steps.
`checkReadiness()` never prompts, `requestNextPermission()` shows the next
system dialog, and `openSetupSettings()` opens the right Settings page. Show
your explanation before the first location question here too:

```dart
bool explained = false; // Keep it in the screen's state.

Future<void> nextSetupStep(BuildContext context) async {
  final readiness = await tracking.checkReadiness();
  if (readiness.canStart) return; // readiness.issues may still hold hints.
  switch (readiness.nextAction) {
    case TrackingReadinessAction.requestForegroundLocation:
      explained = explained || await showBackgroundLocationDialog(context);
      if (explained) await tracking.requestNextPermission();
    case TrackingReadinessAction.explainBackgroundLocation:
      // The user has allowed the location while using the app.
      explained = explained || await showBackgroundLocationDialog(context);
      if (explained) {
        await tracking.acknowledgeReadinessEducation(
          'background_location_explanation_required',
        );
      }
    case TrackingReadinessAction.requestBackgroundLocation:
    case TrackingReadinessAction.requestNotification:
    case TrackingReadinessAction.requestActivityRecognition:
      await tracking.requestNextPermission();
    case TrackingReadinessAction.openAppSettings:
    case TrackingReadinessAction.enableLocationServices:
    case TrackingReadinessAction.enablePreciseLocation:
      await tracking.openSetupSettings();
    case TrackingReadinessAction.none:
    case TrackingReadinessAction.unsupported:
    case TrackingReadinessAction.unknown:
      // This device cannot record in the background.
      break;
  }
}
```

Do one step per tap. A hint is an issue with `blocking: false`, such as the
optional activity permission or `background_refresh_off`
([Background App Refresh](#background-app-refresh)): recording works without
it. The older `permissions(request: true)` still works for
existing apps.

## Diagnostics and setup doctor

For device setup screens and diagnostics:

```dart
final battery = await tracking.diagnostics.batteryOptimizationState();
if (battery.supported && !battery.isIgnoringBatteryOptimizations) {
  await tracking.openSettings(
    TrackingSettingsDestination.batteryOptimization,
  );
}

final health = tracking.diagnostics.currentHealth; // no coordinates included
final doctor = await tracking.diagnostics.runSetupDoctor();
final supportReport = await tracking.diagnostics.createSupportReport();
// supportReport.toRedactedMap() excludes coordinates, route/owner IDs,
// filenames, command tokens, and raw native exception payloads.
```

`supportReport.recordingDays` holds what recording cost the phone on the last
seven days it recorded: how long it recorded, how much of that at stops, and on
Android how long the app kept the processor awake, how long the phone slept
meanwhile, how long stops needed no satellites, how often fixes arrived late
and how many activity readings woke the phone. An iPhone says how often the
notice "Recording may have stopped" came due although the recording went on,
and how often the app did not run for more than six minutes. Ask for it when
somebody reports a drained battery or a notice nobody can explain. In an app
with accounts the report lists a day only when the account that asks recorded
on it and no other did, and `eraseEverything()` empties the list.

Each doctor finding has a `troubleshootingAnchor`: a heading in this guide,
such as `#battery-optimization`, to link from your support screen.

`currentHealth.issues` also reports what went wrong with storage and capture:

| Code | Meaning |
|---|---|
| `location_services_disabled`, `precise_location_required`, `foreground_location_required`, `battery_saver_stops_location` | Why the phone cannot record right now; see [Recommended UI state](#recommended-ui-state) |
| `first_fix_timeout` | The route records, but no first location has arrived |
| `native_fix_stale` | The route records, but the phone has delivered no location for several minutes |
| `route_storage_unavailable` | The route database cannot store, most often because the phone is full. The phone keeps every fix meanwhile |
| `native_journal_unhealthy` | The phone's own store of waiting fixes cannot be used, most often because the phone is full |
| `native_state_unavailable` | The phone did not answer every question in time; the next report asks again |
| `native_queue_pressure` | More than 8,000 fixes wait to be stored |
| `fixes_missing` | The phone recorded more fixes of a route than are stored |
| `native_journal_repaired`, `native_journal_unreadable_fixes` | Waiting fixes were damaged; the readable ones were kept |
| `route_database_replaced` | The route database was damaged. A new one took over, and everything readable moves into it in the background: every route, without the fixes on the damaged pages. The damaged file stays on the phone for 30 days |
| `route_database_lost` | Android only: the route database was damaged, Android deleted it at the damaged page, and the phone could not keep the file, most often because it was full. The routes recorded before are gone, and a route that was recording has ended; the next one records into a new database. Reported until the app is started again |
| `routes_not_restored` | The route database was damaged and part of its routes could not be read out of the damaged file yet. The next start of the app tries again. Until then such a route is neither uploaded nor exported (`routes_not_restored`), and an app that uploads keeps it when it deletes old routes. Every other route works as usual |
| `device_storage_low` | The phone has less than 100 MB free. A full phone stores no more fixes |
| `route_storage_large` | The routes take up more than `storageWarningBytes`; offer to [delete old ones](configuration.md#storage-and-old-routes) |
| `uploads_failing` | Your uploader refused the same upload at least ten times in a row; the later fixes of its route wait behind it |
| `route_backup_choice_not_applied` | Phone backups may contain the routes against your setting, or leave them out |
| `recovery_incomplete` | Work left over from an earlier run could not be finished yet; it is tried again |

New points stop arriving only with `route_storage_unavailable`,
`native_journal_unhealthy` and the first row (not with Battery Saver); these
issues are `blocking`. Everything else is information.

Tell the user about the ones they can do something about, or would otherwise
never hear of. `tracking.diagnostics.healthStream` sends the current health
and every later one. The example app shows one notice under the open route,
for the first of `route_storage_unavailable`, `native_journal_unhealthy`,
`device_storage_low`, `route_database_lost`, `routes_not_restored`,
`fixes_missing` and `background_refresh_off` (`healthNotice` in
`example/lib/messages.dart` has a sentence for each).

Read recorded-route summaries without loading every point (see
[Route details](route_details.md) for the stored totals):

```dart
final firstPage = await tracking.listTrackPage(
  TrackQuery(
    statuses: const <TrackStatus>{TrackStatus.completed},
    limit: 25,
  ),
);

for (final route in firstPage.items) {
  print('${route.routeId ?? route.id}: ${route.acceptedPointCount} points');
}
```

## Owner conflicts

If a previous signed-in owner left a live native capture, the owner-bound
session exposes `owner_scope_conflict` and an opaque one-use recovery token,
never the foreign route or owner identity. After an explicit warning/confirmation
gesture, preserve that capture as paused before allowing the new owner to start:

```dart
final blocked = tracking.currentSession;
final token = blocked.blockerRecoveryToken;
if (blocked.blockerCode == 'owner_scope_conflict' && token != null) {
  final hostPersistedOperationId =
      'owner-conflict-${DateTime.now().microsecondsSinceEpoch}';
  // Persist this ID until the confirmation attempt reaches a terminal result.
  await tracking.resolveOwnerConflict(
    OwnerConflictResolutionRequest(
      conflictToken: token,
      operationId: hostPersistedOperationId,
      confirmed: true,
    ),
  );
}
```

`hostPersistedOperationId` must be a stable idempotency key generated and kept
by the host for that confirmation attempt.

## Start, pause, resume, and complete

Start, pause, resume, and complete a track:

<!-- sample: continues Future<bool> preparePermissions -->
```dart
String? activeTrackId;

Future<void> startTrip(BuildContext context) async {
  if (!await preparePermissions(context)) return;

  try {
    final result = await tracking.startOrRecoverTrack(
      const TrackStartRequest(
        owner: TrackingOwner(
          userId: 'user-42',
          organizationId: 'organization-7',
        ),
        routeId: 'Morning delivery route',
        config: TrackingConfig(
          accuracy: TrackingAccuracy.high,
          movingInterval: Duration(seconds: 15),
          stationaryInterval: Duration(minutes: 2),
          stationaryDistanceFilterMeters: 75,
          mockLocationPolicy: MockLocationPolicy.flag,
          androidNotificationTitle: 'Trip recording is active',
          androidNotificationText: 'Tap to return to the app',
          androidNotificationPauseLabel: 'Pause',
          androidNotificationStopLabel: 'Finish',
        ),
      ),
    );
    activeTrackId = result.trackId;
  } on TrackingNotReadyException {
    // Something was revoked meanwhile. Run preparePermissions() again from
    // the next tap.
    rethrow;
  } on TrackingConflictException {
    // A same-owner route is already active/resumable. Show Resume/Complete.
    rethrow;
  } on TrackingOwnershipException {
    // Another account/owner has unresolved local tracking state.
    rethrow;
  }
}

Future<void> pauseTrip() async {
  final id = activeTrackId;
  if (id == null) return;
  await tracking.pauseTrack(
    trackId: id,
    reason: 'user_paused',
  );
}

Future<void> resumeTrip() async {
  final id = activeTrackId;
  if (id == null) return;
  await tracking.resumeTrack(id);
}

Future<String?> completeTrip() async {
  final id = activeTrackId;
  if (id == null) return null;
  await tracking.completeTrack(
    trackId: id,
    reason: 'user_completed',
  );
  activeTrackId = null;
  return id;
}
```

`routeId` is optional application metadata. When supplied, the client trims
the value, replaces every whitespace run with `_`, and appends a UTC timestamp
with microsecond precision. For example, `Morning delivery route` becomes a
value such as `Morning_delivery_route_20260819_091530_123456`. The stored value
is available as `Track.routeId`, appears in route exports, and is used in the
default export filename. The database's internal `Track.id` remains an
independent lifecycle key.

Commands are serialized and scoped to a track ID. For a command that may be
retried, supply one stable, unique `operationId` for that logical pause or
completion. Do not reuse it for a later, separate pause. A completed track
cannot be resumed.

Use `startOrRecoverTrack()` when a Start button should safely recover the same
owner's active, paused, or interrupted route. Use `startNewTrack()` when the
user explicitly wants a fresh route; it throws `active_track_conflict` if
anything resumable already exists. The legacy `startTrack()` wrapper remains
available for older apps and keeps its start-or-recover behavior.

## Recommended UI state

Drive controls from `TrackerStatus.lifecycle` rather than maintaining a second
independent native-state flag.

| Lifecycle | Enable |
|---|---|
| `idle` | Start |
| `starting` | No repeated command |
| `tracking` | Pause, Complete |
| `paused` | Resume, Complete |
| `interrupted` or `failed` | Resume, Complete |
| `stopping` | No repeated command |

**A recording can wait.** While the phone withholds the location, the lifecycle
stays `tracking` and the route goes on by itself once the cause is gone, in a
new segment. The stretch in between is never measured. Show the cause instead
of a running clock:

```dart
final session = tracking.currentSession;
if (session.captureBlocker != null) {
  // Not recording: say why, with a button for openSetupSettings().
} else if (session.isRecordingNow) {
  // Recording. session.lastAcceptedAt is the newest good position.
}
```

| `session.captureBlocker` | Cause |
|---|---|
| `CaptureBlocker.locationServicesDisabled` | Location is switched off for the whole phone |
| `CaptureBlocker.foregroundLocationRequired` | The app may not use the location |
| `CaptureBlocker.preciseLocationRequired` | The app gets only the approximate location |
| `CaptureBlocker.batterySaverStopsLocation` | Android's Battery Saver stops the location while the screen is off. The route records while it is on, so `isRecordingNow` stays true |

`openSetupSettings()` opens the page that fixes the cause. Pause and Complete
keep working. New causes may be added, so show a general text for a code you
don't know.

**A recording can become `interrupted`** without the user doing anything: when
the phone ended the app and could not start recording again, when Google Play
services stays unavailable for about two minutes, or on iOS after 12 hours
without a fix. The user gets a notification. The recorded points are kept: show
Resume and Complete, and call `resumeTrack()` (or `startOrRecoverTrack()`) once
the cause is fixed. The package never completes a route because of an
interruption.

**After opening the app,** fixes the phone recorded meanwhile are stored in the
background, oldest first. `session.unsavedFixCount` says how many are left; the
figures rise until it is 0, and commands wait for it.

The Android notification has two buttons, which also work while the app is
closed. **Pause** takes one tap, also on a locked phone, and leaves a
"Recording paused" notice until the route is resumed or ended. The second
button reads **Finish** and completes a single route; during a multi-day Trip
it reads **End day** and [ends the day](multi_day_trips.md#stop-in-the-android-notification).
A locked phone asks for the unlock first (Android 12 and later).
The session changes the same way as after a command from the app, so buttons
driven by `allowedActions` stay right.

`watchCurrentTrack()` emits the stored active, paused, or interrupted track and
is useful for restoring UI state after an app restart:

<!-- sample: continues String? activeTrackId -->
```dart
final currentTrackSubscription = tracking.watchCurrentTrack().listen((track) {
  activeTrackId = track?.id;
});
```

## Show a route on a map

`tracking.maps` has `loadTrackMap(trackId)` and `loadTripMap(tripId)`, which
return the route ready to draw. They never write to the route database, they read long routes in
bounded pages, and they can be cancelled when the screen closes:

```dart
var closed = false; // set to true in dispose()
final map = await tracking.maps.loadTripMap(
  tripId,
  isCancelled: () => closed,
);
```

While `map.preparing` is true, the package is preparing details such as the
cleaned view in the background. Reload when `trackHistoryEvents` reports an
update of this route, or one without a `trackId`, which stands for several
routes. See [Route details](route_details.md#loading-a-route-for-a-map).

## Optional upload integration

The plugin does not choose an HTTP client or backend protocol. Supply a
`TrackUploader` when you want durable ordered batches:

```dart
class MyTrackUploader implements IdempotentTrackCompletionUploader {
  @override
  Future<TrackUploadAcknowledgement> uploadPoints(
    TrackUploadBatch batch,
  ) async {
    // POST batch.toMap() using your authenticated API client.
    // Make batch.idempotencyKey unique on the server.
    return TrackUploadAcknowledgement(
      acceptedThroughSequence: batch.lastSequence,
    );
  }

  @override
  Future<void> completeTrack(Track track) async {
    await completeTrackIdempotently(
      track: track,
      idempotencyKey: track.id,
    );
  }

  @override
  Future<void> completeTrackIdempotently({
    required Track track,
    required String idempotencyKey,
  }) async {
    // Send an idempotent completion request to your backend.
  }
}
```

Pass it when you open the controller:

<!-- sample: continues class MyTrackUploader -->
```dart
Future<TrackingController> openWithUploads() => TrackingClient.open(
      owner: TrackingOwner(userId: userId, organizationId: organizationId),
      uploader: MyTrackUploader(),
    );
```

Uploads run while your app does, also when it is hidden. After the phone ended
the app, recording goes on without Flutter, and points and uploads wait until
the app opens again.

New points are sent after 25 of them or two minutes, whichever comes first, and
every five minutes and at the start of a stop while the app is hidden, because
each upload costs as much energy as minutes of recording. If somebody follows
the route live, set `TrackingConfig.batchMaxAge` or `batchPointCount`: your
values apply while the app is hidden, too. A phone that sleeps sends them when
it wakes for the next position, at a stop up to a quarter of an hour later. On Android the phone stays awake for at most 30 seconds per
batch, so give your HTTP client a shorter time limit.

Accepted points remain in a SQLite outbox until acknowledged. Retries use
persisted leases, bounded batches, exponential backoff, jitter, and stable
idempotency keys. Discovery and draining stay inside the bound owner scope.
Your server must still enforce idempotency and sequence semantics.

## Runtime configuration updates

`tracking.liveConfig` changes the settings of the route that is being
recorded. The route goes on recording meanwhile, also
when the app is in the background. Fixes recorded before the change are decided
with the old settings, and a new immutable epoch says from which fix on the new
ones apply:

```dart
final result = await tracking.liveConfig.updateTrackingConfig(
  const TrackingConfig(accuracy: TrackingAccuracy.medium),
);
print('active configuration epoch: ${result.epoch.epochNumber}');
```

When the phone refuses the change, the call throws and the route keeps the
settings it had. Individual `TrackingConfig` values continue to override only
their matching preset values. Existing points remain associated with their
original epoch.

## Host application tests

Testing utilities are deliberately kept out of the normal runtime import:

```dart
import 'package:flutter_background_location_tracker/flutter_background_location_tracker.dart';
import 'package:flutter_background_location_tracker/flutter_background_location_tracker_testing.dart';

final fake = FakeTrackingController(
  owner: const TrackingOwner(userId: 'test-user', organizationId: 'test-org'),
);
```

The testing library also provides `DeterministicTrackingClock`, synthetic
walking/stationary routes, common permission fixtures,
`TemporaryTrackRepositoryFixture`, a faultable `FakeTrackerAdapter`, a
filesystem-free `FakeExportFileWriter`, and interrupted-session seeding. The
fake supports deterministic ready → Start → point → Pause → Resume → Complete
widget flows and records calls so tests can prove a readiness check did not
prompt or start native capture. See `example/test/widget_test.dart`.

`onSetupStep` plays the user during setup: it receives the step the app asked
for and returns the readiness afterwards. Without it a request changes nothing,
like a user who refuses. `FakeTrackingTripController` does the same for
multi-day Trips. `example/test/setup_and_trip_flow_test.dart` uses both to go
from a fresh install to recording.

### Provider, Riverpod, and Bloc

Keep the controller application-scoped regardless of state framework. The
package adds no dependency on any of them:

<!-- sample: not compiled, needs provider, flutter_riverpod and bloc -->
```dart
// Provider: create once above MaterialApp; do not auto-dispose while active.
Provider<TrackingController>.value(value: tracking, child: const App());

// Riverpod: expose the already-open owner-bound instance.
final trackingProvider = Provider<TrackingController>((ref) => tracking);

// Bloc: subscribe once, then translate package snapshots into app state.
subscription = tracking.sessionStream.listen(
  (session) => add(TrackingSessionChanged(session)),
);
```

Widgets should render `session.allowedActions`; framework state must not invent
a second lifecycle machine. Cancel UI subscriptions when widgets/blocs are
disposed, but dispose the application controller only after Pause or Complete.

## Trying it on an emulator

An emulator is enough to try your screens, but it must report a speed. When
only the position changes, an Android emulator says "speed 0, standing still",
and the package rightly records a stop: the distance stays 0. Run this first,
then press Start in your app; a jump from the emulator's old position would
count as part of the route:

```shell
# A ride of 100 seconds at 13 knots (24 km/h). The values are longitude,
# latitude, altitude, satellites and speed in knots.
for i in $(seq 100 199); do adb emu geo fix 4.9$i 52.3780 2 9 13; sleep 1; done
```

On the iPhone simulator, choose a moving location such as **Features >
Location > City Run**. Neither shows how a real phone behaves in the background
or how much battery recording uses; test both on phones.

## Disposing the client

Cancel your stream subscriptions and dispose the client only after the active
track has been paused or completed:

```dart
await statusSubscription.cancel();
await pointSubscription.cancel();
await activitySubscription.cancel();
await tracking.dispose();
```

`dispose()` deliberately throws while a route is being recorded (a
`TrackingException` with the code `invalid_state`), so the host does not
silently detach from a live session.

## Common issues

### Location permissions

The error code `not_ready` means something recording needs is missing: Location Services, precise location, location
**Allow all the time** (**Always** on iOS), or notifications on Android 13 and
later. Call `prepareToRecord()` from a tap. When `needsSettings` is true, the
user has to change it in Settings; `openSetupSettings()` opens the page.

On an iPhone notifications are optional. They tell the user when a recording
has stopped.

### Battery optimization

Some Android phones stop background apps to save power, even with a
foreground service. If routes are interrupted while the phone is locked, let
the user open the setting with
`openSettings(TrackingSettingsDestination.batteryOptimization)`. Recording does
not require the exemption, so ask only when it helps. Some makers have
switches of their own: [phones that stop
apps](platform_setup.md#phones-that-stop-apps).

The setting **Restricted** is different: Android then stops every recording
soon after it starts, so Start is refused. `openSetupSettings()` opens the page
that lifts it.

### Background App Refresh

An iPhone starts an app it has ended again only while **Settings → General →
Background App Refresh** is on, for the phone and for your app. Low Power Mode
switches it off. Recording itself does not need it, so the readiness issue
`background_refresh_off` is a hint and never blocks Start: without it, a route
waits until the user opens the app.

### Troubleshooting

- **No route starts on iOS.** Compare the app with
  [Platform setup](platform_setup.md): the `location` background mode and the
  `Info.plist` texts are required.
- **`google_play_services_unavailable`.** The Android phone has no Google Play
  services, which the package needs for its location. The route is kept as
  interrupted.
- **The `native_journal` check fails.** The store of fixes waiting for Flutter
  cannot be used, most often because the phone's storage is full. Free some
  space, then resume the route.

### `tracking_already_active` or `already_tracking`

Use one application-scoped controller and drive the UI from `sessionStream`.
Do not call native Start directly. Prefer `startOrRecoverTrack(...)` to reuse or
resume the same owner's route; use `resolveOwnerConflict(...)` only after an
explicit confirmation when the redacted blocker belongs to a previous owner.

### Export says only completed tracks are allowed

Complete the track before exporting, or explicitly set
`allowIncompleteTrackSnapshot: true` when a snapshot is intentional.

### No activity classification

Activity permission is separate from location permission. The route can still
record, but adaptive stationary detection stays conservative when motion data
is unavailable.

### Export is missing a pause-to-resume connection

This is expected in `preserveEvidenceSegments` and
`mergeAutomaticCallbackGaps`: a user pause, interruption, permission loss, or
overnight boundary is real evidence, not an automatic callback gap. Select
`connectAllChronologicalPoints` only when the UI clearly labels inferred
connectors and does not present their length as measured distance.
