# flutter_background_location_tracker

Durable, battery-aware route tracking for Android and iOS. Record a route from
**Start** to **Finish** in the foreground and background, keep it in SQLite,
and get its stops, steps, distance and moving time without computing anything,
then export it as GeoJSON, KML or GPX.

> Background location is privacy-sensitive and controlled by the operating
> system. Callback intervals and process lifetime are never guaranteed. Test
> your exact configuration on real devices before releasing it.

<table>
  <tr>
    <td align="center"><img src="https://raw.githubusercontent.com/amias-samir/flutter_background_location/main/screenshots/home.png" width="200" alt="Home screen before a route, with the accuracy, the travel mode and the Start button"/></td>
    <td align="center"><img src="https://raw.githubusercontent.com/amias-samir/flutter_background_location/main/screenshots/tracking.png" width="200" alt="Recording day 2 of a Trip: a large distance, the time, stops and steps, with Pause and Finish"/></td>
    <td align="center"><img src="https://raw.githubusercontent.com/amias-samir/flutter_background_location/main/screenshots/finish.png" width="200" alt="A sheet that asks whether the day or the whole Trip is finished"/></td>
    <td align="center"><img src="https://raw.githubusercontent.com/amias-samir/flutter_background_location/main/screenshots/between_days.png" width="200" alt="Between two days: Start day 2 or Finish"/></td>
  </tr>
  <tr>
    <td align="center">Ready to start</td>
    <td align="center">Recording</td>
    <td align="center">Finish the day or the Trip</td>
    <td align="center">Between two days</td>
  </tr>
  <tr>
    <td align="center"><img src="https://raw.githubusercontent.com/amias-samir/flutter_background_location/main/screenshots/preferences.png" width="200" alt="Accuracy picker"/></td>
    <td align="center"><img src="https://raw.githubusercontent.com/amias-samir/flutter_background_location/main/screenshots/history.png" width="200" alt="Recorded Trips with distance, moving and stopped time, and steps"/></td>
    <td align="center"><img src="https://raw.githubusercontent.com/amias-samir/flutter_background_location/main/screenshots/map.png" width="200" alt="Map of a Trip with numbered stops and a filter by day"/></td>
    <td align="center"><img src="https://raw.githubusercontent.com/amias-samir/flutter_background_location/main/screenshots/map_stops.png" width="200" alt="Route sheet of one day with figures, legend and stop list"/></td>
  </tr>
  <tr>
    <td align="center">Accuracy</td>
    <td align="center">Recorded Trips</td>
    <td align="center">A Trip on the map</td>
    <td align="center">One day and its stops</td>
  </tr>
</table>

<sub>Screenshots from the bundled example app on Android (debug build; debug
builds add diagnostic views such as gap markers and route views).</sub>

## Features

- **Capture:** foreground and background recording with Pause, Resume and
  Complete, an Android foreground service, and a native journal that keeps
  every fix until the route database has stored it.
- **Clean routes:** adaptive sampling that saves battery while still, stop
  detection that keeps indoor jitter out of the route and its distance, turn
  capture at junctions, and the same decisions on every phone.
- **Route details stored for you:** distance, moving, stopped and paused time,
  stops with their place and times, steps, speeds, quality events and gaps.
- **Multi-day Trips:** End day and Continue trip, shown and exported as one
  journey.
- **Export:** GeoJSON, KML and GPX with stops and summaries, offline
  conversion between the three formats, and an optional cleaned view.
- **Evidence, not guesses:** activity classification, mock-location evidence
  per fix, and typed gaps. Nothing is interpolated into the recorded points.
- **Release-ready:** release builds keep a clean, lightweight route; debug
  builds keep everything for field testing.
- **Lightweight:** no HTTP client, map SDK or state-management dependency. An
  optional, host-supplied uploader gets durable, ordered, at-least-once
  batches.

## Platform support

| Platform | Minimum | Native implementation |
|---|---:|---|
| Flutter | 3.44 (Dart 3.12) | |
| Android | 7.0 (API 24) with Google Play services | Fused Location Provider, Activity Recognition, foreground service |
| iOS | 15.0; 13.0 with Flutter 3.44 | Core Location and Core Motion |

The two system versions are Flutter's own minimum; the package itself would
run on Android 5 and iOS 13. The Android plugin targets Java 17 and compile
SDK 35. iOS supports CocoaPods and Swift Package Manager.

## Installation

```yaml
dependencies:
  flutter_background_location_tracker: ^2.0.0
```

```dart
import 'package:flutter_background_location_tracker/flutter_background_location_tracker.dart';
```

## Platform setup

### Android

The plugin's manifest is merged into your app automatically. It declares fine,
coarse and background location, the `location` foreground service,
notifications, activity recognition, boot completion and `WAKE_LOCK` (held only
for work of an active route). Don't duplicate or remove them.

A route starts only when:

- Location is switched on, and the app may use the **precise** location **all
  the time**. "Only while using the app" is not enough. On Android 11 and
  later the user can only choose it in Settings.
- Notifications are allowed (Android 13 and later).
- The app is on the screen and the user has tapped something.

Activity Recognition is optional. Without it, the route still records, but
activity is unknown, battery-saving stays conservative, and steps are not
counted.

### iOS

Enable **Runner → Signing & Capabilities → Background Modes → Location
updates**, and add these keys to `Info.plist` with product-specific text:

```xml
<key>NSLocationWhenInUseUsageDescription</key>
<string>Location is used to record your route while a trip is active.</string>
<key>NSLocationAlwaysAndWhenInUseUsageDescription</key>
<string>Your active trip continues to record when the app is in the background.</string>
<key>NSMotionUsageDescription</key>
<string>Motion helps adjust location frequency and reduce battery use.</string>
<key>UIBackgroundModes</key>
<array>
    <string>location</string>
</array>
```

A route starts only with **Always** and **Precise Location**; "While Using the
App" is not enough. The user first allows the location while using the app,
then **Change to Always Allow**. Without Motion & Fitness access the route
stays on the moving profile and steps are not counted.

Neither platform lets an app grant background access itself.
`prepareToRecord()` asks for each permission in the order the platform needs,
from one tap, and tells you when only Settings can help. The full manifest,
the permission sequence per Android version, and what happens when the system
ends the app are in
[Platform setup](https://github.com/amias-samir/flutter_background_location/blob/main/doc/platform_setup.md).

## Quick start

A complete app: it explains and asks for the permissions, records a route,
survives being closed, and exports a GPX file. Create an app with
`flutter create`, do the two steps above, and put this in `lib/main.dart`:

```dart
import 'package:flutter_background_location_tracker/flutter_background_location_tracker.dart';
// Before Flutter 3.50 this is package:flutter/material.dart.
import 'package:material_ui/material_ui.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  // One controller for the whole app. A route that is still recording is there
  // again. Where people sign in, pass `owner:` with the signed-in user.
  runApp(app(await TrackingClient.open()));
}

Widget app(TrackingController tracking) =>
    MaterialApp(home: RecordPage(tracking));

class RecordPage extends StatefulWidget {
  const RecordPage(this.tracking, {super.key});

  final TrackingController tracking;

  @override
  State<RecordPage> createState() => _RecordPageState();
}

class _RecordPageState extends State<RecordPage> {
  TrackingController get tracking => widget.tracking;
  String message = '';

  /// Google Play requires this text before the first location question.
  Future<bool> explain() async {
    final iPhone = Theme.of(context).platform == TargetPlatform.iOS;
    final agreed = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (context) => AlertDialog(
        title: const Text('Your location'),
        content: Text(
          'This app collects your location to record your route, even when '
          'the app is closed or not in use. When asked, choose '
          '"${iPhone ? 'Always' : 'Allow all the time'}". It records only '
          'between Start and Finish.',
        ),
        actions: <Widget>[
          // Apple wants a single button here; people can refuse in the
          // questions that follow.
          if (!iPhone)
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('Not now'),
            ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Continue'),
          ),
        ],
      ),
    );
    return agreed ?? false;
  }

  /// Whether the phone can record. Asks for what is missing.
  Future<bool> setUp() async {
    final readiness =
        await tracking.prepareToRecord(explainBackground: explain);
    if (readiness.canStart) return true;
    message = 'Recording needs your precise location, all the time.';
    // The phone shows no more questions: only its settings can help.
    if (readiness.needsSettings) await tracking.openSetupSettings();
    return false;
  }

  Future<void> start() async {
    if (!await setUp()) return;
    await tracking.startNewTrack(const TrackStartRequest(routeId: 'Walk'));
  }

  Future<void> resume() async {
    if (await setUp()) await tracking.resumeCurrentTrack();
  }

  Future<void> finish() async {
    final route = (await tracking.completeCurrentTrack()).track;
    final file = await tracking.exportTrack(
      trackId: route.id,
      format: TrackExportFormat.gpx,
    );
    message = 'Saved ${file.path}';
  }

  Future<void> run(Future<Object?> Function() command) async {
    message = '';
    try {
      await command();
    } on TrackingException catch (error) {
      message = 'That did not work: ${error.code}'; // see doc/error_codes.md
    }
    if (mounted) setState(() {});
  }

  @override
  Widget build(BuildContext context) => Scaffold(
        body: Center(
          child: StreamBuilder<TrackingSessionSnapshot>(
            stream: tracking.sessionStream,
            initialData: tracking.currentSession,
            builder: (context, snapshot) {
              final session = snapshot.requireData;
              final can = session.allowedActions;
              final route = session.currentTrack;
              final state = switch (session) {
                _ when can.commandInProgress => 'One moment…',
                _ when session.isRecordingNow => 'Recording',
                // The phone withholds the location; it goes on by itself.
                _ when session.captureBlocker != null => 'Waiting for location',
                _ when route != null => 'Paused',
                _ => 'Ready',
              };
              final kilometers = (route?.totalDistanceMeters ?? 0) / 1000;
              return Column(
                mainAxisAlignment: MainAxisAlignment.center,
                children: <Widget>[
                  Text(state),
                  Text(
                    '${kilometers.toStringAsFixed(2)} km',
                    style: Theme.of(context).textTheme.displayLarge,
                  ),
                  for (final (label, shown, command)
                      in <(String, bool, Future<Object?> Function())>[
                    ('Start', route == null && (can.canStartNew || can.needsSetup), start),
                    ('Pause', can.canPause, tracking.pauseCurrentTrack),
                    ('Resume', route != null && (can.canResume || can.needsSetup), resume),
                    ('Finish', can.canComplete, finish),
                  ])
                    if (shown)
                      FilledButton(
                        onPressed: () => run(command),
                        child: Text(label),
                      ),
                  Text(message, textAlign: TextAlign.center),
                ],
              );
            },
          ),
        ),
      );
}
```

On Android the file is in **Download/flutter_background_location**. On an
iPhone it is in the app's documents, which the Files app shows with the two
optional keys of [Export](https://github.com/amias-samir/flutter_background_location/blob/main/doc/export.md).
Android 9 and older also need the storage permission for this folder, which
your app asks for; without it, this app says
`export_storage_permission_required` and the route stays recorded.

### Journeys of several days

Open the package with `openWithTrips()` instead, and one Trip spans as many
days as the journey takes. `session.currentTrip` names it, also the next
morning, and `session.allowedActions` says which buttons to show:

```dart
final tracking = await TrackingClient.openWithTrips();

final started =
    await tracking.startTrip(const TripStartRequest(routeId: 'Field visit'));
await tracking.endCurrentDay(); // canEndDay

// The next morning:
final trip = tracking.currentSession.currentTrip!;
await tracking.continueTrip(trip.id); // canContinueTrip
await tracking.completeTrip(trip.id); // canCompleteTrip
await tracking.exportTrip(
  tripId: started.trip.id,
  format: TrackExportFormat.gpx,
);
```

### The main calls

| API | Use |
|---|---|
| `TrackingClient.open()` / `openWithTrips()` | Initialize and restore one owner-scoped controller |
| `TrackingSessionSnapshot.allowedActions`, `currentTrip` | Which lifecycle buttons to show, and the Trip of the day |
| `prepareToRecord()` / `openSetupSettings()` | Permission setup from one tap |
| `checkReadiness()` / `requestNextPermission()` / `openSettings()` | The single steps, for your own setup screen |
| `TrackingConfig` | Accuracy preset, capture intent, sampling and stop settings |
| `listTrackPage()` / `listTripPage()` | Paged, owner-scoped route history |
| `loadTrackBundle()` / `loadTripBundle()` | Points, segments, stops, gaps and summary of one route |
| `assembleTripRouteGeometry()` | Map-ready parts, the same topology the exports use |
| `exportTrack()` / `exportTrip()` | GeoJSON, KML and GPX files |
| `deleteTrack()` / `deleteTrip()` | Remove completed routes |

At sign-out, after Pause or Finish, call `tracking.dispose()`. Pass a stable
`operationId` to lifecycle commands you may retry; the package makes them
idempotent and recovers them after a restart. Step-by-step
guidance: [Integration guide](https://github.com/amias-samir/flutter_background_location/blob/main/doc/integration_guide.md) ·
[Multi-day Trips](https://github.com/amias-samir/flutter_background_location/blob/main/doc/multi_day_trips.md).

## Route details

Each route's figures are kept up to date in the database as it records, so a
host shows them directly:

```dart
final summary = await tracking.summaries.routeSummary(trackId);
print('${summary.displayDistanceMeters} m · moving ${summary.moving} · '
    '${summary.stopCount} stops (${summary.stopped}) · '
    '${summary.stepCount ?? '–'} steps');
```

| Value | Meaning |
|---|---|
| `displayDistanceMeters` | The distance to show (corrected for routes recorded under older rules) |
| `moving`, `stopped`, `paused`, `elapsed` | Time split; pauses are excluded from `recording` |
| `stopCount` | Stops: stays of at least `minimumStopDuration` (5 minutes by default) at one place |
| `stepCount`, `stepCountStoppedAt` | Steps counted on the route; never estimated, and marked when the counter stopped |
| `maxSpeedMetersPerSecond`, `averageMovingSpeedMetersPerSecond` | Doppler maximum and moving average |
| `qualityEventCount`, `visibleGapCount` | Holes in the route worth a look (full-detail routes) |

- **Stops** are stored with their place, radius and times (`TrackStop`), shown
  in `TrackBundle.stops` and exported by default. Fixes that wander at a stop
  are kept as rejected evidence, so they add no distance and draw no scribble.
- **Steps** come from the phone's step counter (Android) or pedometer (iOS) on
  every route, using the activity permission the package already requests. It
  never prompts for them. Steps are fitness data: they stay out of upload
  batches' `toMap()`.
- **Distance** counts only measured edges. Connectors drawn across a pause or
  overnight are labeled inferred and never count.

How stops, quality decisions, turn capture, steps and reviewed routes work:
[Route details](https://github.com/amias-samir/flutter_background_location/blob/main/doc/route_details.md).

## Export

```dart
final result = await tracking.exportTrip(
  tripId: tripId,
  format: TrackExportFormat.gpx, // or geoJson, kml
  fileName: 'field visit', // optional; defaults to the route identifier
);
```

- Completed routes export by default; a snapshot of an active route needs
  `TrackExportOptions(allowIncompleteTrackSnapshot: true)`.
- Files go to `Download/flutter_background_location` on Android (MediaStore,
  no storage permission on Android 10+) and to the app's
  `Documents/flutter_background_location` on iOS. Name collisions get `_1`,
  `_2` suffixes.
- Exports keep segment boundaries, leave rejected points out, and include stops
  and the route summary. KML heights are written as recorded (0 when unknown,
  no `altitudeMode`); Android heights are above the WGS 84 ellipsoid and iOS
  heights above mean sea level.
- `RouteFormatConverter` converts GeoJSON, GPX and KML in memory, in all six
  directions.

Export files are plaintext; delete them after sharing. `tracking.exportFiles`
does that, and writes a copy for a share sheet that never reaches the phone's
downloads.
The opened controller also has the bounded V2 exporter, cleaned geometry, abort
and erase; see [Export](https://github.com/amias-samir/flutter_background_location/blob/main/doc/export.md).

## Configuration

Pick an accuracy preset; any individual `TrackingConfig` value you set
overrides only its own preset value.

| Preset | A fix while moving | At a stop | Accepted accuracy |
|---|---|---|---:|
| `low` | every 20 s, 20 m apart | 2 min, 75 m apart | 100 m |
| `medium` | every 10 s, 10 m apart | 1 min, 50 m apart | 60 m |
| `high` (default) | every 5 s and at turns | 15 s, 10 m apart | 20 m |
| `precised` | every 3 s and at turns | 15 s, 10 m apart | 15 m |

For fewer points with `high` or `precised`, set a longer `movingInterval`: they
record at that interval whatever the distance, so
`movingDistanceFilterMeters` thins out only `low` and `medium`.

- `captureIntent`: `adaptive` (default) saves battery while still and records
  stops; `walking`, `cycling` and `vehicle` stay on the moving profile.
- `motionFusionMode`: `platformActivityOnly` (default), or low-power or
  enhanced sensor fusion for better pocket and background motion evidence.
- `minimumStopDuration`, `turnCaptureDegrees` (45° for High and Precised) and
  `mockLocationPolicy` (`allow`, `flag` or `reject`).
- `TrackingConfiguration.recordRetentionPolicy`: `keepAll` (default) or
  `keepLatestOnly`.

**Release builds record a clean route.** By default
(`RouteRecordingDetail.automatic`) profile and release builds store the
accepted path, stops, distance and steps without diagnostic quality runs,
visible gaps or motion evidence; debug builds keep everything. Capture,
distance, stops, steps and uploads are identical in both. Each route keeps the
mode it started with. Set `recordingDetail` to force one.

Operating systems may batch, delay or skip callbacks, and `high` and
`precised` use more battery. Every option, adaptive battery policies and
mock-location interpretation:
[Configuration](https://github.com/amias-samir/flutter_background_location/blob/main/doc/configuration.md).

## Lifecycle limits

| Scenario | Android | iOS |
|---|---|---|
| Background or screen lock while active | Continues in the foreground service, which wakes the phone for each batch of fixes | Continues with Core Location background mode (iOS 17+ background-activity session) |
| Paused, completed | Service, notification and requests stop | Location, motion and background sessions stop |
| Location or precise location switched off, permission withdrawn | The route waits, the notification says why, and recording goes on by itself | The route waits, a notice says why, and recording goes on by itself |
| The system ends the app | Recording goes on by itself; a check after 15 minutes makes sure | Recording goes on by itself after about 500 m of movement, with Background App Refresh on |
| Reboot | Recording goes on while background location is granted and, on Android 14 and later, Location is on | Recording goes on after the first unlock and about 500 m of movement |
| Removed from recent apps | Usually continues; some phone makers stop it | Swiping away stops recording; a notice says so. Some iOS versions start it again after about 500 m |
| Android Force stop, or a phone maker's own blocking | Nothing runs until the app is opened | Not applicable |
| Google Play services unavailable | Tried again for about two minutes, then the route is interrupted and resumable | Not applicable |

Low Power Mode switches Background App Refresh off. When a recording cannot go
on by itself, the user gets a notification, on iPhone only after allowing
notifications. A route is never silently marked complete after an interruption.
The details are in [Platform setup](https://github.com/amias-samir/flutter_background_location/blob/main/doc/platform_setup.md).

The second button of the Android notification reads **Finish** and completes a
single route. During a multi-day Trip it reads **End day** and ends the day,
and the Trip stays open. A locked phone asks for the unlock first.

### Known limits

- **Nothing can record** on an iPhone after the user swipes the app away or
  switches Location Services off, nor on Android after **Force stop**. On
  phones of some makers the same happens unless the user allows the app to
  start by itself; see
  [phones that stop apps](https://github.com/amias-samir/flutter_background_location/blob/main/doc/platform_setup.md#phones-that-stop-apps).
- **A phone in a pocket records less.** Two phones on the same journey, one
  open and one in a jacket pocket, differed by 2.5 % in distance.
- **Battery is saved at stops only** with the default `adaptive` intent and
  the activity permission. `walking`, `cycling` and `vehicle` record at the
  full rate all day.
- **Uploads run while the app does,** also in the background. After the app was
  ended they wait until it opens; the points wait with them.
- **One export holds up to 100,000 points,** about twelve long days. Export the
  days of a longer Trip one by one.
- **Google Play services are required** on Android.

## Storage, security, and privacy

- SQLite is the source of truth. Native fixes are removed from the journal only
  after Dart has committed them. A fix that can never be stored (it fails the
  same way three times) is kept in a quarantine table, then released from the
  journal, so it is neither replayed forever nor lost.
- The default database is not encrypted. Inject your own `TrackRepository` if
  your threat model needs encryption.
- Routes stay out of the phone's own backup (Google and iCloud) unless you set
  `TrackingConfiguration.includeRoutesInBackup`. A lost or replaced phone then
  loses the routes that were not uploaded or exported.
- What is deleted is overwritten. `tracking.storage.eraseEverything()` removes
  everything of one person for a deleted account, and `deleteRoutesBefore()`
  deletes [old
  routes](https://github.com/amias-samir/flutter_background_location/blob/main/doc/configuration.md#storage-and-old-routes).
  Nothing is deleted automatically unless you set `keepLatestOnly`.
- A damaged database is replaced, and its readable routes move to the new one.
- Diagnostics and support reports never contain coordinates, route or owner
  IDs, file names or command tokens.
- `notDetected` mock evidence is a signal, not proof that a fix is genuine.

Your app is responsible for:

- a clear in-app tracking indicator and a way to pause and complete;
- explaining background, motion and step access;
- its Play Console declarations, Data safety and App Store privacy answers,
  including fitness data if you upload steps; [Store
  release](https://github.com/amias-samir/flutter_background_location/blob/main/doc/store_release.md)
  has the forms with suggested wording;
- a retention policy, and deleting plaintext exports.

## Production checklist

- Use product-specific permission and notification text.
- Test on physical Android and iOS devices; simulators are insufficient. To try
  your screens on one, [let it report a speed](https://github.com/amias-samir/flutter_background_location/blob/main/doc/integration_guide.md#trying-it-on-an-emulator).
- Measure multi-hour route fidelity and battery drain together.
- Test denied, revoked and reduced-accuracy permissions, disabled location
  services, and OEM battery restrictions.
- Test backgrounding, screen lock, recent-task removal, process death,
  force-stop or force-quit, and reboot separately.
- Test offline capture and later upload recovery.
- Validate exports in an independent GeoJSON or XML reader.

## Example app

The [example](https://github.com/amias-samir/flutter_background_location/tree/main/example)
is a complete Material app built on `openWithTrips()`:

- One tap on **Start** leads from a fresh install to recording: it explains the
  background location once, asks for what is missing, and opens Settings when
  only they can help.
- While a route records, one screen shows the distance in large figures, the
  time, stops and steps, the day of the Trip, and whether positions are
  arriving. What the phone senses is folded away under **Details**.
- There are never more than two buttons. **Finish…** asks whether the day or
  the whole Trip is over; the next day starts with **Start day 2**.
- The history has a card per Trip. Tap it for the map; GeoJSON, KML and GPX
  export are in its menu.
- The map numbers the stops as its list does, shows a Trip day by day, and
  draws dashed lines where nothing was recorded. Debug builds add gap markers,
  route views and a continuity toggle.
- Screen readers hear when recording pauses or stops, and text at 200 % is not
  cut.

```shell
cd example && flutter run
```

## Guides

| Guide | Covers |
|---|---|
| [Platform setup](https://github.com/amias-samir/flutter_background_location/blob/main/doc/platform_setup.md) | Manifest, `Info.plist`, permission sequences, background and termination behavior |
| [Integration guide](https://github.com/amias-samir/flutter_background_location/blob/main/doc/integration_guide.md) | Single-day controller, permissions, diagnostics, owner conflicts, uploads, tests, troubleshooting |
| [Multi-day Trips](https://github.com/amias-samir/flutter_background_location/blob/main/doc/multi_day_trips.md) | End day, Continue trip, restore after restart, presentation, Trip export and deletion |
| [Route details](https://github.com/amias-samir/flutter_background_location/blob/main/doc/route_details.md) | Stops, quality decisions, turn capture, summaries, steps, derived geometry, clean recording |
| [Export](https://github.com/amias-samir/flutter_background_location/blob/main/doc/export.md) | Export options and formats, V2 exporter, format conversion, abort/delete/erase |
| [Configuration](https://github.com/amias-samir/flutter_background_location/blob/main/doc/configuration.md) | Every option of both configurations, retention, battery behavior, mock locations |
| [Store release](https://github.com/amias-samir/flutter_background_location/blob/main/doc/store_release.md) | Google Play and App Store forms, with suggested wording |
| [Error codes](https://github.com/amias-samir/flutter_background_location/blob/main/doc/error_codes.md) | Every `TrackingException` code: what happened and what to do |

---

## 🥟 Support this project

> **Did this plugin save you development time or help your application?**
> Your support helps fund maintenance, platform updates, testing on real
> devices, and new features for the Flutter community.

<p align="center">
  <a href="https://buymemomo.com/firantey">
    <img
      src="https://img.shields.io/badge/BUY_ME_A_MOMO-SUPPORT_FIRANTEY-FF6B35?style=for-the-badge&amp;labelColor=7C2D12"
      alt="Support Firantey on Buy Me a MOMO"
      height="44"
    />
  </a>
</p>

<p align="center">
  <strong>💛 One plate of MOMO helps keep this plugin maintained and improving.</strong>
</p>

**Support link:** [buymemomo.com/firantey](https://buymemomo.com/firantey)

## License

See the
[MIT license](https://github.com/amias-samir/flutter_background_location/blob/main/LICENSE).
