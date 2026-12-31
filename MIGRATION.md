# Migration guide

## From 1.x to 2.0

Most apps change no code. The API of 1.x still works, stored routes are
upgraded when the app first opens, and their points never change. Check these
points:

| What changed | What to do |
|---|---|
| Flutter 3.44 (Dart 3.12) or later is required | Upgrade Flutter |
| Routes are left out of phone backups | Tell users, or set `TrackingConfiguration.includeRoutesInBackup: true` |
| The route database moves once: on Android to the no-backup folder, on iOS from Documents to Application Support | Nothing, unless your app opens the file itself: ask the package instead |
| A route waits while the phone withholds the location, instead of ending | Show `session.captureBlocker` with a button for `openSetupSettings()`; the lifecycle stays `tracking` |
| On iOS a new route goes on by itself after iOS ended the app | Nothing. Pass `iosTerminationRecoveryMode: IosTerminationRecoveryMode.interrupted` to leave it to the user, as in 1.x |
| Both systems tell the user when a recording has stopped. `prepareToRecord()` asks an iPhone user once for notifications | Translate the texts if your app is not in English ([Platform setup](doc/platform_setup.md)) |
| Totals still being calculated are returned at once | Show a hint while `RouteSummary.isPending` or `TripSummary.isPending` is true, and read again on a `trackHistoryEvents` update |
| **Stop** in the Android notification ends the day of a multi-day Trip | Offer **Continue** and **Complete Trip** for `suspended` Trips; name the button with `androidNotificationStopLabel` |
| Release builds record clean routes | To see gaps, quality events or rejected points in a release build, set `recordingDetail: RouteRecordingDetail.full` |
| `high` and `precised` record one fix per `movingInterval`, whatever the distance | Set a longer `movingInterval` if you used `movingDistanceFilterMeters` to get fewer points: it thins out only `low` and `medium` now |
| While the app is hidden, points are uploaded every five minutes, and Android delivers fixes in batches of 30 seconds | If somebody follows the route live, set `TrackingConfig.batchMaxAge` or `batchPointCount` |
| Stops are recorded: stays of five minutes or more | Change `TrackingConfig.minimumStopDuration` if your product needs another limit |
| Exports contain stops and a route summary | Set `TrackExportOptions(includeStops: false)` if a reader of yours cannot handle them |
| Export files are named after the route identifier | Pass `fileName` to keep your own names |
| `exportTrack` and `deleteExport` report every problem as a `TrackingException`, for example `export_track_incomplete` | Catch that instead of `PlatformException` and `StateError` |
| Start, Pause, Resume, Complete and `dispose()` report what they find at run time as a `TrackingException`: `no_current_track`, `invalid_state`, `tracking_already_active`, `track_not_found_in_owner_scope`, `route_storage_unavailable` (a full storage) and `native_call_timeout` | Catch that instead of `StateError`, `TimeoutException` and the database's own error |
| `TrackingPermissionException` is a `TrackingException` now, with the code `not_ready` | Where you catch both, put it first |

**Distance.** Routes recorded by 1.x are decided again in the background under
the current rules. The result is stored beside the recording and can be
removed. Show `RouteSummary.displayDistanceMeters`; it is the corrected
distance where there is one. `Track.totalDistanceMeters` and uploads keep the
recorded value.

**Permissions.** Replace your permission code with one call from the Start
button:

```dart
final readiness = await tracking.prepareToRecord(
  explainBackground: () => showBackgroundLocationDialog(context),
);
if (readiness.canStart) {
  await tracking.startNewTrack(request);
} else if (readiness.needsSettings) {
  await tracking.openSetupSettings();
}
```

Your explanation comes once, before the first question about the location, as
Google Play requires.

**Casts.** `tracking as TrackingExportController` and the like still work.
Getters say the same: `tracking.exports`, `tracking.privacy`,
`tracking.summaries`, `tracking.maps`.

**Trips.** `session.currentTrip` is the Trip of the day, or the one waiting
for its next day, and `allowedActions` has `canEndDay`, `canContinueTrip` and
`canCompleteTrip`. Code that looked the Trip up itself can go.

**Export, abort and erase.** The controller from `TrackingClient.open()` has
them now, so you no longer build the services yourself:

```dart
final operation = await tracking.exports.exportTrackV2(
  TrackExportRequest(trackId: trackId, format: TrackExportFormat.gpx),
);
await tracking.privacy.abortCurrentTrack(
  const AbortTrackRequest(reason: 'operator_cancelled'),
);
```

**Tests.** `FakeTrackingTripController` in
`flutter_background_location_tracker_testing.dart` replaces a hand-written
fake for multi-day Trips. The fakes refuse what the real client refuses, with
its codes: a start without a permission throws `not_ready`, no longer
`tracking_not_ready`.

**Imports.** Every name of 1.x is still in the main import. Contracts and
records that only a storage or phone implementation of your own needs, such as
`RouteSummaryRepository`, are in
`flutter_background_location_tracker_advanced.dart`. If an unpublished build of
2.0 gave you one of them through the main import, change that import line.

**Going back.** A database opened by 2.0 cannot be opened by 1.x. Export or
upload the routes before you downgrade a test phone.

## Package rename

Use `flutter_background_location_tracker` in `pubspec.yaml` and imports. The
native Android namespace remains `com.samir.flutter_background_location` so an
upgrade can restore existing native state.

## Accuracy preset retuning

The four preset names remain source-compatible, but their resolved sampling
values are intentionally more accuracy-focused. Version 7, the current one,
uses moving intervals of 20/10/5/3 seconds for
`low`/`medium`/`high`/`precised`. `high` and `precised` record one fix per
interval whatever the distance, and one more at a turn; `low` and `medium` also
wait for 20 and 10 m of movement. Stationary sampling is denser as well.
Explicit walking, cycling, and vehicle intent uses a 3-second interval and does
not enter stationary sampling from an unreliable pocket activity label.

Vehicle intent widens only the acceptance envelope—not the native request—to
35 m for `high` and 25 m for `precised`. This retains more navigation-grade
urban/pocket callbacks while keeping walking-oriented defaults at 20 m and
15 m respectively.

Applications that depend on the older battery-oriented values should pass
explicit intervals, native `locationAccuracy`, and
`maximumAcceptedAccuracyMeters`, and with `low` and `medium` distance filters.
Explicit values continue to take precedence over the preset. New configuration
epochs record preset-definition version 6.

## Schema 14 measured-distance repair

Schema 14 recomputes each segment from its chronological accepted coordinates,
then rolls those totals up to Tracks and Trips. Earlier builds drew an edge
between accepted points in the same retained segment but excluded that edge
from distance whenever rejected fixes intervened. This could make a visually
complete route report roughly half its actual geometry length.

The migration is bounded and idempotent. It measures only within canonical
segments; Pause, interruption, process-restart, and overnight presentation
connectors remain excluded.

## Legacy client to owner-bound controller

Existing code remains supported:

```dart
final tracking = TrackingClient();
await tracking.initialize();
final id = await tracking.startTrack(
  userId: userId,
  organizationId: organizationId,
);
```

New code should bind the authenticated owner once and use explicit Start
semantics:

```dart
final tracking = await TrackingClient.open(
  owner: TrackingOwner(userId: userId, organizationId: organizationId),
);
final result = await tracking.startNewTrack(
  TrackStartRequest(
    owner: tracking.currentOwner,
    routeId: 'Morning route',
  ),
);
```

Use `startOrRecoverTrack` when a Start gesture should recover the same owner's
active/paused/interrupted route. `startNewTrack` instead returns a typed
`active_track_conflict` and never silently resumes.

## Parallel streams to one replaying session

Replace separate status/activity/current-route button logic with
`sessionStream` and `TrackingSessionSnapshot.allowedActions`. Legacy streams
remain available; status/session replay current state, while activity and point
streams are live event streams.

## Permissions

Replace automatic `permissions(request: true)` flows with
`prepareToRecord()`, called from a visible user gesture (see
[From 1.x to 2.0](#from-1x-to-20)). For a screen of your own, combine
`checkReadiness()` (read-only), `requestNextPermission()` and
`openSetupSettings()`, one step per tap.

## History and exports

Use `listTrackPage(TrackQuery(...))` for route lists. Keep
`loadTrackBundle(trackId)` for a selected map route; long-route exporters use
the bounded V2 export service. Existing `listTracks()` and
`TrackExportResult.path` stay available.

## Schema 12 continuity and multi-day Trips

Schema 12 is additive. Existing Tracks, segments, points, configuration epochs,
outbox records, managed exports, and derived geometry remain unchanged. Each
existing Track receives one implicit owner-scoped Trip/leg membership row.

Existing `TrackingClient.open()` integrations remain source-compatible. To
present a journey once while completing each day independently, opt into:

```dart
final TrackingTripController tracking = await TrackingClient.openWithTrips(
  owner: TrackingOwner(userId: userId, organizationId: organizationId),
);
```

Replace final completion at the end of each day with `endCurrentDay()`, call
`continueTrip()` the next morning, and call `completeTrip()` only at the final
destination. Do not reopen completed Track rows; a continuation creates a new
immutable daily leg. Use `listTripPage()` for normal history and `exportTrip()`
for one GeoJSON/KML/GPX artifact.

The old `largeGapThreshold` remains decodable, but elapsed accepted-point time
alone no longer proves a capture interruption. New configuration separates
provider-fix age, callback-health warning, accepted-geometry gap diagnostics,
and continuity fallback policy. Map/export clients that want the corrected
normal presentation should select
`RouteGeometryContinuity.mergeAutomaticCallbackGaps`; raw evidence remains
available through `preserveEvidenceSegments`.

## Schema 13 activity, sensor fusion, quality runs, and presentation

Schema 13 is additive and migrates automatically. Existing Trips default to
`MultiDayRoutePresentation.separateRecordedParts`, existing configurations
decode with `RouteCaptureIntent.adaptive` and
`MotionFusionMode.platformActivityOnly`, and raw Track/point coordinates are
not rewritten.

New point columns preserve activity source, raw type, probable distribution,
age/freshness, and relevant foreground/power state. Coordinate-free fused
motion transitions and bounded probe summaries use `track_motion_evidence`;
the store retains at most 512 summaries per Track and never stores raw sensor
vectors. Consecutive rejected fixes are grouped in `track_quality_runs` so a
single minor rejection need not appear as a broken route marker.

For a known walking workflow, opt in explicitly:

```dart
const TrackingConfig(
  accuracy: TrackingAccuracy.high,
  captureIntent: RouteCaptureIntent.walking,
  motionFusionMode: MotionFusionMode.lowPowerSensorFusion,
);
```

To preserve the old topology, omit `routePresentation`. To join only the end
of one day to the start of the next, pass
`MultiDayRoutePresentation.connectDailyLegs` in `TripStartRequest`. A connected
line is presentation-only; it does not add raw points or measured distance.

Built-in derived geometry now also accepts
`algorithm: 'uncertainty_weighted_smoothing'`. Hosts can implement
`RouteGeometryProcessor` for opt-in road/footpath alignment. Processor pages
are bounded and overlapping; invalid, distant, missing, or low-confidence
matches fall back to raw anchors. Host applications remain responsible for
network consent, credentials, licensing, cancellation, and privacy policy.

## Runtime configuration

Call `tracking.liveConfig.updateTrackingConfig`. The route goes on recording
while the package gives the phone the new settings and activates an immutable
configuration epoch; changing a `TrackingConfig` object in host memory does not
update an active route.

Adaptive behavior remains opt-in. Start with `AdaptiveBatteryMode.shadow`, set
explicit `AdaptiveFidelityBounds`, and only enable apply mode after comparable
physical route/battery evidence. Disable through
`AdaptiveTrackingCoordinator.disableAndRestore()` so rollback creates a normal
configuration epoch.

## Raw and derived geometry

Existing `loadTrackBundle()` and exports remain raw. Use
`tracking.geometry` to create/list/delete immutable derivation runs,
then pass `TrackGeometrySelection.derived(run.id)` explicitly to map or V2
export APIs. Deleting a run never deletes or rewrites raw points. The legacy
materializing exporter rejects derived selection; use V2 for bounded derived
exports.

## iOS termination recovery

Since 2.0 the default is `IosTerminationRecoveryMode.significantChange`: a new
route goes on by itself after iOS ended the app, once the phone has moved about
500 m. Sampling does not change. A route that was recording during the upgrade
keeps the mode it was started with. Pass
`IosTerminationRecoveryMode.interrupted` for the manual Resume of 1.x.

The package now starts itself for this. A call of
`FlutterBackgroundLocationPlugin.prepareTerminationRecovery()` in your
`AppDelegate` still works and is no longer needed. It takes **Always** and
Background App Refresh. Swiping the app away stops the recording, usually until
the app is opened again; some iOS versions start it again after about 500 m, so
only Pause or Complete ends a recording for certain.

## Tests

Import `flutter_background_location_tracker_testing.dart` from tests and use
`FakeTrackingController` for widget state or `FakeTrackerAdapter` when testing
a real client/storage integration. Deterministic clocks, synthetic routes,
permission fixtures, interrupted-state seeding, a temporary SQLite fixture,
and a faultable in-memory export writer are also available. No method-channel
mock is required.
