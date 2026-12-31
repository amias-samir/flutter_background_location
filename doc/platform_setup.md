# Platform setup

Everything the host app declares and the permission flow each platform needs.
The [README](../README.md#platform-setup) has the short version.

## Android

### Manifest

The plugin manifest is merged into the host app automatically. It contributes
the complete permission and component set shown below, so applications normally
must not duplicate it. Verify these entries in the merged release manifest if
your build customizes manifest merging:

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

        <!-- Looks after 15 minutes without a sign of life whether a route
             should still be recording. -->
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

Do not remove `ACCESS_BACKGROUND_LOCATION` or the `location` foreground-service
type. The package intentionally keeps the native
`com.samir.flutter_background_location` namespace for upgrade compatibility.

After a reboot or an app update, `TrackingBootReceiver` restarts a route that
was recording only if location access, and on Android 10 and later
**Allow all the time**, is still granted. On Android 14 and later, Location
must also be switched on. Otherwise Android would refuse the restart or
deliver no fixes, so the route is left `interrupted` instead and a
notification asks the user to continue it.

### Required runtime state

`startTrack()` and `resumeTrack()` refuse to start native background capture
until all required conditions are true:

- Location Services are enabled.
- **Precise** foreground location is granted.
- Background location is reported as **Allow all the time**.
- Notification permission is granted on Android 13 and later.
- The command is initiated while an Activity is visible.

Activity Recognition permission is requested on Android 10 and later. If it is
denied, route capture can continue, but activity classification becomes unknown,
the battery-saving stationary transition remains conservative, and steps are
not counted.

The battery setting **Restricted** of the app also stops Start, with the
readiness issue `background_restricted`: Android would end the recording soon
after the app leaves the screen.

### When Android takes the location away or ends the app

| What happens | What the package does |
|---|---|
| Location is switched off, precise location is turned off, or the permission is withdrawn | The route stays active and waits. The notification says why, with a crossed-out pin, and opens the right settings. When it happens while the app is not on screen, a second notification with a sound says the same, and goes away when recording goes on. Recording goes on by itself |
| Battery Saver stops the location while the screen is off (Android 9 to 11) | The notification names Battery Saver. The route records while the screen is on |
| Android ends the app for memory, or the app crashes | The service starts again by itself. A check after 15 minutes catches the cases where Android did not start it |
| The app is updated while a route records | The route goes on by itself within seconds, in a new segment |
| Android refuses to start it again, which Android 12 and later can do | The route is `interrupted` and a notification says when it stopped. A tap opens the app |
| The user presses **Stop** in Android's list of running apps | Nothing starts again until the user opens the app |
| **Force stop**, or a phone maker's own blocking such as Autostart on Xiaomi phones | Nothing runs, not even a notification, until the user opens the app |

Android starts the service again after a second, or later when memory is short
or it ended the app several times. If a push message, a job or an alarm of
your own app starts the app's process in the meantime, Android 12 and 13
cancel that restart, unless the app is exempt from battery optimization. The
15-minute check then finds it, and the notification asks the user to continue.

These notices have their own notification channel. To translate or change
their texts, declare strings with the same names in your app:

```xml
<string name="flutter_background_location_alert_channel_name">Recording stopped</string>
<string name="flutter_background_location_alert_channel_description">Tells you when a route stops recording by itself.</string>
<string name="flutter_background_location_stopped_title">Recording stopped</string>
<string name="flutter_background_location_stopped_text">Recording stopped at %1$s. Tap to continue.</string>
<string name="flutter_background_location_unsaved_title">Open the app to save your route</string>
<string name="flutter_background_location_unsaved_text">Many points of your route are not saved yet. Recording stops when there is no room for more. Tap to save them.</string>
<string name="flutter_background_location_paused_title">Recording paused</string>
<string name="flutter_background_location_paused_text">Open the app to resume.</string>
<string name="flutter_background_location_end_day">End day</string>
<string name="flutter_background_location_finish">Finish</string>
<string name="flutter_background_location_waiting_title">Not recording</string>
<string name="flutter_background_location_waiting_location_off">Location is off. Tap to turn it on. Recording then continues by itself.</string>
<string name="flutter_background_location_waiting_permission">The app may not use your location. Tap to allow it. Recording then continues by itself.</string>
<string name="flutter_background_location_waiting_precise">Precise location is off for this app. Tap to turn it on. Recording then continues by itself.</string>
<string name="flutter_background_location_battery_saver">Battery Saver stops recording while the screen is off.</string>
```

### Phones that stop apps

Xiaomi, Redmi, POCO, Huawei, Honor, OPPO, realme, OnePlus, vivo and some
Samsung phones end background apps on their own, against Android's rules. The
service then can't start again until the user opens the app, and no package can
switch this off. The names differ by phone and version:

| Phone | What the user switches on |
|---|---|
| Xiaomi, Redmi, POCO | Settings → Apps → your app: **Autostart** (also called **Background autostart**, under App permissions), and Battery saver → **No restrictions** |
| Huawei, Honor | Search Settings for **Battery optimization** and set the app to **Don't allow**; allow it in **Startup manager**, also called **App launch** |
| OPPO | App info → **Allow Auto Start-up**, and Battery usage → **Run in background** |
| realme | Settings → Battery → Power saving settings → App battery management → your app: **Allow auto-launch** and **Allow background activity** |
| OnePlus | Settings → Apps → Special access → **Battery optimization** → not optimized; turn off **App Auto-Launch** and **Deep optimization** for your app |
| vivo | Settings → More settings → Applications → **Autostart**; Settings → Battery → **High background power consumption** → allow |
| Samsung | Settings → Battery → Background usage limits → turn off **Put unused apps to sleep**, or keep your app out of the sleeping apps |

The names are those on
[dontkillmyapp.com](https://dontkillmyapp.com), which also has pictures. Some
of them come from older versions, above all for OPPO, and newer phones can
differ, so test a phone of each maker your users carry.

Ask only users of these phones, after a first interruption or during setup.
`tracking.diagnostics.createSupportReport()` names the maker, the model and why
Android last ended the app.

### Google's wake-lock limit

Google Play warns about apps that keep the processor awake for long in the
background, and may show them less. A new route therefore holds its partial
wake lock only while there is work to do, for example a second or less for each
batch of fixes, and lets the phone sleep in between.

Some phones wake up too late for that. The package finds out by itself:

- For the first ten minutes of recording after each update of your app (thirty
  at a stop, where hardly a fix arrives) it keeps the processor awake as older
  versions did, and checks that nothing it does would have been put off.
- When fixes or its own checks arrive late, it keeps the processor awake again
  for that recording and those of the next seven days.

The support report shows how long the processor was kept awake
(`processorHeldMs` in `recordingDays`), how long the phone slept (`asleepMs`,
and `asleepAtStopMs` for the stops alone), how many activity readings woke it
(`readings`) and, in `device`, why it may not sleep (`processorHeldBecause`).
Routes with sensor fusion, and those started before version 2, keep the lock
throughout.
Check **Android vitals → Excessive partial wake locks** in Play Console after
the release; [Store release](store_release.md#wake-locks) has the numbers.

### Permission sequence by Android version

`prepareToRecord()` walks these steps from one tap and
`openSetupSettings()` opens the right Settings page; see
[Permissions](integration_guide.md#permissions). This is what happens
underneath:

1. Start the flow only after the user taps a visible Start/Enable Tracking
   control. Your explanation comes first (`explainBackground`). Then the
   plugin requests `ACCESS_COARSE_LOCATION` and
   `ACCESS_FINE_LOCATION` together. On Android 12 and later the user must select
   **Precise**, not Approximate. After Approximate, the next step asks for
   the precise location on its own.
2. On Android 9 and earlier, the older permission model grants background
   capability with the foreground location grant.
3. On Android 10, the plugin makes the separate background permission request;
   the system dialog can offer **Allow all the time**.
4. On Android 11 and later, the runtime dialog cannot grant **Allow all the
   time**: the request opens the app's location settings, where the user
   chooses **Allow all the time** and keeps **Use precise location** enabled.
5. On Android 13 and later, the user must also allow notifications so the
   foreground-service notification remains visible.
6. After a second refusal, Android shows no more dialogs for that permission.
   `readiness.needsSettings` is then true, and only Settings can grant it.
7. When the app resumes from Settings, the session checks readiness again.
   Enable Start from `session.allowedActions`.

Android 11 and later ignore a combined foreground/background runtime request,
which is why permission elevation must be incremental. Android 12 and later
also restrict foreground-service starts from the background. On Android 14 and
later, the system validates location access when the location foreground
service starts. Always call `startTrack()` from a visible screen after a clear
user action.

Android does not let an app grant **Allow all the time** on the user's behalf.
The plugin can request or open the correct Settings page, but the user must make
the final permission choice.

See Android's official guides for [runtime location
permission](https://developer.android.com/develop/sensors-and-location/location/permissions/runtime),
[background location](https://developer.android.com/develop/sensors-and-location/location/permissions/background),
and [foreground-service startup](https://developer.android.com/develop/background-work/services/fgs/launch).

Google Play applies additional policy requirements to background location and
foreground services. The host application is responsible for its prominent
disclosure, privacy policy, Data safety answers, permission flow, Play Console
declaration, and demonstrating that background access is core functionality.
[Store release](store_release.md) has every form with suggested wording.

## iOS

### Background capability

In Xcode, enable:

**Runner target → Signing & Capabilities → Background Modes → Location
updates**

This adds `location` to `UIBackgroundModes`. The plugin validates the background
mode before starting.

### `Info.plist`

Add all of these keys to the host application's `Info.plist`. Replace the sample
strings with clear, product-specific explanations of what is recorded, when it
continues in the background, and how the user stops it:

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

`NSLocationWhenInUseUsageDescription` is required for the first authorization
stage. `NSLocationAlwaysAndWhenInUseUsageDescription` is required before the
plugin can request Always access. `NSMotionUsageDescription` is required for
`CMMotionActivityManager` and the step count; without motion access, tracking
remains on the conservative moving profile and steps are not counted. Mention
step counting in the string when your app shows steps.

The deprecated `NSLocationAlwaysUsageDescription` key is not used because this
package supports iOS 13 and later and checks the modern
`NSLocationAlwaysAndWhenInUseUsageDescription` key.

### Required runtime state and permission sequence

The plugin requires Location Services, **Precise Location**, and **Always**
authorization before starting background tracking. `prepareToRecord()` walks
these steps from one tap; see [Permissions](integration_guide.md#permissions).
This is what happens underneath:

1. Explain why the app records the location, also with the screen locked or in
   the background (`explainBackground`), with a single button that goes on.
   When the status is not determined, iOS then presents the When In Use prompt
   using `NSLocationWhenInUseUsageDescription`.
2. The user must first choose **Allow While Using App**. **Allow Once** is not
   enough for elevation because iOS can ignore the immediate Always request
   after a temporary grant.
3. The plugin calls `requestAlwaysAuthorization()`.
4. The user must choose **Change to Always Allow** when iOS presents the
   elevation prompt. The timing and wording of system prompts are controlled by
   iOS.
5. iOS asks for Always only once. If the user keeps When In Use, denies
   access, or disables Precise Location, `readiness.needsSettings` is true:
   open Settings with `openSetupSettings()`. The session checks again when the
   app becomes active.
6. iOS asks once whether the app may send notifications. The package uses them
   only to say that a recording has stopped or may have stopped; a refusal
   changes nothing else.
7. Start or resume from `session.allowedActions`.

Do not loop permission requests or present a location prompt without your own
explanation. Users can change authorization or Precise Location at any time,
so recheck before every start/resume and handle later revocation.

iOS does not let an app grant Always authorization itself. The plugin requests
the elevation, but only the user can approve **Change to Always Allow** or select
Always in Settings.

See Apple's official documentation for [requesting location
authorization](https://developer.apple.com/documentation/corelocation/requesting-authorization-to-use-location-services),
[`requestAlwaysAuthorization()`](https://developer.apple.com/documentation/corelocation/cllocationmanager/requestalwaysauthorization()),
[background location updates](https://developer.apple.com/documentation/corelocation/handling-location-updates-in-the-background),
and [`NSMotionUsageDescription`](https://developer.apple.com/documentation/bundleresources/information-property-list/nsmotionusagedescription).

### Active, paused, and terminated behavior

The native location service runs only while a route is active:

| Route state | Android | iOS |
|---|---|---|
| Active | Foreground service and location/activity requests run | `CLLocationManager` runs; iOS 17+ also holds a `CLBackgroundActivitySession` |
| Paused | Requests, notification, and service stop; the route remains resumable | Location, motion, and background-activity sessions stop; the route remains resumable |
| Resumed | A foreground service and native requests start again | Location, motion, and a new background-activity session start again |
| Completed | Native capture and the service stop, and native active-session state is cleared | All native updates/sessions stop, and native active-session state is cleared |

Putting an active app in the background or locking the screen is not a pause.
With Always + Precise authorization and `UIBackgroundModes/location`, the
active iOS manager continues collecting and journals fixes even if Flutter is
temporarily suspended. The native manager is process-scoped, so rebuilding a
Flutter engine or scene does not label the route interrupted.

On Android, the phone may sleep between two batches of fixes. Play services, the
step counter, activity readings and an alarm wake it, and a partial wake lock
keeps it awake until their work is done
([details](#googles-wake-lock-limit)). Motion fusion prefers wake-up
step, significant-motion, accelerometer, gyro, and rotation-vector sensors when
the device provides them, which helps screen-off and pocketed routes keep fresh
motion evidence. The wake lock does not improve satellite visibility; users may
still need to disable aggressive OEM battery restrictions for long precise
routes.

### When iOS takes the location away or ends the app

A route that was started in the app keeps recording when the user later picks
**Keep Only While Using** in Apple's own reminder. Nothing else changes for
it; the next route needs **Always** again.

While Location Services or Precise Location are off, or the app may not use
the location at all, the route stays active and waits. It goes on by itself
once the access is back, also when iOS had to start the app for that.

iOS can end an app in the background without telling it. A new route then goes
on by itself: iOS starts the app again after about 500 m of movement. Your app
needs no code for this. The route keeps its identity, and the stretch in
between is marked as missing and never measured. While such a route records,
the blue location indicator stays visible, because iOS 16.4 and later may
otherwise suspend the app. After 12 hours without a fix the route is left
`interrupted` and a notice asks whether to continue.

iOS starts the app again only when:

- the user allowed the location **Always**;
- Background App Refresh is on. Low Power Mode switches it off, and
  `checkReadiness()` then holds the hint `background_refresh_off`, which never
  blocks Start;
- the phone was unlocked at least once since it was switched on.

To let a route end with the app instead, and resume it by hand, pass:

```dart
const config = TrackingConfig(
  iosTerminationRecoveryMode: IosTerminationRecoveryMode.interrupted,
);
```

**Swiping the app away is different.** Recording stops, and iOS usually starts
nothing again until the user opens the app; some versions do after about 500 m,
and the route then goes on. No app can change either, so ask users to end a
recording with Pause or Complete, not by swiping. Nothing starts while Location
Services are off for the whole phone. The package can only tell the user:

- A running recording keeps a notice scheduled and pushes it back while it
  runs: 15 minutes ahead while moving, 60 minutes at a stop. When nothing runs
  any more, iOS shows it.
- When the package still runs and knows the cause, it says so at once.

The notices need the user's permission for notifications. To translate them,
add the English text as a key to your app's `Localizable.strings`:

```
"Recording may have stopped" = "…";
"Open the app to check your route." = "…";
"Recording is waiting" = "…";
"Location Services are off. Turn them on to continue your route." = "…";
"Precise Location is off. Turn it on in Settings to continue your route." = "…";
"The app may not use your location. Allow it in Settings to continue your route." = "…";
"Recording stopped" = "…";
"The app was closed. Open it to continue your route." = "…";
"There is no storage space left. Free some space, then open the app to continue." = "…";
"Your route could not be saved. Open the app to continue." = "…";
"Continue recording?" = "…";
"Your route has had no location for a long time. Open the app to continue or finish it." = "…";
```

See Apple's [`startUpdatingLocation()`
documentation](https://developer.apple.com/documentation/corelocation/cllocationmanager/startupdatinglocation())
and [`CLBackgroundActivitySession`](https://developer.apple.com/documentation/corelocation/clbackgroundactivitysession-3mzv3).
