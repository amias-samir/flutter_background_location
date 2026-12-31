# flutter_background_location_tracker example

This app demonstrates the package's recommended integration in three screens.

**Home** is a single screen that fits a typical phone without scrolling:

- a setup card while something is missing, with the next step in plain words
  and one button. It is gone once the phone is ready;
- while a route is open, one card with the day, the route's name, a large
  distance, time, stops and steps, and a line that says "Last position 6 s
  ago", "Weak GPS" or what keeps the phone from recording, with a button that
  fixes it. **Details** unfolds the settings, the position's uncertainty and
  the activity (debug builds add confidence, motion, profile, fix, sequence and
  mock evidence);
- while no route is open, the settings for the next one: accuracy and travel
  mode, and under **More settings** motion sensors, days on the map, and
  whether finished routes are kept;
- a bottom bar with at most two buttons: **Start**; **Pause** or **Resume** and
  **Finish…**, which asks whether the day or the whole Trip is over; between two
  days **Start day 2** and **Finish**;
- "Check setup" in the app bar, which lists what is missing and fixes it, app
  and battery settings, and owner-conflict recovery that pauses and preserves a
  previous owner's local capture after confirmation;
- a tile that opens the recorded history.

**History** lists recorded Trips (or routes) as cards with distance, moving
time, stops and steps, read from the stored route summaries. Debug builds also
show quality events and visible gaps. Tap a card to open its map. The card
menu holds Continue completed Trip or Start day N, GeoJSON, KML, GPX and
cleaned GPX export with user-named files, a diagnostic GeoJSON export (debug
only), and confirmed deletion.

**Map** shows the whole Trip or one of its days full screen with MapLibre and
the muted OpenFreeMap Positron style, with a green S where the route starts,
numbered blue stops and a red E where it ends. Dashed lines join parts between
which nothing was recorded, when the Trip asks for it. A draggable sheet holds
the distance, moving and stopped time, steps, the legend and the stop list.
Tapping a stop collapses the sheet and shows the stop on the map; a button fits
the whole route. When the map background cannot load, the route is still drawn,
with a message and **Retry**.
Debug builds add orange gap and yellow uncertain-stretch markers, the
Reviewed / Cleaned / Raw route views and the three-mode continuity menu.

Debug-only views follow one switch, `TrackingClient.resolveRecordingDetail`:
full detail in debug builds, clean routes in profile and release builds.

The example is split into copyable integration units:

- `lib/main.dart` owns exactly one owner-bound `TrackingTripController`, the
  home screen, setup with `prepareToRecord` and the multi-day flow;
- `lib/setup_card.dart` turns the readiness into one step with one button;
- `lib/recording_line.dart` tells whether positions are arriving;
- `lib/messages.dart` turns error codes and setup findings into plain language;
- `lib/recording_card.dart` contains the card of the open route, of the time
  between two days and of a phone that is ready;
- `lib/tracking_controls.dart` contains the settings for the next route and the
  session-driven action bar;
- `lib/history_page.dart` contains the history screen and the home tile that
  opens it;
- `lib/recorded_trips_section.dart` presents each Trip as one card with its
  complete action menu, without exposing daily internal Tracks as separate
  journeys;
- `lib/recorded_tracks_section.dart` contains paged route cards for single-day
  routes and their actions;
- `lib/route_map_page.dart` uses the package's shared continuity assembler
  with MapLibre and draws the route, stops and the sheet;
- `lib/route_totals.dart` adapts the stored `RouteSummary` and `TripSummary`
  for the cards and the map sheet; the example computes nothing itself;
- `lib/ui_kit.dart` holds the shared widgets: stat tiles, status pills,
  preference pickers, history cards and what a screen reader announces;
- `lib/tracking_dialogs.dart` contains the location explanation and the name,
  finish, confirmation and setup-check dialogs.

## Run the example

```sh
flutter pub get
flutter run
```

Use a physical device for background, screen-lock, activity, mock-signal, OEM,
and battery tests. Simulator/emulator success is not production validation.

When **Start** is pressed, the example explains why it needs the location, asks
for whatever permission is still missing, then offers a route name that can stay
as it is. The plugin normalizes whitespace to underscores and adds a UTC
timestamp suffix before storing it as `Track.routeId`; for example, `Morning delivery route` becomes
`Morning_delivery_route_20260819_091530_123456`. The cards show it without the
suffix, default export names use all of it, and the internal track ID continues
to manage lifecycle operations.

**Finished routes** starts with **Keep all** selected. Every completed Trip
therefore remains in history until the user deletes it or changes the selector
to **Latest only** before starting another Trip. Choosing **Latest only** asks
first and says how many routes it will delete. Continuing a retained Trip never
deletes its earlier daily legs.

**Finish… → Day 1** stops the native service, completes the current daily Track
leg, and leaves the Trip suspended without active location battery use. **Start
day 2** (and so on) creates one new immutable Track leg under the same Trip ID.
**End day** in the Android notification does the same. **Finish… → The whole
Trip** is for the final destination. A
completed Trip can be deliberately continued after another confirmation unless
its final revision was already acknowledged by a configured Trip uploader.

If a different signed-in owner previously left a live route on this device,
the example shows **Pause other session**. After confirmation, it stops that
route’s local background capture and preserves it as paused. It does not delete
points, complete the route, reveal the other owner, or control tracking on
another device.

The example defaults to `TrackingAccuracy.high`. Developers can select
`low`/`medium` for less frequent sampling, while `precised` is an explicit
high-consumption choice. Selecting it displays a battery warning and offers a
user-initiated shortcut to Android battery-optimization settings, where OEMs
may label the relevant choice **Unrestricted** or **No restrictions**. The
exemption is optional, is never granted automatically, and can increase battery
use. Individual `TrackingConfig` fields still override the selected preset.

The example also exposes `RouteCaptureIntent`, `MotionFusionMode`, and
`MultiDayRoutePresentation` before Start. Walking, cycling, and vehicle intent
use a 3-second/3 m moving request and do not enter stationary sampling from a
pocket activity label; adaptive intent remains battery-aware. Vehicle `high`
also accepts bounded urban fixes up to 35 m instead of discarding every fix
above the walking-oriented 20 m limit. Low-power fusion adds step/pedometer and
significant-motion evidence; enhanced fusion adds only bounded ambiguity
probes. These sensors improve the moving versus stationary decision, not GPS
coordinates.

The selected Trip presentation survives End day, process restart, and the
start of the next day. Connect days joins only daily boundaries. Continuous presentation
also joins lifecycle/outage parts. Every joined edge is disclosed as inferred
and excluded from measured distance. In debug builds the map's continuity menu
can temporarily override the stored choice without changing the Trip.

Schema 14 automatically repairs older route totals that excluded drawn edges
between accepted anchors in the same segment after rejected fixes. Genuine
Pause, interruption, and overnight inferred connectors remain excluded.

Activity confidence (shown in debug builds) and location uncertainty are
intentionally separate under **Details**. `unknown 40%` means the platform is unsure about the activity;
it does not mean location is 40% accurate. GPS uncertainty is shown in metres,
and stale activity is labeled stale instead of repeating an old percentage.

The example widget tests inject `FakeTrackingController` from
`flutter_background_location_tracker_testing.dart`; they exercise a fresh
install from "denied" to recording, interrupted restoration, the home layout on
small and large-text screens, the actions the bar offers, every history card
action, the map's days, stops and dashed lines, the views clean builds hide, and pause-safe map segments without method channels, a device, or filesystem access. The public testing
library also includes deterministic clocks, synthetic routes, permission
fixtures, a temporary SQLite fixture, and faultable adapter/export doubles.

## Android permission setup

The plugin's Android manifest is merged into the example app automatically.
The resulting application manifest must contain the following declarations. A
host application normally does not need to duplicate them, but should verify
its merged release manifest if it uses custom manifest rules:

```xml
<manifest xmlns:android="http://schemas.android.com/apk/res/android">
    <uses-feature
        android:name="android.hardware.location.gps"
        android:required="false" />

    <uses-permission android:name="android.permission.ACCESS_COARSE_LOCATION" />
    <uses-permission android:name="android.permission.ACCESS_FINE_LOCATION" />
    <uses-permission android:name="android.permission.ACCESS_BACKGROUND_LOCATION" />

    <uses-permission android:name="android.permission.FOREGROUND_SERVICE" />
    <uses-permission android:name="android.permission.FOREGROUND_SERVICE_LOCATION" />
    <uses-permission android:name="android.permission.POST_NOTIFICATIONS" />

    <uses-permission android:name="android.permission.ACTIVITY_RECOGNITION" />
    <uses-permission android:name="com.google.android.gms.permission.ACTIVITY_RECOGNITION" />
    <uses-permission android:name="android.permission.RECEIVE_BOOT_COMPLETED" />
    <uses-permission android:name="android.permission.WAKE_LOCK" />
    <uses-permission
        android:name="android.permission.WRITE_EXTERNAL_STORAGE"
        android:maxSdkVersion="28" />

    <application>
        <service
            android:name="com.samir.flutter_background_location.LocationTrackingService"
            android:enabled="true"
            android:exported="false"
            android:foregroundServiceType="location"
            android:stopWithTask="false" />

        <receiver
            android:name="com.samir.flutter_background_location.ActivityRecognitionReceiver"
            android:enabled="true"
            android:exported="false" />

        <receiver
            android:name="com.samir.flutter_background_location.CaptureWatchdogReceiver"
            android:enabled="true"
            android:exported="false" />

        <receiver
            android:name="com.samir.flutter_background_location.TrackingBootReceiver"
            android:enabled="true"
            android:exported="true">
            <intent-filter>
                <action android:name="android.intent.action.BOOT_COMPLETED" />
                <action android:name="android.intent.action.MY_PACKAGE_REPLACED" />
            </intent-filter>
        </receiver>
    </application>
</manifest>
```

The native package name intentionally remains
`com.samir.flutter_background_location` for upgrade and persisted-session
compatibility.

### Grant the required Android access

The example calls `prepareToRecord`, which asks for each missing permission in
the order Android needs and returns once recording can start. The user must
grant:

- Location Services enabled;
- **Precise** location;
- Location → **Allow all the time**;
- notifications on Android 13 and later.

Activity Recognition is optional for route capture but required for the full
activity and battery-optimization behavior.

One tap on **Start** leads through this sequence:

1. Open the example and tap **Start** while it is visible. Read why the app
   needs the location, also while it is closed, and continue.
2. Select **Precise** and **While using the app** in the foreground location
   prompt.
3. On Android 9 and earlier, this foreground grant satisfies the older
   background permission model.
4. On Android 10, accept the separate **Allow all the time** prompt.
5. On Android 11 and later, the location page of the app's settings opens.
   Select **Allow all the time**, keep **Use precise location** enabled, and go
   back to the app, which goes on by itself.
6. On Android 13 and later, allow notifications for the persistent foreground
   service notification.
7. Allow physical activity, or refuse it: the route is recorded either way.

After a refusal the setup card shows what is missing. When Android will not
show a dialog any more, its button opens the settings instead.

Android 11 and later do not expose **Allow all the time** in the normal runtime
dialog. Android also ignores a foreground and background location request made
together, so this staged flow is required. Always start the foreground service
from a visible screen after a direct user action.

The app can request access and open Settings, but it cannot grant **Allow all
the time** itself. The user must make that choice.

Official references: [runtime location
permission](https://developer.android.com/develop/sensors-and-location/location/permissions/runtime),
[background location](https://developer.android.com/develop/sensors-and-location/location/permissions/background),
and [foreground services](https://developer.android.com/develop/background-work/services/fgs/launch).

## iOS permission setup

In Xcode, select the Runner target and enable:

**Signing & Capabilities → Background Modes → Location updates**

The example already contains the following values in
`ios/Runner/Info.plist`. A host application must add its own honest,
product-specific usage descriptions:

```xml
<key>NSLocationWhenInUseUsageDescription</key>
<string>Location is used to record an active example track.</string>
<key>NSLocationAlwaysAndWhenInUseUsageDescription</key>
<string>Location is recorded while an active example track continues in the background.</string>
<key>NSMotionUsageDescription</key>
<string>Motion is used to reduce GPS and battery usage while stationary.</string>
<key>UIBackgroundModes</key>
<array>
    <string>location</string>
</array>
```

`NSLocationWhenInUseUsageDescription` supports the first authorization stage.
`NSLocationAlwaysAndWhenInUseUsageDescription` is required for Always access.
`NSMotionUsageDescription` is required for Core Motion activity recognition,
and `UIBackgroundModes/location` allows active Core Location updates in the
background.

The package supports iOS 13 and later, so it uses the modern
`NSLocationAlwaysAndWhenInUseUsageDescription` key rather than the deprecated
`NSLocationAlwaysUsageDescription` key.

### Grant the required iOS access

The plugin requires Location Services, **Precise Location**, and **Always**
authorization before background tracking starts:

1. Tap **Start** and read why the app needs the location, also while it is
   closed.
2. Choose **Allow While Using App**. Do not choose **Allow Once** when you
   intend to enable Always access. The plugin then requests Always
   authorization.
3. Choose **Change to Always Allow** when iOS presents the elevation prompt.
   iOS controls when this prompt appears.
4. If authorization remains When In Use, is denied, or Precise Location is
   disabled, open iOS Settings → this app → Location, select **Always**, and
   enable **Precise Location**.
5. Return to the app and tap **Start** again. Tracking begins only after
   `canTrackInBackground` becomes true.

Do not repeatedly trigger system prompts. Show a clear explanation once, before
the first location question, and respect the user's decision. Motion permission can be denied
without stopping the route, but activity becomes unknown and stationary battery
optimization stays conservative.

The app can request Always authorization, but only the user can approve
**Change to Always Allow** or select Always in iOS Settings.

Official references: [requesting location
authorization](https://developer.apple.com/documentation/corelocation/requesting-authorization-to-use-location-services),
[`requestAlwaysAuthorization()`](https://developer.apple.com/documentation/corelocation/cllocationmanager/requestalwaysauthorization()),
[background updates](https://developer.apple.com/documentation/corelocation/handling-location-updates-in-the-background),
and [`NSMotionUsageDescription`](https://developer.apple.com/documentation/bundleresources/information-property-list/nsmotionusagedescription).

### iOS background lifecycle test

Start a route on a physical device, lock the screen or return to the Home
Screen, travel far enough to produce fixes, and then reopen the app. An active
route continues through normal backgrounding. Pausing stops native location and
motion capture; Resume creates those sessions again; Complete stops and clears
them.

On Android, the plugin now keeps an active-capture partial wake lock only while
the route is actually tracking and releases it on Pause, End day, Complete,
failure, interruption, or service shutdown. Sensor fusion also prefers wake-up
motion sensors when the device exposes them, so pocketed and screen-locked
routes keep fresher motion evidence. This improves service reliability, but it
does not make GPS more accurate when the device has poor sky visibility or an
OEM battery mode throttles background work.

Do not treat swiping the app away as a background/minimize test. That gesture is
a user force-quit: recording stops, and iOS usually starts nothing again until
the app is opened; some versions do after about 500 m of movement. The next
launch goes on with the route or shows it as interrupted, so the user can resume
it. On iOS 17 and later the plugin uses `CLBackgroundActivitySession` while the
route is active; this session is invalidated on Pause and Complete.

The example uses the package's default,
`IosTerminationRecoveryMode.significantChange`: after iOS ended the app, a route
goes on by itself once the phone has moved about 500 m. The app needs no code for
it, only the Always permission and Background App Refresh, and sampling does not
change. The stretch in between is a gap; missing points are never invented. A
host that prefers to leave this to the user passes
`IosTerminationRecoveryMode.interrupted` in `TrackingConfig`.
Run the package's private-evidence validator before publishing any recovery
claim; simulator success is not evidence.

## Permission troubleshooting

If recording does not start or throws `TrackingPermissionException`, check:

- `locationServiceEnabled` is true;
- `location` is `LocationPermissionLevel.always`;
- `preciseLocation` is true;
- `notificationGranted` is true on Android;
- `requiresSettings` and `canRequestBackground` for the next UI action;
- iOS has the Location updates background capability and all required
  `Info.plist` keys.

Permissions can be revoked while the app is installed. The controller checks
them again when the user returns to the app. Call `prepareToRecord(...)` before
a start or resume, offer `openSetupSettings()` when it reports `needsSettings`,
and render `sessionStream` instead of repeating permission and button-state
rules in each page.

For new app integrations, prefer `startOrRecoverTrack(TrackStartRequest(...))`
for the main Start button. It recovers the same owner's active, paused, or
interrupted route and returns a `TrackStartResult.disposition` explaining what
happened. Use `startNewTrack(...)` only when the user intentionally wants a
fresh route and you want an explicit `active_track_conflict` if a resumable
route already exists.

## Recorded Trip actions

Each item under **Recorded Trips** has an overflow menu with these actions:

- **Export GeoJSON**, **Export KML**, and **Export GPX** ask for an editable
  file name and export that selected route;
- **View all days on map** opens the full Trip. The default joins only proven
  automatic callback gaps. **Connect all** adds clearly marked inferred
  straight connectors without changing raw points or measured distance;
- **Start day N** or **Continue completed Trip** appends one daily leg after
  the required confirmation;
- **Delete Trip** shows a confirmation dialog and permanently removes all
  daily legs, segments, points, gap evidence, lifecycle operations, native
  journal entries where supported, and local upload-outbox rows.

Export actions are enabled between two days and after the Trip is completed.
Delete is enabled only for completed and failed Trips. An active/suspended journey remains protected so the UI
cannot orphan a native tracking session or remove a continuable Trip.

On Android 10 and later, exports use MediaStore and do not need broad storage
permission. On Android 9 and earlier, public Downloads export requires the
legacy `WRITE_EXTERNAL_STORAGE` permission from the user's Export gesture; if it
is missing, the native writer returns `export_storage_permission_required`
without writing a partial file.

The same deletion operation is available to host applications:

```dart
await tracking.deleteTrack(completedTrackId);
```

Deletion is permanent. Export or upload a route first when it must be retained
outside the local database.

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
