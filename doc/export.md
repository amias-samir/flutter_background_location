# Export

Export recorded routes as GeoJSON, KML or GPX, convert between those formats,
and remove routes. Back to the [README](../README.md).

## Exporting a completed route

For long or densely sampled routes, prefer the bounded V2 exporter. The opened
controller has it as `tracking.exports`:

```dart
final operation = await tracking.exports.exportTrackV2(
  TrackExportRequest(
    trackId: completedTrackId,
    format: TrackExportFormat.gpx,
    fileName: 'warehouse inspection',
  ),
);
final progress = operation.progress.listen((value) {
  print('${value.pointsWritten} points, ${value.bytesWritten} bytes');
});
try {
  final exported = await operation.result;
  print(exported.destination.contentUri ??
      exported.destination.localFilePath);

  final shareFile =
      await tracking.exports.prepareExportForSharing(exported);
  try {
    // Pass shareFile.path to the host application's sharing package.
  } finally {
    await shareFile.delete();
  }
} finally {
  await progress.cancel();
}
```

To export a completed derived run, set
`TrackExportOptions(geometry: TrackGeometrySelection.derived(run.id))`. The V2
GeoJSON/KML/GPX output labels its source as `derived:<run-id>`. Raw remains the
default and is labeled `raw`. The controllers' `exportTrack` accepts the same
option. Derived exports intentionally reject `includeRejectedPoints`, because
rejected points have no derived coordinates.

On Android 10+, `contentUri` is the reopenable MediaStore handle and
`displayPath` is informational only. On iOS and pre-scoped-storage Android,
`localFilePath` is present instead. Exactly one of those two access handles is
set. The package adds no sharing dependency.

The compatibility exporter below materializes a complete route and returns its
legacy required `path`. Keep it for existing integrations and bounded routes.
`exportTrip` does the same for a whole Trip.

Without a filename, track and trip exports use their route identifier. An
explicit `fileName` overrides it; the correct extension is added or repaired
automatically, and destinations may add a suffix to avoid collisions.

```dart
final result = await tracking.exportTrack(
  trackId: completedTrackId,
  fileName: 'warehouse-inspection-route',
  format: TrackExportFormat.geoJson,
);

print(result.path);
print('${result.pointCount} points in ${result.segmentCount} segments');
```

The default destination is:

- Android: `Download/flutter_background_location`;
- iOS: `Documents/flutter_background_location` inside the app.

On iOS, people find the files in the Files app only when your `Info.plist` has
both of these keys. They show everything in the app's Documents folder, so
keep private files of your own out of it:

```xml
<key>UIFileSharingEnabled</key>
<true/>
<key>LSSupportsOpeningDocumentsInPlace</key>
<true/>
```

iPhone backups leave the exports out unless
[`includeRoutesInBackup`](configuration.md#phone-backups) is set. An app update
can change the path of the app's folder, so don't store the path of an export.
`tracking.managedExports.listManagedExports(trackId)` returns the
current path of the files `exportTrackV2` wrote. Of a file from `exportTrack` or
`exportTrip`, store the name: the folder is the one above.

Android 10 and later use MediaStore and do not need broad storage permission.
For Android 9 and earlier, public Downloads access follows legacy Android
storage rules. The plugin manifest declares `WRITE_EXTERNAL_STORAGE` only up to
API 28, and the default writer returns `export_storage_permission_required`
unless the host has already requested that permission from the user's explicit
Export action. If you do not want to request legacy storage permission, inject a
custom `ExportFileWriter` for those releases.

If a file already exists, the package adds `_1`, `_2`, and so on, also for a
file it wrote before it was installed anew. Android 10 does not show an app
such a file and adds a number of its own there; the result always has the name
the file really got. Export files are plaintext and may
reveal sensitive routes. Delete one that is no longer needed;
`deleteTripExport` does it for the file of a Trip:

<!-- sample: continues warehouse-inspection-route -->
```dart
await tracking.exportFiles.deleteExport(result);
```

Android lets an app delete only files it wrote since it was installed. For an
older one that is still there, the delete throws `delete_export_failed`, and
`eraseEverything` answers `partial`: the user has to delete that file in the
Files app. Android 10 does not show the app such a file at all, so there it
counts as gone.

## Sharing a route

For a share sheet, let the package write the file into the app's cache. It
needs no storage permission, leaves nothing in the phone's downloads, and
works for a route and for a whole Trip:

```dart
final copy = await tracking.exportFiles.prepareTripForSharing(
  tripId: tripId, // or prepareTrackForSharing(trackId: ...)
  format: TrackExportFormat.gpx,
  fileName: 'field visit',
);
try {
  // Pass copy.path and copy.mimeType to your sharing package and wait for it.
} finally {
  await copy.delete();
}
```

A copy your app forgot is removed when the next one is made and it is older
than a day.

## Unfinished routes and point details

Completed tracks export by default. An explicit point-in-time snapshot of an
active or paused track requires opt-in:

```dart
const options = TrackExportOptions(
  allowIncompleteTrackSnapshot: true,
  includeGeoJsonPointFeatures: true,
);
```

## Export geometry

- `TrackExportOptions.geometryContinuity` selects raw evidence, proven
  automatic-gap merging, or explicit connect-all presentation.
- GeoJSON uses a `LineString` for one presentation part and a
  `MultiLineString` for multiple parts.
- GeoJSON segments with fewer than two accepted coordinates are omitted from
  line geometry. Optional point features can preserve them for diagnostics.
- KML writes a line per multi-point segment and a point for a one-fix segment.
  Heights are written as recorded, with 0 for unknown and no `altitudeMode`,
  so KML clients clamp the route to the ground. Android heights are above the
  WGS 84 ellipsoid and iOS heights above mean sea level.
- GPX writes one `<trkseg>` per stored segment, including one-fix segments.
- Rejected points can be included as diagnostics but never enter route
  geometry when their coordinates are invalid or non-finite.
- Recorded stops are exported by default: a GeoJSON Point feature with
  `featureType: stop`, `startedAt`, `endedAt`, `durationSeconds`, `kind`,
  `evidenceCount` and `radiusMeters`; a GPX `<wpt>` of type `stop`, before the
  track, with those values as `fbl:` extensions; and a KML Placemark with a
  `TimeSpan`. Set `TrackExportOptions.includeStops` to false to leave them
  out. Routes without stop records export as before.
- The route's summary is exported with it: GeoJSON route properties, GPX
  `fbl:` metadata extensions and KML `ExtendedData` carry `recordingSeconds`,
  `movingSeconds`, `stoppedSeconds`, `pausedSeconds`, `stopCount`,
  `qualityEventCount` and `visibleGapCount`, plus `maxSpeedMetersPerSecond`,
  `averageMovingSpeedMetersPerSecond`, `stepCount` and
  `cleanedDistanceMeters` when known.
- A derived-geometry export reports the derived line's distance and
  `geometrySource: derived:<run id>`.
- `TrackExportOptions.includeDiagnosticProperties` adds coordinate-free
  per-fix evidence to GeoJSON point features and GPX `fbl:` extensions:
  vertical accuracy, Doppler speed and heading with their accuracies,
  provider, native sampling profile, activity source, raw type, evidence state
  and age, receipt delay, and quality policy version. It is off by default.

Track and Trip exports of 2,000 points or more are encoded on a background
isolate, so long routes do not freeze the UI. If you assemble a route yourself
for `TrackExportService.renderAssembledBundle`, call the static
`TrackExportService.renderAssembledAsync` with the same arguments to get this
behavior. The output is identical either way.

## Converting route file formats

`RouteFormatConverter` converts existing route content directly between
GeoJSON, GPX, and KML. It works in memory, so the host application remains in
control of file selection and storage.

```dart
const converter = RouteFormatConverter();

final gpx = converter.geoJsonToGpx(geoJsonContents);
final kml = converter.gpxToKml(gpxContents);
final geoJson = converter.kmlToGeoJson(kmlContents);
```

For a format chosen at runtime, use `convert`:

<!-- sample: continues const converter -->
```dart
final converted = converter.convert(
  contents: sourceContents,
  sourceFormat: TrackExportFormat.gpx,
  targetFormat: TrackExportFormat.geoJson,
);
```

All six directions are supported. The converter preserves route parts,
elevation, route names, and coordinate timestamps when those values are
available. Format-specific metadata that has no equivalent in the destination
may not be retained. Invalid input or input without usable coordinates throws a
`FormatException`.

The converter is pure and synchronous. For a large file, run it on a
background isolate so the UI stays responsive:

```dart
final converted = await Isolate.run(
  () => const RouteFormatConverter().convert(
    contents: sourceContents,
    sourceFormat: TrackExportFormat.gpx,
    targetFormat: TrackExportFormat.geoJson,
  ),
);
```

The package's own track and Trip exports already encode routes of 2,000
points or more on a background isolate.

## Abort, delete, and erase are different operations

`Complete` retains a successful route. `tracking.privacy` has three more
actions, which are explicit and owner-scoped:

| Action | Route record | Native journal | Upload outbox | Managed exports |
|---|---|---|---|---|
| Abort | Retained as cancelled audit route | Selected track cleared | Removed | Retained |
| Delete | Terminal route removed | Selected track cleared | Removed | Explicit choice |
| Erase | Selected route removed | Selected track cleared | Removed | Removed when managed |

```dart
await tracking.privacy.abortCurrentTrack(
  const AbortTrackRequest(reason: 'operator_cancelled'),
);

await tracking.privacy.deleteRecordedTrack(
  DeleteTrackRequest(
    trackId: selectedTrack.id,
    deleteManagedExports: true,
    confirmed: true, // Set only after explicit host UI confirmation.
  ),
);
```

- **Abort** stops recording without completing the route. Its Trip fails with
  it, or stays suspended when an earlier day was recorded, so that day can
  still be continued or completed.
- **Delete** and **Erase** work on a finished route. One day of a longer Trip
  is refused with `track_is_trip_leg`; use `deleteTrip(tripId)` instead.
- Managed exports are the files `exportTrackV2` wrote. They are listed by
  `tracking.managedExports.listManagedExports(trackId)`
  and removed one by one with `deleteManagedExport(exportId)`.
- Files from `exportTrack` and `exportTrip` are left by Delete and Erase. Call
  `tracking.exportFiles.deleteExport(result)` or `deleteTripExport(result)`
  with the result you got.

If you built the client yourself with the `TrackingClient()` constructor,
create `TrackExportServiceV2` and `TrackingPrivacyService` with the same
repository, adapter and owner.

Retry a command with the same optional `operationId` for idempotent recovery.
Whatever is deleted is overwritten in the database, its log and the phone's
own store of waiting fixes. Flash memory may still hold old copies that only
special equipment can read, and the package cannot remove a file that another
app or person copied.

## Erasing a person

When somebody deletes their account, erase everything the phone has of them:

```dart
final report = await tracking.storage.eraseEverything(confirmed: true);
if (report.status == 'partial') {
  // Something could not be removed yet; report.artifacts says what. Call it
  // again later.
}
```

It ends a recording and exports in progress and removes all routes and Trips of
the signed-in person, uploads still waiting, their export files, the files made for
sharing and what is left of a damaged database. Other accounts on the phone
keep their routes. When the app is closed in the middle, call it again.

A damaged database that has not been read to the end is kept, because routes
of other accounts may be only in it. The answer is then `partial`, nothing of
the erased person comes back out of it, and a later call removes it once it
has been read.

Three things are out of its reach: files somebody moved or shared elsewhere,
files that `exportTrack` or `exportTrip` wrote before version 2.0.0, and files
of these two calls that somebody renamed. On Android 10 and later an export of
`exportTrackV2` is still found after it was renamed.

Remove routes with these calls, never by deleting the database file. On
Android the package keeps a route database that disappears while it is in
use, because Android itself deletes one at a damaged page, so a file the app
deletes before `dispose()` comes back with its routes.

## Deleting a selected recorded route

Delete an individual completed or failed route with:

```dart
await tracking.deleteTrack(trackId);
```

The SQLite foreign-key relationships cascade the deletion to the route's
segments, points, health events, lifecycle operations, pending commands, and
upload-outbox rows. Active, paused, interrupted, starting, and stopping tracks
are rejected because they may still be running or resumable. This operation is
permanent, so export or upload the route first when another copy is required.

