// What the code samples in the guides take for granted: a host app's own
// names. `check_docs.dart` imports this into every sample. Anything
// of the package itself does not belong here.
import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:flutter_background_location_tracker/flutter_background_location_tracker.dart';

late BuildContext context;
late TrackingTripController tracking;

late String userId;
late String organizationId;
late String tripId;
late String trackId;
late String completedTripId;
late String completedTrackId;
late Track selectedTrack;
late TrackStartRequest request;

/// The host's own dialog; returns the user's answer.
Future<bool> showBackgroundLocationDialog(BuildContext context) async => true;

// What the host listens to.
late StreamSubscription<TrackerStatus> statusSubscription;
late StreamSubscription<TrackPoint> pointSubscription;
late StreamSubscription<ActivitySnapshot> activitySubscription;

/// A button of the host.
final class HostButton {
  bool enabled = false;
  bool visible = false;
}

final startButton = HostButton();
final pauseButton = HostButton();
final resumeButton = HostButton();
final completeButton = HostButton();
final setupButton = HostButton();

void showButtons(CurrentTrip? trip, TrackingLifecycleActions actions) {}

// The host's map.
void drawPolyline(Iterable<(double, double)> line) {}
void drawStops(List<TrackStop> stops) {}
void showNote(String text) {}

// Battery state from a package of the host's choice.
late int batteryPercent;
late bool charging;
late bool lowPowerMode;

// Route files of the host.
late String sourceContents;
late String geoJsonContents;
late String gpxContents;
late String kmlContents;
