# Configuration

Every option of `TrackingConfiguration` (the package) and `TrackingConfig` (one
route), the accuracy presets, history retention, phone backups, battery
behavior and mock-location evidence. Back to the [README](../README.md).

## Package configuration

Pass a `TrackingConfiguration` once, when the app opens the package. None of
its options has to be set:

| Option | Default | Purpose |
|---|---:|---|
| `defaultTrackingConfig` | `TrackingConfig()` | The [tracking configuration](#tracking-configuration) of every route started without one |
| `recordRetentionPolicy` | `keepAll` | Whether older routes are kept ([below](#retaining-track-history)) |
| `includeRoutesInBackup` | `false` | Whether the phone's own backup contains the routes ([below](#phone-backups)) |
| `storageWarningBytes` | none | Size of the route database from which `currentHealth.issues` contains `route_storage_large` ([below](#storage-and-old-routes)) |
| `recordingDetail` | `automatic` | How much is stored beside the route: everything in debug builds, a clean route in profile and release builds ([details](route_details.md#release-builds-record-a-clean-route)) |
| `databaseName` | `flutter_background_location.sqlite` | File name of the route database. Never change it in a published app: the routes stay in the old file |
| `exportDirectoryName` | `flutter_background_location` | Folder of the exported files |
| `maximumUploadBatchPointCount` | 100 | Most points in one upload batch |
| `maximumUploadBatchBytes` | 256 KiB | Largest size of one upload batch |
| `uploadLeaseDuration` | 2 minutes | Time limit of one call to your uploader; afterwards the batch counts as failed and is sent again |
| `uploadInitialBackoff` | 5 seconds | Wait after the first failed upload; it doubles with every further one |
| `uploadMaximumBackoff` | 15 minutes | Longest wait between two attempts |
| `uploadRecoveryInterval` | 30 seconds | How soon the package looks for uploads left over from before; doubles to 15 minutes |

## Retaining track history

The default `keepAll` policy retains every recorded route so it remains
available in track history:

```dart
const TrackingConfiguration(
  recordRetentionPolicy: TrackRecordRetentionPolicy.keepAll,
);
```

Choose `keepLatestOnly` when the product should discard older routes as soon as
a new route starts:

```dart
const TrackingConfiguration(
  recordRetentionPolicy: TrackRecordRetentionPolicy.keepLatestOnly,
);
```

Retention is selected when the client is created. Do not dispose and recreate
the client while native tracking is active. When the app uploads routes, a
route that is not uploaded yet stays until it is.

## Storage and old routes

The package never deletes a route by itself, except with `keepLatestOnly`. An
hour on the move takes about half a megabyte in a release build, a stop much
less. `tracking.storage` shows what is used and deletes old routes when the
user asks for it:

```dart
final use = await tracking.storage.storageUse();
print('Routes: ${use.databaseBytes ~/ 1000000} MB');

final lastYear = DateTime.now().subtract(const Duration(days: 365));
final preview = await tracking.storage.previewRoutesBefore(lastYear);
// Show how many go (preview.routes) and which stay (preview.kept). Then:
await tracking.storage.deleteRoutesBefore(lastYear, confirmed: true);
```

- It deletes the routes and Trips of the signed-in person that ended before
  the date.
- These stay, and `keptBecause` says why: a Trip that can still be continued
  (`not_ended`), a route not uploaded yet (`not_uploaded`) and one with export
  files (`has_exports`).
- `storageUse()` counts the routes of every account on the phone. Apple allows
  `freeBytes` on the phone only: do not send it anywhere.
- Set `storageWarningBytes` to hear when the routes take up too much. Below
  100 MB of free space, `currentHealth.issues` contains `device_storage_low`,
  because a full phone stores no more fixes.

For a deleted account, `tracking.storage.eraseEverything(confirmed: true)`
removes everything of the signed-in person; see
[Erasing a person](export.md#erasing-a-person).

## Phone backups

Routes show where somebody has been, so by default they stay on the phone:
they are left out of Google's backup, transfer to a new phone, iCloud and
computer backups. **A lost or replaced phone then loses every route that was
not uploaded or exported.** Tell your users, or include the routes:

```dart
const TrackingConfiguration(includeRoutesInBackup: true);
```

- On Android the backup of one app is limited to 25 MB, which a few weeks of
  routes can exceed. Android then stops backing up all of the app's data, not
  only the routes.
- The choice can change between app versions. Android moves the database file
  once, the next time it opens; when it cannot, the database stays where it is
  and nothing is lost. iOS marks the files each time they open.
- On iOS the database lies in the app's Application Support folder, where
  neither the Files app nor a computer shows it. An older version kept it in
  Documents; the package moves it once.
- Exported files on the iPhone follow the same choice: backups leave them out
  unless `includeRoutesInBackup` is set.
- When the phone could not apply the choice, `currentHealth.issues` contains
  `route_backup_choice_not_applied`.
- A repository you pass to `TrackingClient.open` is yours to place.
- A backup restored on another phone may bring back the package's settings
  without the routes. The package clears what is left of the old recording,
  and the next route starts normally.

## Tracking configuration

Use the `accuracy` preset for a complete battery/precision profile. `high` is
the default and now favors dense, navigation-grade route capture:

```dart
const balanced = TrackingConfig(accuracy: TrackingAccuracy.medium);

const customized = TrackingConfig(
  accuracy: TrackingAccuracy.low,
  locationAccuracy: TrackingAccuracy.high,
  movingInterval: Duration(seconds: 20),
  movingDistanceFilterMeters: 10,
);
```

Individual values take precedence over the preset. In `customized`, the native
provider uses high accuracy and the moving interval/filter use the supplied
values, while stationary values still come from the low profile.

| Preset | Moving interval | Moving filter | Native request | Stationary interval | Stationary filter | Accepted accuracy |
|---|---:|---:|---|---:|---:|---:|
| `low` | 20 seconds | 20 m | Balanced / nearest 10 m | 2 minutes | 75 m | 100 m |
| `medium` | 10 seconds | 10 m | High / best | 1 minute | 50 m | 60 m |
| `high` (default) | 5 seconds | None | High / best | 15 seconds | 10 m | 20 m |
| `precised` | 3 seconds | None | High / navigation | 15 seconds | 10 m | 15 m |

`high` and `precised` record one fix per moving interval, whatever the
distance, and one more where the route turns. For fewer points set a longer
`movingInterval`: a larger `movingDistanceFilterMeters` does not thin them out,
it only says how far a turn must lie from the last fix. `low` and `medium` wait
for the filter's distance.

Android and iOS translate the native request to the closest platform accuracy;
the table shows Android/iOS terminology. Presets are starting points, not
callback guarantees or universal recommendations. The accepted-accuracy column
is the preset's `maximumAcceptedAccuracyMeters`; it is available directly as,
for example, `TrackingAccuracy.high.maximumAcceptedAccuracyMeters`.

| Option | Default | Purpose |
|---|---:|---|
| `accuracy` | `high` | Supplies all preset sampling and accepted-accuracy values |
| `locationAccuracy` | `precised` for the default `high` preset | Overrides only Android/iOS native request accuracy |
| `movingInterval` | 5 seconds | Requested interval while moving |
| `movingDistanceFilterMeters` | 5 m | `low`, `medium`: movement before the next fix. `high`, `precised`: movement before a turn counts |
| `stationaryInterval` | 15 seconds | Requested interval while stationary |
| `stationaryDistanceFilterMeters` | 10 m | Minimum stationary displacement |
| `maximumAcceptedAccuracyMeters` | 20 m | Reject fixes with poorer reported accuracy |
| `turnCaptureDegrees` | 45° (High, Precised), off (Medium, Low) | Record a fix between the regular ones when a moving route turns this far |
| `maximumPlausibleSpeedMetersPerSecond` | 70 m/s | Flag implausible point-to-point speed |
| `stationaryConfirmationDuration` | 90 seconds | Still evidence required before low-power mode |
| `stationaryProbeDisplacementMeters` | 30 m | GPS displacement check for stationary entry/exit |
| `stationaryConfidenceThreshold` | 75 | Minimum still confidence |
| `movingConfidenceThreshold` | 60 | Minimum movement confidence |
| `movingConfirmationCount` | 1 | Movement events required to exit stationary mode |
| `activityRecognitionInterval` | 5 seconds | Requested native activity update interval |
| `activityFreshnessThreshold` | 30 seconds | Expire stale activity labels and use the moving fallback |
| `motionEvidenceFreshness` | 30 seconds | Expire stale fused-motion evidence |
| `maximumProviderFixAge` | 5 minutes | Reject genuinely stale provider fixes while retaining delayed background batches |
| `mockLocationPolicy` | `flag` | Allow, flag, or reject detected mock fixes |
| `minimumStopDuration` | 5 minutes | Shortest stay that counts as a [stop](route_details.md#stops) |
| `captureIntent` | `adaptive` | Saves battery while still and records stops. `walking`, `cycling` and `vehicle` record every 3 seconds and never rest ([details](route_details.md#capture-intent-and-motion-evidence)) |
| `stationaryLocationAccuracy` | like `locationAccuracy` | Native request accuracy while the route rests |
| `firstFixTimeout` | 45 seconds (`precised` 30, `medium` 90, `low` 120) | Wait for the first fix before the session reports `firstFixTimedOut`. Recording goes on |
| `callbackHealthWarningThreshold` | 2 minutes | Silence between two fixes that is recorded as a possible gap |
| `acceptedGeometryGapThreshold` | 5 minutes | Time between two accepted fixes that is recorded as a possible gap |
| `continuityPolicy` | `conservative` | Whether a gap nothing explains splits the route. `preferContinuous` joins it while the recording was active |
| `motionFusionMode` | `platformActivityOnly` | `lowPowerSensorFusion` adds steps and significant motion, `enhancedSensorFusion` also short accelerometer and gyroscope probes. iPhone apps need the motion text in `Info.plist` |
| `sensorProbeDuration`, `sensorProbeCooldown`, `sensorProbeMaximumDurationPerHour` | 4 seconds, 20 seconds, 3 minutes | Limits of those probes: length, pause between two, and total per hour |
| `staleActivityFallback`, `unknownMotionFallback` | `keepMovingProfile` | What to do when the activity reading is old or says nothing: record at the moving rate, or keep the current one (`preserveCurrentProfile`) |
| `batchPointCount`, `batchMaxAge` | 25, 2 minutes | How often an optional uploader is called: whichever comes first. With these defaults only every 5 minutes while the app is hidden; values of your own always apply |
| `iosTerminationRecoveryMode` | `significantChange` | Whether a route goes on by itself after iOS ended the app; `interrupted` leaves it to the user ([details](platform_setup.md#when-ios-takes-the-location-away-or-ends-the-app)) |
| `androidNotificationTitle`, `androidNotificationText` | "Location tracking active", "Recording your route" | Text of the Android notification |
| `androidNotificationPauseLabel`, `androidNotificationStopLabel` | "Pause"; "Finish", or "End day" during a multi-day Trip | Text of its two buttons, for your language. A text of your own for the second button is shown for both of its meanings; without one, translate the strings `flutter_background_location_finish` and `flutter_background_location_end_day` |

Operating systems may batch, delay, coalesce, or skip callbacks. Shortening an
interval does not guarantee that frequency. `high` and especially `precised`
can materially increase battery use and should be enabled only when dense route
geometry is necessary. On Android, the host may offer a user-initiated shortcut
to battery-optimization settings, but must not imply that exemption is required
or automatically granted.

## Activity and battery behavior

Native motion APIs report the best available activity class. They do not prove
that the device owner is a driver, passenger, or rider. Cycling is the closest
standard two-wheeler signal; a motorcycle or scooter commonly appears as
`inVehicle`, not `onBicycle`.

The plugin enters the stationary profile only after sustained, confident still
activity plus low GPS displacement. It returns to moving mode after movement
evidence or sufficient displacement. If activity permission or reliable motion
evidence is unavailable, it remains on the moving profile.

New `high` and `precised` routes save more, without a setting:

- **At a stop.** When what looked like leaving was none, such as walking to the
  next room, GPS goes back to the stop's rate after 90 seconds. After ten
  minutes at one place an Android phone uses Wi-Fi and cells instead of
  satellites, and the first hint of movement brings them back. An iPhone
  lowers its accuracy to 10 m there, which can keep the satellites on.
- **On the move (Android).** While the app is hidden, fixes arrive in batches
  of 30 seconds. They are the same fixes; an app that is killed can lose the
  last batch. When the user opens the app they arrive one by one again.
- **Between fixes (Android).** The phone may sleep; see
  [Google's wake-lock limit](platform_setup.md#googles-wake-lock-limit).

Battery results depend on the device, OS version, OEM policy, satellite and
network conditions, route, screen use, and configuration. Measure route
fidelity and battery drain together on the same devices your users carry.

### Bounded adaptive policy

Adaptive changes are disabled unless the host constructs a versioned policy.
The default policy mode is `shadow`: it reports a proposed profile without
changing native capture. Fidelity bounds cap every interval/filter and the
engine always preserves the static configuration's
`maximumAcceptedAccuracyMeters` and `mockLocationPolicy`.

```dart
final engine = AdaptiveBatteryPolicyEngine(
  staticConfig: const TrackingConfig(accuracy: TrackingAccuracy.high),
  policy: const AdaptiveBatteryPolicy(
    version: 1,
    mode: AdaptiveBatteryMode.shadow,
    bounds: AdaptiveFidelityBounds(
      leastAccurateProfile: TrackingAccuracy.medium,
      maximumMovingInterval: Duration(seconds: 30),
      maximumMovingDistanceFilterMeters: 25,
      maximumStationaryInterval: Duration(minutes: 3),
      maximumStationaryDistanceFilterMeters: 100,
    ),
  ),
);
final coordinator = AdaptiveTrackingCoordinator(
  controller: tracking.liveConfig,
  engine: engine,
);
final decision = await coordinator.observe(
  AdaptiveBatteryObservation(
    observedAt: DateTime.now(),
    batteryPercent: batteryPercent,
    charging: charging,
    lowPowerMode: lowPowerMode,
  ),
);
print(decision.toRedactedMap());
```

Move to `AdaptiveBatteryMode.apply` only after shadow traces and physical
battery/route benchmarks justify it. Applied transitions use immutable runtime
configuration epochs, minimum residence time, and a maximum transition rate.
`disableAndRestore()` returns to the static policy through the same atomic
epoch path.

## Mock-location interpretation

Every point exposes `mockAssessment`:

- `detected`: the operating system marked this exact fix as mocked or
  simulated;
- `notDetected`: the signal was available and clear for this fix;
- `unavailable`: the signal was unavailable for this fix.

Android uses `Location.isMock` or the legacy mock-provider flag. On iOS 15 and
later, the plugin reads `CLLocation.sourceInformation.isSimulatedBySoftware`.

`notDetected` is evidence, not proof that a coordinate is genuine. Rooted or
jailbroken devices, external accessories, GNSS/RF spoofing, and other methods
may evade platform signals. Do not use this value as the sole fraud or safety
decision.

