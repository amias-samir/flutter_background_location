# Store release

What Google Play and the App Store ask about an app that records routes in the
background, with wording you can adapt. Checked against both stores' own pages
in December 2026. Their rules change: follow the links before you submit.

## The text before the first question

Both stores want people to know why the location is needed before the system
asks. `prepareToRecord()` calls your `explainBackground` once, before the first
location question, so this is the place for it.

For Google, the text must be inside the app and in normal use, not only in the
privacy policy. It must contain the word "location", say that it is used in
the background ("when the app is closed", "always in use" or "when the app is
not in use"), and name every feature that uses it
([Google's rules](https://support.google.com/googleplay/android-developer/answer/9799150)):

> This app collects your location to record your route, even when the app is
> closed or not in use. When asked, choose "Allow all the time". It records
> only between Start and Finish.

Add what else you do with it, such as "and shares it with your dispatcher".

For Apple, such a screen may have **only one button**, which leads to the
system's question. Call it "Continue" or "Next", never "Allow", and offer no
way to close the screen
([Apple's guidance](https://developer.apple.com/design/human-interface-guidelines/privacy#Pre-alert-screens-windows-or-views)).
People refuse in the system's question. On Android a "Not now" button is fine.
The [quick start](../README.md#quick-start) has a dialog that does both.

## Google Play

Fill these in under **Play Console → App content**. Your app declares the
permissions through this package, so the forms apply also when you never wrote
them into your own manifest.

### Background location

**Sensitive app permissions → Location permissions** asks for one feature that
needs the background location, and for a video:

- *Why the app needs it:* "The user starts a route and puts the phone away.
  The app records the path, distance and stops until the user presses Finish.
  Without background location the route would end when the screen turns off."
- *The video*, 30 seconds or shorter, on an Android phone, on YouTube or as an
  MP4 on Google Drive. Show, in this order: your explanation, the system's
  question, Start, the app in the background with its notification, and the
  recorded route.

Google allows background location only for a core feature of the app. If the
route is a side feature, expect a refusal.

### Precise location

From 27 January 2027 every app that may use the precise location needs this
second form
([Google's page](https://support.google.com/googleplay/android-developer/answer/17033915)).
The background form does not replace it. The matching use cases are "Live
tracking" and "Navigation".

- *Why approximate location is not enough:* "Approximate location is a circle
  of several kilometres. A route, its length and its stops can't be computed
  from it."
- *Why the location button is not enough:* "The button gives the location once.
  A route needs it all the time while the user is on the way, also with the
  screen off."

### Foreground service

Apps that target Android 14 or later declare each type of foreground service
([Google's page](https://support.google.com/googleplay/android-developer/answer/13392821)).
This package uses one, `location`:

- *Use case:* **Background location updates → User-initiated location
  sharing**, or **Navigation** if that is what your app does. You can also
  describe your own.
- *What it does:* "Records the route the user started, with a notification that
  is visible the whole time and has Pause and Stop."
- *If it is deferred or interrupted:* "The path of that time is missing and
  can't be recorded again."
- *Video:* the user presses Start and the notification appears.

### Data safety

Google counts data as collected when it **leaves the phone**
([Google's page](https://support.google.com/googleplay/android-developer/answer/10787469)).
This package sends nothing itself.

| Your app | What to declare |
|---|---|
| Keeps routes on the phone; the user exports files | Nothing for this package |
| Uploads routes to your server | **Precise location**, collected; for app functionality; optional or required as in your app |
| Uploads steps too | Also **Fitness info** |

Every app fills in the form and links a privacy policy, also one that collects
nothing. The policy must be a normal web page, linked in the store listing and
inside the app, and must say how the location is used, stored and deleted.

### Deleting accounts

If people can create an account in your app, they must be able to ask for its
deletion in the app and on a web page
([Google's page](https://support.google.com/googleplay/android-developer/answer/13327111);
Apple asks for the same in the app). On the phone,
`tracking.storage.eraseEverything(confirmed: true)` does it: it removes
everything of the signed-in person and leaves other accounts alone; see
[Erasing a person](export.md#erasing-a-person). Your server's copy is yours to
delete.

### Wake locks

Google calls it excessive when an app holds partial wake locks for **2 hours or
more within 24 hours** in the background or behind a foreground service. When
that happens in more than 5 % of sessions over 28 days, the app can become less
visible in the store
([Google's page](https://developer.android.com/topic/performance/vitals/excessive-wakelock)).

This package holds one partial wake lock while a route has work to do, and lets
the phone sleep in between. On a phone that wakes up too late for that it holds
the lock for the whole recording ([Platform
setup](platform_setup.md#googles-wake-lock-limit)). Google leaves out wake locks
"created by audio, location" and some job APIs, but does not say whether an
app's own lock beside a location service is among them. So count on it being
counted, and look at **Android vitals → Excessive partial wake locks** in the
weeks after a release.

## App Store

### Notes for the reviewer

Apple allows background location only for the purpose it is made for
([guideline 2.5.4](https://developer.apple.com/app-store/review/guidelines/#software-requirements))
and rejects vague notes. A reviewer sits at a desk and sees no movement, so say
how to try it. In App Store Connect this goes into the notes for App Review:

> The app records the route the user is on. The user presses Start, puts the
> phone away, and presses Finish at the end. Recording must go on while the
> screen is locked or another app is open, so the app uses the background mode
> "location" and asks for "Always". It records only between Start and Finish;
> the blue location indicator is visible the whole time.
>
> To try it: 1. Press Start and choose "Allow While Using App", then "Change to
> Always Allow". 2. Lock the phone and walk for five minutes. 3. Open the app
> and press Finish. The route is on the map.
>
> Account for the review: …

Add a short video of a real route, and an account if the app has a sign-in.

People who refuse the location must still be able to use what doesn't need it,
such as their old routes, the map and the settings
([guideline 5.1.2](https://developer.apple.com/app-store/review/guidelines/#data-use-and-sharing)).
The package never asks by itself: opening it and reading routes needs no
permission. Notifications are never required on an iPhone.

### Texts in `Info.plist`

Apple wants a full sentence that says how and why the data is used. "Location
is needed for a better experience" is rejected.

| Key | Example |
|---|---|
| `NSLocationWhenInUseUsageDescription` | The app records your route on the map from Start to Finish. |
| `NSLocationAlwaysAndWhenInUseUsageDescription` | The app goes on recording your route while the screen is locked or you use another app. |
| `NSMotionUsageDescription` | The app counts your steps and saves battery while you are not moving. |

### Privacy answers

Apple too counts only what **leaves the phone** and is kept
([Apple's page](https://developer.apple.com/app-store/app-privacy-details/)).

| Your app | What to declare |
|---|---|
| Keeps routes on the phone; the user exports files | "Data not collected", as far as this package goes |
| Uploads routes to your server | **Precise Location**, for App Functionality; linked to the user if they sign in |
| Uploads steps too | Also **Fitness** |

Uploading routes doesn't fall under the "optional disclosure", because it is a
main feature and happens again and again.

The package brings its own privacy manifest. It declares no tracking.

## Before you submit

- [ ] The explanation names every feature that uses the location.
- [ ] The privacy policy is linked in the listing and in the app.
- [ ] The videos show the app you submit, in the language you submit.
- [ ] Refusing each permission leaves a usable app and a way to change it.
- [ ] A route of several hours was recorded on a real phone of each system with
      the release build; see [Platform setup](platform_setup.md).
