import 'dart:async';
import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:flutter_background_location_tracker/flutter_background_location_tracker.dart';
import 'package:flutter_background_location_tracker/src/application/native_calls.dart';
import 'package:flutter_test/flutter_test.dart';

import 'native_session_fake.dart';
import 'phone_lab.dart';

const _first = PhoneLab.firstOwner;
const _second = PhoneLab.secondOwner;

/// What the app shows and stores always follows what the phone does.
void main() {
  /// What native code does with a route database it found damage in.
  void setAside(PhoneLab lab) {
    for (final suffix in <String>['', '-wal', '-shm']) {
      final file = File('${lab.databasePath}$suffix');
      if (file.existsSync()) {
        file.renameSync('${lab.databasePath}.damaged$suffix');
      }
    }
  }

  TestWidgetsFlutterBinding.ensureInitialized();

  Future<String> startRoute(PhoneLab lab,
      {TrackingOwner owner = _first}) async {
    final started = await lab.tracking.startNewTrack(
      TrackStartRequest(owner: owner, routeId: 'route'),
    );
    return started.trackId;
  }

  Future<Track> route(PhoneLab lab, String trackId) async =>
      (await lab.app.repository.getTrack(trackId))!;

  Future<Set<String>> issues(PhoneLab lab) async {
    final health = lab.tracking as TrackingDiagnosticsController;
    return health.currentHealth.issues.map((issue) => issue.code).toSet();
  }

  void bringToFront() {
    for (final state in <AppLifecycleState>[
      AppLifecycleState.inactive,
      AppLifecycleState.resumed,
    ]) {
      TestWidgetsFlutterBinding.instance.handleAppLifecycleStateChanged(state);
    }
  }

  group('the phone stops by itself', () {
    test('every button works while its service still closes', () async {
      await PhoneLab.run((lab) async {
        await lab.open();
        final trackId = await startRoute(lab);
        lab.recordFix();
        lab.device.interrupt();
        await lab.settle();

        expect(lab.session.status.lifecycle, TrackerLifecycle.interrupted);
        expect(lab.session.isRecordingNow, isFalse);
        final actions = lab.session.allowedActions;
        expect(actions.commandInProgress, isFalse);
        expect(actions.canResume, isTrue);
        expect(actions.canComplete, isTrue);

        final resumed = await lab.tracking.resumeCurrentTrack();
        expect(resumed.trackId, trackId);
        expect(lab.session.isRecordingNow, isTrue);
      });
    });

    test('a late report about an earlier capture ends nothing', () async {
      await PhoneLab.run((lab) async {
        await lab.open();
        final trackId = await startRoute(lab);
        for (final late in <TrackerLifecycle>[
          TrackerLifecycle.interrupted,
          TrackerLifecycle.idle,
          TrackerLifecycle.failed,
          TrackerLifecycle.stopping,
        ]) {
          lab.app.tracker.emitLateStatus(late, trackId);
          await lab.settle();
          expect(lab.session.isRecordingNow, isTrue, reason: late.name);
        }
        expect((await route(lab, trackId)).status, TrackStatus.active);
      });
    });
  });

  group('waiting for access', () {
    for (final blocker in <String>[
      CaptureBlocker.locationServicesDisabled,
      CaptureBlocker.preciseLocationRequired,
      CaptureBlocker.foregroundLocationRequired,
    ]) {
      test('$blocker keeps the route and says why', () async {
        await PhoneLab.run((lab) async {
          await lab.open();
          final trackId = await startRoute(lab);
          lab.recordFix();
          final since = lab.now;
          lab.device.setBlocker(blocker, since: since);
          await lab.settle();

          expect(lab.session.status.lifecycle, TrackerLifecycle.tracking);
          expect(lab.session.isRecordingNow, isFalse);
          expect(lab.session.captureBlocker, blocker);
          expect(lab.session.status.captureBlockedSince, since);
          expect(lab.session.allowedActions.canPause, isTrue);
          expect(lab.session.allowedActions.canComplete, isTrue);
          expect(await issues(lab), contains(blocker));

          // Hours without a fix are explained, so they are no silent GPS.
          await lab.elapse(const Duration(hours: 2));
          expect(await issues(lab), isNot(contains('native_fix_stale')));
          expect((await route(lab, trackId)).status, TrackStatus.active);

          lab.device.setBlocker(null);
          await lab.settle();
          expect(lab.session.isRecordingNow, isTrue);
          expect(lab.session.captureBlocker, isNull);
          expect(await issues(lab), isNot(contains(blocker)));
          lab.recordFix();
          await lab.settle();
          expect((await route(lab, trackId)).status, TrackStatus.active);
          await lab.tracking.completeCurrentTrack();
          expect(await lab.lostFixes(), isEmpty);
        });
      });
    }

    test('an app that opens meanwhile shows the waiting route', () async {
      await PhoneLab.run((lab) async {
        await lab.open();
        final trackId = await startRoute(lab);
        lab.recordFix();
        lab.device.setBlocker(CaptureBlocker.locationServicesDisabled);
        await lab.settle();
        lab.kill();
        lab.device.restartService();

        await lab.open();
        expect(lab.session.currentTrack?.id, trackId);
        expect(lab.session.status.lifecycle, TrackerLifecycle.tracking);
        expect(
          lab.session.captureBlocker,
          CaptureBlocker.locationServicesDisabled,
        );
        await lab.tracking.completeCurrentTrack();
        expect((await route(lab, trackId)).status, TrackStatus.completed);
      });
    });

    test('Battery Saver is named, and the route still records', () async {
      await PhoneLab.run((lab) async {
        await lab.open();
        await startRoute(lab);
        lab.device.setBlocker(CaptureBlocker.batterySaverStopsLocation);
        await lab.settle();
        expect(lab.session.isRecordingNow, isTrue);
        expect(
          lab.session.captureBlocker,
          CaptureBlocker.batterySaverStopsLocation,
        );
      });
    });
  });

  group('the phone records again by itself', () {
    test('its route is taken over, in a segment from its first fix', () async {
      await PhoneLab.run((lab) async {
        await lab.open();
        final trackId = await startRoute(lab);
        lab.recordFix();
        await lab.settle();
        lab.kill();
        // The reboot: the app opens before the phone records again.
        lab.now = lab.now.add(const Duration(minutes: 20));
        await lab.open();
        expect(lab.session.status.lifecycle, TrackerLifecycle.interrupted);

        lab.device.restartService();
        final firstFix = lab.recordFix();
        lab.recordFix();
        await lab.settle();
        expect(lab.session.isRecordingNow, isTrue);
        expect(lab.session.currentTrack?.id, trackId);

        await lab.tracking.completeCurrentTrack();
        final bundle = await lab.tracking.loadTrackBundle(trackId);
        expect(bundle.segments, hasLength(2));
        expect(bundle.segments.last.points, hasLength(2));
        expect(bundle.segments.last.segment.startedAt, firstFix.capturedAt);
        expect(await lab.lostFixes(), isEmpty);
        expect(lab.device.capturing, isFalse);
      });
    });

    test('completing at once still stores what it recorded', () async {
      await PhoneLab.run((lab) async {
        await lab.open();
        final trackId = await startRoute(lab);
        lab.recordFix();
        await lab.settle();
        lab.kill();
        await lab.open();
        // No report arrives, only the command.
        lab.device.beginCapture();
        lab.device.journalFix(
          LocationSample(
            latitude: 27.71,
            longitude: 85.3,
            horizontalAccuracy: 5,
            capturedAt: lab.now.add(const Duration(minutes: 1)),
            eventId: 'unseen',
            trackId: trackId,
            captureGenerationId: lab.device.generation,
          ),
        );
        lab.recorded['unseen'] = trackId;
        lab.now = lab.now.add(const Duration(minutes: 2));
        await lab.tracking.completeCurrentTrack();
        expect((await route(lab, trackId)).status, TrackStatus.completed);
        expect(await lab.lostFixes(), isEmpty);
        final bundle = await lab.tracking.loadTrackBundle(trackId);
        expect(
          bundle.segments.expand((segment) => segment.points),
          hasLength(2),
        );
        expect(lab.device.capturing, isFalse);
      });
    });

    test('another account neither takes it over nor sees it', () async {
      await PhoneLab.run((lab) async {
        await lab.open();
        final trackId = await startRoute(lab);
        lab.recordFix();
        await lab.settle();
        lab.kill();
        lab.device.restartService();
        lab.recordFix();

        await lab.open(owner: _second);
        expect(lab.session.currentTrack, isNull);
        expect(lab.session.lastPoint, isNull);
        expect(lab.session.blockerCode, 'owner_scope_conflict');
        // It goes on for the account it belongs to.
        expect(lab.device.trackId, trackId);
        expect(await lab.lostFixes(), isEmpty);
      });
    });
  });

  group('missing fixes', () {
    test('a fix that never arrived is reported', () async {
      await PhoneLab.run((lab) async {
        await lab.open();
        await startRoute(lab);
        lab.recordFix();
        await lab.settle();
        expect(await issues(lab), isNot(contains('fixes_missing')));
        lab.kill();
        lab.device.restartService();
        for (var index = 0; index < 3; index += 1) {
          lab.recordFix();
        }
        lab.device.journal.removeAt(1);
        await lab.open();
        await lab.settle();
        expect(await issues(lab), contains('fixes_missing'));

        // A route that no longer exists misses nothing.
        final trackId = lab.session.currentTrack!.id;
        await lab.tracking.completeCurrentTrack();
        await (lab.tracking as TrackingPrivacyController).deleteRecordedTrack(
          DeleteTrackRequest(trackId: trackId, confirmed: true),
        );
        await (lab.tracking as TrackingDiagnosticsController)
            .createSupportReport();
        expect(await issues(lab), isNot(contains('fixes_missing')));
      });
    });

    test('of another account are not reported', () async {
      await PhoneLab.run((lab) async {
        await lab.open();
        await startRoute(lab);
        lab.recordFix();
        await lab.settle();
        lab.kill();
        lab.device.restartService();
        for (var index = 0; index < 3; index += 1) {
          lab.recordFix();
        }
        lab.device.journal.removeAt(1);
        await lab.open(owner: _second);
        await lab.settle();
        await (lab.tracking as TrackingDiagnosticsController)
            .createSupportReport();
        expect(await issues(lab), isNot(contains('fixes_missing')));
      });
    });

    test('fixes that were set aside or waited are not missing', () async {
      await PhoneLab.run((lab) async {
        await lab.open();
        final trackId = await startRoute(lab);
        for (var index = 0; index < 5; index += 1) {
          lab.recordFix(latitude: index == 2 ? double.nan : null);
        }
        await lab.settle();
        lab.kill();
        lab.device.restartService();
        for (var index = 0; index < 40; index += 1) {
          lab.recordFix();
        }
        await lab.open();
        await lab.settle();
        await lab.tracking.pauseCurrentTrack();
        await lab.settle();
        expect(await issues(lab), isNot(contains('fixes_missing')));
        expect(await lab.lostFixes(), isEmpty);
        expect(
          await lab.query('SELECT 1 FROM quarantined_native_events'),
          hasLength(1),
        );
        expect((await route(lab, trackId)).status, TrackStatus.paused);
      });
    });
  });

  group('a silent GPS', () {
    Future<void> isNoticed(PhoneLab lab) async {
      expect(lab.session.fixState, isNot(TrackingFixState.stale));
      await lab.elapse(const Duration(minutes: 5));
      expect(lab.session.fixState, TrackingFixState.stale);
      expect(await issues(lab), contains('native_fix_stale'));
      lab.recordFix();
      await lab.settle();
      expect(lab.session.fixState, TrackingFixState.healthy);
    }

    test('is noticed within five minutes', () async {
      await PhoneLab.run((lab) async {
        await lab.open();
        await startRoute(lab);
        lab.recordFix();
        await lab.settle();
        await isNoticed(lab);
      });
    });

    test('is noticed after Resume', () async {
      await PhoneLab.run((lab) async {
        await lab.open();
        await startRoute(lab);
        lab.recordFix();
        await lab.settle();
        await lab.tracking.pauseCurrentTrack();
        await lab.tracking.resumeCurrentTrack();
        lab.recordFix();
        await lab.settle();
        await isNoticed(lab);
      });
    });

    test('is noticed after the app was opened again', () async {
      await PhoneLab.run((lab) async {
        await lab.open();
        await startRoute(lab);
        lab.recordFix();
        await lab.settle();
        lab.kill();
        lab.device.restartService();
        await lab.open();
        await isNoticed(lab);
      });
    });

    test('is noticed after the phone started recording again', () async {
      await PhoneLab.run((lab) async {
        await lab.open();
        await startRoute(lab);
        lab.recordFix();
        await lab.settle();
        lab.kill();
        await lab.open();
        lab.device.restartService();
        lab.recordFix();
        await lab.settle();
        await isNoticed(lab);
      });
    });

    test('is normal at a stop', () async {
      await PhoneLab.run((lab) async {
        await lab.open();
        await startRoute(lab);
        lab.recordFix();
        lab.device.profile = SamplingProfile.stationary;
        lab.app.tracker.emitStatus();
        await lab.settle();
        for (var minutes = 0; minutes < 60; minutes += 5) {
          await lab.elapse(const Duration(minutes: 5));
          expect(await issues(lab), isNot(contains('native_fix_stale')));
        }
        // Moving again, the next fix may take its time.
        lab.device.profile = SamplingProfile.moving;
        lab.app.tracker.emitStatus();
        await lab.elapse(const Duration(minutes: 2));
        expect(await issues(lab), isNot(contains('native_fix_stale')));
        await lab.elapse(const Duration(minutes: 3));
        expect(await issues(lab), contains('native_fix_stale'));
      });
    });

    test('is normal when the app is opened at a stop', () async {
      await PhoneLab.run((lab) async {
        await lab.open();
        await startRoute(lab);
        lab.recordFix();
        await lab.settle();
        lab.kill();
        lab.device.restartService();
        lab.recordFix();
        lab.device.profile = SamplingProfile.stationary;
        await lab.open();
        await lab.settle();
        expect(
          lab.session.status.samplingProfile,
          SamplingProfile.stationary,
        );
        await lab.elapse(const Duration(minutes: 10));
        expect(await issues(lab), isNot(contains('native_fix_stale')));
      });
    });
  });

  group('steps', () {
    test('never enter the next route', () async {
      await PhoneLab.run((lab) async {
        lab.device.steps = 0;
        await lab.open();
        final before = await startRoute(lab);
        // The phone counts from the moment its service records.
        await lab.settle();
        lab.device.steps = 3441;
        lab.recordFix();
        await lab.settle();
        await lab.tracking.completeCurrentTrack();
        expect(lab.device.stepFinal?.stepCount, 3441);

        final next = await startRoute(lab);
        await lab.settle();
        lab.device.steps = 373;
        lab.recordFix();
        await lab.settle();
        await lab.tracking.pauseCurrentTrack();
        await lab.tracking.completeCurrentTrack();

        final summaries = lab.tracking as TrackingSummaryController;
        expect((await summaries.routeSummary(before)).stepCount, 3441);
        expect((await summaries.routeSummary(next)).stepCount, 373);
      });
    });

    test('of a killed app stay with their route', () async {
      await PhoneLab.run((lab) async {
        lab.device.steps = 0;
        await lab.open();
        final before = await startRoute(lab);
        await lab.settle();
        lab.device.steps = 900;
        lab.recordFix();
        await lab.settle();
        await lab.tracking.completeCurrentTrack();
        lab.kill();
        await lab.open();
        // The final count of the first route is still what the phone has.
        final next = await startRoute(lab);
        await lab.tracking.completeCurrentTrack();
        final summaries = lab.tracking as TrackingSummaryController;
        expect((await summaries.routeSummary(before)).stepCount, 900);
        expect((await summaries.routeSummary(next)).stepCount ?? 0, 0);
      });
    });

    test('of every capture of a route count, not only of the newest', () async {
      await PhoneLab.run((lab) async {
        lab.device.steps = 0;
        await lab.open();
        final trackId = await startRoute(lab);
        for (var round = 0; round < 3; round += 1) {
          lab.device.steps = 100;
          lab.recordFix();
          // Steps after the last fix are only in the final count.
          lab.device.steps = 140;
          lab.device.setBlocker(CaptureBlocker.locationServicesDisabled);
          lab.device.setBlocker(null);
          await lab.settle();
        }
        await lab.tracking.completeCurrentTrack();
        final summaries = lab.tracking as TrackingSummaryController;
        expect((await summaries.routeSummary(trackId)).stepCount, 420);
      });
    });
  });

  group('opening', () {
    test('returns while the journal is still being read', () async {
      await PhoneLab.run((lab) async {
        await lab.open();
        final trackId = await startRoute(lab);
        lab.recordFix();
        await lab.settle();
        lab.kill();
        lab.device.restartService();
        for (var index = 0; index < 250; index += 1) {
          lab.recordFix();
        }
        final gate = Completer<void>();
        final opened = lab.open(
          prepare: (app) => app.tracker
            ..journalPageSize = 100
            ..journalGate = gate.future,
        );
        await lab.settle();
        await lab.elapse(const Duration(seconds: 1));
        await opened;
        expect(lab.session.isRecordingNow, isTrue);
        expect(lab.session.currentTrack?.id, trackId);
        expect(lab.session.allowedActions.canPause, isTrue);

        // A live fix waits its turn, and so does a command.
        final live = lab.recordFix();
        final paused = lab.tracking.pauseCurrentTrack();
        await lab.settle();
        expect(lab.device.capturing, isTrue);
        gate.complete();
        await paused;
        expect(lab.session.unsavedFixCount, 0);
        expect(await lab.lostFixes(), isEmpty);
        expect(lab.device.journal, isEmpty);
        final points = await lab.query(
          'SELECT native_event_id AS id, accepted FROM track_points '
          'ORDER BY sequence',
        );
        expect(points, hasLength(252));
        expect(points.last['id'], live.eventId);
        expect(points.every((row) => row['accepted'] == 1), isTrue);
      });
    });

    test('keeps the order when the phone falls silent in between', () async {
      await PhoneLab.run((lab) async {
        await lab.open();
        final trackId = await startRoute(lab);
        lab.recordFix();
        await lab.settle();
        lab.kill();
        lab.device.restartService();
        for (var index = 0; index < 250; index += 1) {
          lab.recordFix();
        }
        var pages = 0;
        await lab.open(
          prepare: (app) => app.tracker.faultFor = (call) =>
              call == 'pendingLocationPage' && ++pages == 2
                  ? NativeFault.unanswered
                  : null,
        );
        lab.recordFix();
        await lab.settle();
        await lab.elapse(const Duration(minutes: 1));
        expect(lab.device.journal, isEmpty);
        final points = await lab.query(
          'SELECT native_event_id AS id, segment_id FROM track_points '
          'WHERE track_id = ? ORDER BY sequence',
          <Object?>[trackId],
        );
        expect(points.map((row) => row['id']), lab.recorded.keys);
        expect(points.map((row) => row['segment_id']).toSet(), hasLength(2));
      });
    });

    test('counts down the fixes that are still being stored', () async {
      await PhoneLab.run((lab) async {
        await lab.open();
        await startRoute(lab);
        lab.kill();
        lab.device.restartService();
        for (var index = 0; index < 250; index += 1) {
          lab.recordFix();
        }
        await lab.open();
        final shown = <int>[lab.session.unsavedFixCount];
        final subscription = lab.tracking.sessionStream
            .listen((session) => shown.add(session.unsavedFixCount));
        await lab.settle();
        await subscription.cancel();
        expect(shown, contains(250));
        expect(shown.last, 0);
        final falling = shown.toList()..sort((a, b) => b.compareTo(a));
        expect(shown, falling);
      });
    });

    test('works while one recovery step keeps failing', () async {
      await PhoneLab.run((lab) async {
        await lab.open();
        final trackId = await startRoute(lab);
        lab.recordFix();
        await lab.settle();
        lab.kill();
        var refuse = true;
        lab.device.restartService();
        await lab.open(
          prepare: (app) => app.tracker.faultFor = (call) =>
              refuse && call == 'pendingUserAction'
                  ? NativeFault.refused
                  : null,
        );
        await lab.settle();
        expect(lab.session.isRecordingNow, isTrue);
        final health = lab.tracking as TrackingDiagnosticsController;
        await health.createSupportReport();
        expect(await issues(lab), contains('recovery_incomplete'));

        // Stop tapped meanwhile is applied with the next try.
        lab.device.tapNotification(NativeUserActionType.stop);
        await lab.settle();
        refuse = false;
        await lab.elapse(const Duration(minutes: 1));
        expect((await route(lab, trackId)).status, TrackStatus.completed);
        await health.createSupportReport();
        expect(await issues(lab), isNot(contains('recovery_incomplete')));
      });
    });
  });

  group('the health report', () {
    TrackingPermissionState batterySaver({required bool on}) =>
        TrackingPermissionState(
          platform: 'test',
          location: LocationPermissionLevel.always,
          locationServiceEnabled: true,
          preciseLocation: true,
          activityRecognitionGranted: true,
          notificationGranted: true,
          batterySaverStopsLocation: on,
        );

    test('forgets a silent GPS once the route has ended', () async {
      for (final end in <Future<Object> Function(PhoneLab lab)>[
        (lab) => lab.tracking.pauseCurrentTrack(),
        (lab) => lab.tracking.completeCurrentTrack(),
      ]) {
        await PhoneLab.run((lab) async {
          await lab.open();
          await startRoute(lab);
          lab.recordFix();
          await lab.settle();
          await lab.elapse(const Duration(minutes: 5));
          expect(await issues(lab), contains('native_fix_stale'));
          await end(lab);
          await lab.settle();
          expect(await issues(lab), isNot(contains('native_fix_stale')));
        });
      }
    });

    test('is renewed when the user comes back from the settings', () async {
      await PhoneLab.run((lab) async {
        await lab.open();
        lab.app.tracker.permissionState = batterySaver(on: true);
        await startRoute(lab);
        bringToFront();
        await lab.settle();
        expect(await issues(lab), <String>{
          CaptureBlocker.batterySaverStopsLocation,
        });
        lab.app.tracker.permissionState = batterySaver(on: false);
        bringToFront();
        await lab.settle();
        expect(await issues(lab), isEmpty);
      });
    });

    test('is renewed once a backlog is stored', () async {
      await PhoneLab.run((lab) async {
        await lab.open();
        await startRoute(lab);
        lab.recordFix();
        await lab.settle();
        lab.kill();
        lab.device.restartService();
        for (var index = 0; index < 400; index += 1) {
          lab.recordFix();
        }
        await lab.open(
          prepare: (app) =>
              app.tracker.permissionState = batterySaver(on: true),
        );
        expect(lab.session.unsavedFixCount, greaterThan(0));
        expect(await issues(lab), isNotEmpty);
        lab.app.tracker.permissionState = batterySaver(on: false);
        await lab.until(() => lab.session.unsavedFixCount == 0);
        await lab.settle();
        expect(await issues(lab), isEmpty);
      });
    });
  });

  group('a database that cannot store', () {
    test('loses nothing, keeps the order and says so', () async {
      await PhoneLab.run((lab) async {
        await lab.open();
        final trackId = await startRoute(lab);
        lab.recordFix();
        await lab.settle();
        lab.app.database.failure = 13;
        for (var index = 0; index < 4; index += 1) {
          lab.recordFix();
          await lab.settle();
        }
        expect(lab.session.isRecordingNow, isTrue);
        expect(await issues(lab), contains('route_storage_unavailable'));
        expect(lab.device.journal, hasLength(4));
        await expectLater(
          lab.tracking.pauseCurrentTrack(),
          throwsA(anything),
          reason: 'nothing can be stored',
        );
        lab.app.database.failure = null;
        await lab.elapse(const Duration(minutes: 1));
        expect(lab.device.journal, isEmpty);
        expect(await issues(lab), isNot(contains('route_storage_unavailable')));
        final points = await lab.query(
          'SELECT native_event_id AS id, accepted FROM track_points '
          'ORDER BY sequence',
        );
        expect(points.map((row) => row['id']), lab.recorded.keys);
        expect(points.every((row) => row['accepted'] == 1), isTrue);
        expect(
          (await route(lab, trackId)).status,
          isIn(<TrackStatus>[TrackStatus.active, TrackStatus.paused]),
        );
      });
    });
  });

  test('a route comes back from a damaged database and goes on', () async {
    await PhoneLab.run((lab) async {
      await lab.open();
      final trackId = await startRoute(lab);
      lab.recordFix();
      await lab.settle();
      lab.kill();
      lab.device.restartService();
      for (var index = 0; index < 30; index += 1) {
        lab.recordFix();
      }
      // The phone sets the damaged file aside before the app opens it.
      setAside(lab);
      await lab.open();
      await lab.settle();
      expect(lab.session.currentTrack?.id, trackId);
      expect(lab.session.isRecordingNow, isTrue);
      expect(lab.device.journal, isEmpty);
      lab.recordFix();
      await lab.settle();
      await lab.tracking.completeCurrentTrack();
      expect((await route(lab, trackId)).acceptedPointCount, 32);
      expect(await lab.lostFixes(), isEmpty);
    });
  });

  test('a database nobody can read leaves its fixes on the phone', () async {
    await PhoneLab.run((lab) async {
      await lab.open();
      await startRoute(lab);
      lab.recordFix();
      await lab.settle();
      lab.kill();
      lab.device.restartService();
      for (var index = 0; index < 30; index += 1) {
        lab.recordFix();
      }
      setAside(lab);
      File('${lab.databasePath}.damaged')
          .writeAsBytesSync(List<int>.filled(4096, 7));
      await lab.open();
      await lab.settle();
      expect(lab.session.allowedActions.canStartNew, isTrue);
      expect(lab.device.journal, hasLength(30));

      // They are in nobody's way.
      final next = await startRoute(lab);
      lab.recordFix();
      await lab.settle();
      await lab.tracking.completeCurrentTrack();
      expect((await route(lab, next)).acceptedPointCount, 1);
      expect(lab.device.journal, hasLength(30));

      // Without the file nobody can tell any more whose they were.
      File('${lab.databasePath}.damaged').deleteSync();
      await lab.open();
      await lab.settle();
      expect(lab.device.journal, isEmpty);
    });
  });

  group('commands the phone refuses or never answers', () {
    for (final fault in <NativeFault>[
      NativeFault.refused,
      NativeFault.unanswered,
    ]) {
      test('Pause: ${fault.name}, and it never runs later', () async {
        await PhoneLab.run((lab) async {
          await lab.open();
          final trackId = await startRoute(lab);
          lab.recordFix();
          lab.app.tracker.faults['pause'] = fault;
          await expectLater(
            lab.tracking.pauseCurrentTrack(),
            throwsA(isA<TrackingNativeException>()),
          );
          await lab.settle();
          expect(lab.session.isRecordingNow, isTrue);
          expect(lab.session.allowedActions.canPause, isTrue);
          lab.recordFix();
          await lab.settle();
          lab.kill();
          lab.device.restartService();
          await lab.open();
          expect((await route(lab, trackId)).status, TrackStatus.active);
          expect(lab.session.isRecordingNow, isTrue);
          // Stop still works.
          await lab.tracking.completeCurrentTrack();
          expect(await lab.lostFixes(), isEmpty);
        });
      });
    }

    for (final complete in <bool>[false, true]) {
      final command = complete ? 'Complete' : 'Pause';
      test(
          '$command: a phone that takes longer than the app waits is not '
          'given up', () async {
        await PhoneLab.run((lab) async {
          await lab.open();
          final trackId = await startRoute(lab);
          lab.recordFix();
          await lab.settle();
          lab.app.tracker.faults[complete ? 'stop' : 'pause'] =
              NativeFault.slow;
          // Play services hand over the fix they held back.
          LocationSample? last;
          lab.device.whileStopping = (asked) {
            if (asked == 0) last = lab.recordFix();
          };
          final changed = <String?>[];
          final changes = lab.tracking.trackHistoryEvents.listen(
            (event) => changed.add(event.trackId),
          );
          addTearDown(changes.cancel);
          Object? error;
          final outcome = (complete
                  ? lab.tracking.completeCurrentTrack()
                  : lab.tracking.pauseCurrentTrack())
              .then<void>((_) {}, onError: (Object thrown) => error = thrown);
          await outcome;
          // The command returned without it, so nothing has changed yet.
          expect(changed, isNot(contains(trackId)));
          // The app says that it does not know yet, and what the phone does.
          expect(
            error,
            isA<TrackingNativeException>()
                .having((e) => e.code, 'code', 'native_call_timeout'),
          );
          await lab.settle();
          // A second later the phone has stopped, and the route is what the
          // user asked for.
          expect(lab.device.capturing, isFalse);
          expect(
            (await route(lab, trackId)).status,
            complete ? TrackStatus.completed : TrackStatus.paused,
          );
          expect(lab.session.isRecordingNow, isFalse);
          expect(
            lab.session.allowedActions.canResume,
            complete ? isFalse : isTrue,
          );
          // Lists hear of it, although no command returned with it.
          expect(changed, contains(trackId));
          expect(
            await lab.query(
              'SELECT 1 FROM track_points WHERE native_event_id = ?',
              <Object?>[last!.eventId],
            ),
            hasLength(1),
          );
          expect(await lab.lostFixes(), isEmpty);
          expect(
            await lab.query('SELECT 1 FROM pending_tracking_commands'),
            isEmpty,
          );
        });
      });
    }

    test(
        'Pause: a phone that never stops goes on recording, and so does the app',
        () async {
      await PhoneLab.run((lab) async {
        await lab.open();
        final trackId = await startRoute(lab);
        lab.recordFix();
        await lab.settle();
        lab.device.stopTakes = 1 << 30;
        await expectLater(
          lab.tracking.pauseCurrentTrack(),
          throwsA(
            isA<TrackingNativeException>()
                .having((e) => e.code, 'code', 'native_call_timeout'),
          ),
        );
        await lab.settle();
        // After a second wait the command is given up.
        expect(lab.device.capturing, isTrue);
        expect((await route(lab, trackId)).status, TrackStatus.active);
        expect(lab.session.isRecordingNow, isTrue);
        expect(
          await lab.query('SELECT 1 FROM pending_tracking_commands'),
          isEmpty,
        );
        lab.recordFix();
        // The phone pauses after all: that is what is stored.
        lab.device.finishStopping();
        await lab.settle();
        expect((await route(lab, trackId)).status, TrackStatus.paused);
        expect(lab.session.allowedActions.canResume, isTrue);
        expect(await lab.lostFixes(), isEmpty);
      });
    });

    test(
        'Complete: an app that was started again waits twice for a slow '
        'phone, as one that was not', () async {
      await PhoneLab.run((lab) async {
        await lab.open();
        final trackId = await startRoute(lab);
        lab.recordFix();
        await lab.settle();
        // The app ends before the phone hears of the stop; Android starts
        // the service again, and it goes on recording.
        lab.app.tracker.faults['stop'] = NativeFault.killedBefore;
        unawaited(
          lab.tracking.completeCurrentTrack().then<void>(
                (_) {},
                onError: (Object _) {},
              ),
        );
        await lab.killed;
        lab.device.restartService();
        // Longer than one wait of the app.
        lab.device.stopTakes = nativeStopLooks + 50;

        await lab.open();
        await lab.settle();
        // Not given up after the first wait of this app: it tries again.
        expect(
          await lab.query('SELECT 1 FROM pending_tracking_commands'),
          hasLength(1),
        );
        await lab.elapse(const Duration(minutes: 1));
        await lab.settle();
        // The phone stopped during the second wait, and the route is what
        // the user asked for.
        expect(lab.device.capturing, isFalse);
        expect((await route(lab, trackId)).status, TrackStatus.completed);
        expect(
          await lab.query('SELECT 1 FROM pending_tracking_commands'),
          isEmpty,
        );
        expect(await lab.lostFixes(), isEmpty);
      });
    });

    test('a phone that is stopping is watched for a limited time', () {
      expect(looksAgainAtStop(0, Duration.zero), isTrue);
      expect(
        looksAgainAtStop(nativeStopLooks - 1, const Duration(seconds: 5)),
        isTrue,
      );
      expect(
        looksAgainAtStop(nativeStopLooks, const Duration(seconds: 5)),
        isFalse,
      );
      // Its answers take seconds each.
      expect(looksAgainAtStop(2, nativeStopWatchLimit), isFalse);
    });

    test('Pause: one question the phone does not answer changes nothing',
        () async {
      await PhoneLab.run((lab) async {
        await lab.open();
        final trackId = await startRoute(lab);
        lab.recordFix();
        await lab.settle();
        lab.device.stopTakes = 3;
        // The first question after the phone took the pause.
        var asked = -1;
        lab.app.tracker.faultFor = (call) {
          if (call == 'pause') asked = 0;
          if (call != 'isRunning' || asked < 0) return null;
          return asked++ == 0 ? NativeFault.refused : null;
        };
        await lab.tracking.pauseCurrentTrack();
        expect((await route(lab, trackId)).status, TrackStatus.paused);
        expect(lab.session.status.lifecycle, TrackerLifecycle.paused);
      });
    });

    test('a refused start leaves nothing recording', () async {
      await PhoneLab.run((lab) async {
        await lab.open();
        lab.app.tracker.faults['start'] = NativeFault.refused;
        await expectLater(
          startRoute(lab),
          throwsA(isA<TrackingNativeException>()),
        );
        expect(lab.session.allowedActions.commandInProgress, isFalse);
        expect(lab.session.allowedActions.canResume, isTrue);
        final resumed = await lab.tracking.resumeCurrentTrack();
        expect(resumed.track.status, TrackStatus.active);
        expect(lab.session.isRecordingNow, isTrue);
      });
    });

    test('a phone that never answers does not keep the app open', () async {
      await PhoneLab.run((lab) async {
        await lab.open();
        lab.app.tracker.faultFor = (_) => NativeFault.unanswered;
        await lab.tracking.dispose();
      });
    });
  });

  group('new settings for a running route', () {
    const medium = TrackingConfig(accuracy: TrackingAccuracy.medium);
    const low = TrackingConfig(accuracy: TrackingAccuracy.low);

    Future<void> change(PhoneLab lab, [TrackingConfig config = medium]) =>
        (lab.tracking as TrackingConfigurationController)
            .updateTrackingConfig(config);

    /// The settings the phone, the route and its newest epoch have.
    Future<Set<String>> settings(PhoneLab lab, String trackId) async =>
        <String>{
          lab.device.config!.toJson(),
          (await route(lab, trackId)).config.toJson(),
          (await lab.app.repository.activeConfigurationEpoch(trackId))!
              .resolvedConfig
              .toJson(),
        };

    for (final waiting in <bool>[false, true]) {
      test('apply without ending it, waiting: $waiting', () async {
        await PhoneLab.run((lab) async {
          await lab.open();
          final trackId = await startRoute(lab);
          lab.recordFix();
          await lab.settle();
          if (waiting) {
            lab.device.setBlocker(
              CaptureBlocker.locationServicesDisabled,
              since: lab.now,
            );
            await lab.settle();
          }
          // What a phone in the background, or without access, says to a new
          // start.
          lab.device.locationAllowed = false;
          final generation = lab.device.generation;

          await change(lab);
          await lab.settle();

          expect((await route(lab, trackId)).status, TrackStatus.active);
          expect(lab.device.capturing, !waiting);
          expect(lab.device.generation, generation);
          expect(await settings(lab, trackId), <String>{medium.toJson()});
          expect(lab.session.status.lifecycle, TrackerLifecycle.tracking);
          expect(lab.session.isRecordingNow, !waiting);
          expect(
            lab.session.captureBlocker,
            waiting ? CaptureBlocker.locationServicesDisabled : null,
          );

          if (waiting) {
            lab.device.setBlocker(null);
            await lab.settle();
          }
          lab.recordFix();
          await lab.settle();
          final bundle = await lab.app.repository.loadTrackBundle(trackId);
          expect(bundle.track.acceptedPointCount, 2);
          expect(bundle.segments, hasLength(1));
        });
      });
    }

    test('that the phone refuses change nothing, now or later', () async {
      for (final fault in <NativeFault>[
        NativeFault.refused,
        NativeFault.failedAfterwards,
        NativeFault.unanswered,
        NativeFault.answerLost,
      ]) {
        await PhoneLab.run((lab) async {
          await lab.open();
          final trackId = await startRoute(lab);
          lab.recordFix();
          await lab.settle();
          lab.app.tracker.faults['updateConfig'] = fault;

          await expectLater(
            change(lab),
            throwsA(isA<TrackingNativeException>()),
          );
          expect(lab.session.isRecordingNow, isTrue, reason: fault.name);
          await lab.elapse(const Duration(minutes: 1));

          expect(
            await settings(lab, trackId),
            <String>{const TrackingConfig().toJson()},
            reason: fault.name,
          );
          expect(
            await lab.query('SELECT id FROM pending_configuration_updates'),
            isEmpty,
            reason: fault.name,
          );
          // The next change is a new one.
          await change(lab, low);
          expect(
            await settings(lab, trackId),
            <String>{low.toJson()},
            reason: fault.name,
          );
        });
      }
    });

    test('cut off by the end of the app are completed for its route only',
        () async {
      await PhoneLab.run((lab) async {
        await lab.open();
        final trackId = await startRoute(lab);
        lab.recordFix();
        await lab.settle();
        lab.app.tracker.faults['updateConfig'] = NativeFault.killedAfterwards;
        unawaited(change(lab));
        await lab.killed;
        // The phone doesn't record again by itself, and the next one to open
        // the app is someone else.
        await lab.open(owner: _second);
        await lab.settle();

        expect(lab.device.capturing, isFalse);
        expect((await route(lab, trackId)).status, TrackStatus.interrupted);
        expect(await settings(lab, trackId), <String>{medium.toJson()});
      });
    });
  });

  group('the last good position', () {
    test('is the newest fix that became part of the route', () async {
      await PhoneLab.run((lab) async {
        await lab.open();
        await startRoute(lab);
        expect(lab.session.lastAcceptedAt, isNull);
        lab.recordFix();
        await lab.settle();
        final good = lab.now;
        expect(lab.session.lastAcceptedAt, good);

        // Too inaccurate for the route, but the newest the phone has.
        lab.recordFix(accuracy: 400);
        await lab.settle();
        expect(lab.session.lastPoint?.capturedAt, lab.now);
        expect(lab.session.lastPoint?.accepted, isFalse);
        expect(lab.session.lastAcceptedAt, good);

        lab.kill();
        lab.device.restartService();
        await lab.open();
        await lab.settle();
        expect(
          lab.session.lastAcceptedAt,
          good,
          reason: 'known again after the app was closed',
        );

        await lab.tracking.pauseCurrentTrack();
        await lab.tracking.completeCurrentTrack();
        await lab.settle();
        expect(lab.session.lastAcceptedAt, isNull);
        await startRoute(lab);
        expect(
          lab.session.lastAcceptedAt,
          isNull,
          reason: 'the next route has none of its own yet',
        );
      });
    });

    test('of another account is not shown', () async {
      await PhoneLab.run((lab) async {
        await lab.open();
        await startRoute(lab);
        lab.recordFix();
        await lab.settle();
        await lab.tracking.switchOwner(
          _second,
          policy: OwnerSwitchPolicy.pauseAndPreserveCurrent,
        );
        expect(lab.session.lastAcceptedAt, isNull);
        await startRoute(lab, owner: _second);
        expect(lab.session.lastAcceptedAt, isNull);
      });
    });
  });

  group('two accounts', () {
    test('the second sees and can do what is its own', () async {
      await PhoneLab.run((lab) async {
        await lab.open();
        final first = await startRoute(lab);
        lab.recordFix();
        await lab.settle();
        await lab.tracking.switchOwner(
          _second,
          policy: OwnerSwitchPolicy.pauseAndPreserveCurrent,
        );
        expect(lab.session.currentTrack, isNull);
        expect(lab.session.lastPoint, isNull);
        expect(lab.session.status.lifecycle, TrackerLifecycle.idle);
        expect(lab.session.status.trackId, isNull);
        expect(lab.session.allowedActions.canStartNew, isTrue);

        final second = await startRoute(lab, owner: _second);
        lab.recordFix();
        await lab.settle();
        await lab.tracking.pauseCurrentTrack();
        expect(lab.session.currentTrack?.id, second);
        expect(lab.session.allowedActions.canResume, isTrue);

        lab.kill();
        await lab.open(owner: _first);
        expect(lab.session.currentTrack?.id, first);
        expect(lab.session.allowedActions.canResume, isTrue);
        await lab.tracking.resumeCurrentTrack();
        await lab.tracking.completeCurrentTrack();
        expect(await lab.lostFixes(), isEmpty);
      });
    });

    test('the health report tells nothing about the route of the first',
        () async {
      await PhoneLab.run((lab) async {
        await lab.open();
        final first = await startRoute(lab);
        lab.recordFix();
        await lab.settle();
        Future<TrackingHealthSnapshot> report() async =>
            (await (lab.tracking as TrackingDiagnosticsController)
                    .createSupportReport())
                .health;
        void expectSilent(TrackingHealthSnapshot health) {
          expect(health.status.lifecycle, TrackerLifecycle.idle);
          expect(health.status.trackId, isNull);
          expect(health.fixState, TrackingFixState.idle);
          expect(
            <DateTime?>[
              health.lastNativeFixAt,
              health.lastJournaledAt,
              health.lastCommittedAt,
              health.lastAcceptedAt,
            ],
            everyElement(isNull),
          );
        }

        final own = await report();
        expect(own.status.trackId, first);
        expect(own.lastAcceptedAt, lab.now);

        // The first route still records when the second account signs in.
        lab.kill();
        lab.device.restartService();
        lab.recordFix();
        await lab.open(owner: _second);
        await lab.settle();
        expect(lab.session.blockerCode, 'owner_scope_conflict');
        expectSilent(await report());
        lab.recordFix();
        await lab.settle();
        expectSilent(await report());

        // Paused by a switch, it is over for the second account too.
        lab.kill();
        lab.device.restartService();
        await lab.open(owner: _first);
        lab.recordFix();
        await lab.settle();
        await report();
        await lab.tracking.switchOwner(
          _second,
          policy: OwnerSwitchPolicy.pauseAndPreserveCurrent,
        );
        final health = lab.tracking as TrackingDiagnosticsController;
        expectSilent(health.currentHealth);
        expectSilent(lab.session.health!);
        expectSilent(await report());

        // Its own route says nothing about the one before it either.
        final second = await startRoute(lab, owner: _second);
        final started = await report();
        expect(started.status.trackId, second);
        expect(started.lastAcceptedAt, isNull);
        expect(started.lastCommittedAt, isNull);
      });
    });

    test('ending the route of the first shows nothing of it', () async {
      await PhoneLab.run((lab) async {
        await lab.open();
        final first = await startRoute(lab);
        lab.recordFix();
        await lab.settle();
        lab.kill();
        lab.device.restartService();
        for (var index = 0; index < 30; index += 1) {
          lab.recordFix();
        }
        await lab.open(owner: _second);
        final sessions = <TrackingSessionSnapshot>[];
        final subscription = lab.tracking.sessionStream.listen(sessions.add);
        await lab.settle();
        await lab.tracking.resolveOwnerConflict(
          OwnerConflictResolutionRequest(
            conflictToken: lab.session.blockerRecoveryToken!,
            operationId: 'resolve',
            confirmed: true,
          ),
        );
        await lab.settle();
        final own = await startRoute(lab, owner: _second);
        final health = lab.tracking as TrackingDiagnosticsController;
        final report = (await health.createSupportReport()).health;
        expect(report.status.trackId, own);
        expect(report.lastNativeFixAt, isNull);
        expect(report.lastCommittedAt, isNull);
        expect(report.lastAcceptedAt, isNull);
        await subscription.cancel();
        for (final session in sessions) {
          expect(session.status.trackId, isNot(first));
          expect(session.currentTrack?.id, isNot(first));
          expect(session.unsavedFixCount, 0);
          if (session.currentTrack == null) {
            expect(session.isRecordingNow, isFalse);
          }
        }
      });
    });

    test('no result or error names the route of the first', () async {
      await PhoneLab.run((lab) async {
        await lab.open(owner: _second);
        final trip = await lab.tracking.startTrip(
          const TripStartRequest(routeId: 'trip'),
        );
        lab.recordFix();
        await lab.tracking.completeTrip(trip.trip.id);
        final paused = await startRoute(lab, owner: _second);
        lab.recordFix();
        await lab.tracking.pauseCurrentTrack();
        lab.kill();
        await lab.open();
        final first = await startRoute(lab);
        lab.recordFix();
        await lab.settle();
        lab.kill();
        lab.device.restartService();
        await lab.open(owner: _second);
        await lab.settle();
        final completed = await lab.tracking.completeTrip(trip.trip.id);
        expect(completed.status.trackId, isNot(first));
        await expectLater(
          lab.tracking.resumeTrack(paused),
          throwsA(
            predicate((error) => !error.toString().contains(first)),
          ),
        );
      });
    });

    test('a start cut short is not finished for someone else', () async {
      await PhoneLab.run((lab) async {
        await lab.open();
        lab.app.tracker.faults['start'] = NativeFault.killedBefore;
        final killed = lab.killed;
        unawaited(
          lab.tracking.startTrip(const TripStartRequest(routeId: 'first')),
        );
        await killed;

        await lab.open(owner: _second);
        expect(lab.device.capturing, isFalse);
        expect(lab.session.currentTrack, isNull);
        final second = await startRoute(lab, owner: _second);
        lab.recordFix();
        await lab.tracking.completeCurrentTrack();
        final rows = await lab.query(
          'SELECT DISTINCT track_id FROM track_points',
        );
        expect(rows.map((row) => row['track_id']), <String>[second]);
      });
    });

    test('late fixes go to the route they were recorded for', () async {
      await PhoneLab.run((lab) async {
        await lab.open();
        final first = await startRoute(lab);
        lab.recordFix();
        await lab.settle();
        lab.kill();
        // The phone recorded on, then stopped, before the second user opens.
        lab.device.restartService();
        for (var index = 0; index < 30; index += 1) {
          lab.recordFix();
        }
        lab.device.interrupt();

        final sessions = <TrackingSessionSnapshot>[];
        await lab.open(owner: _second);
        final subscription = lab.tracking.sessionStream.listen(sessions.add);
        await lab.settle();
        await subscription.cancel();
        expect(sessions.map((item) => item.currentTrack), everyElement(isNull));
        expect(sessions.map((item) => item.lastPoint), everyElement(isNull));
        expect(lab.device.journal, isEmpty);
        expect(await lab.lostFixes(), isEmpty);
        expect((await route(lab, first)).status, TrackStatus.interrupted);
        await startRoute(lab, owner: _second);
        expect(lab.session.isRecordingNow, isTrue);
      });
    });
  });

  group('days of a Trip', () {
    for (final state in <String>['paused', 'interrupted']) {
      test('a day that is $state can be ended', () async {
        await PhoneLab.run((lab) async {
          await lab.open();
          final started = await lab.tracking.startTrip(
            const TripStartRequest(routeId: 'trip', dayLabel: 'Day 1'),
          );
          lab.recordFix();
          await lab.settle();
          if (state == 'paused') {
            await lab.tracking.pauseCurrentTrack();
          } else {
            lab.device.interrupt();
            await lab.settle();
          }
          final ended = await lab.tracking.endCurrentDay();
          expect(ended.trip.status, TripStatus.suspended);
          expect(ended.leg.trackId, started.leg.trackId);
          expect(lab.session.status.lifecycle, TrackerLifecycle.idle);

          final next = await lab.tracking.continueTrip(started.trip.id);
          expect(next.leg.legNumber, 2);
          expect(lab.session.isRecordingNow, isTrue);
          await lab.tracking.completeTrip(started.trip.id);
          expect(await lab.lostFixes(), isEmpty);
        });
      });
    }

    test('a start that failed can be tried again with its operation', () async {
      await PhoneLab.run((lab) async {
        await lab.open();
        const request = TripStartRequest(routeId: 'trip', operationId: 'op-1');
        lab.app.tracker.faults['start'] = NativeFault.refused;
        await expectLater(
          lab.tracking.startTrip(request),
          throwsA(isA<TrackingNativeException>()),
        );
        final started = await lab.tracking.startTrip(request);
        expect(lab.session.isRecordingNow, isTrue);
        expect(lab.session.currentTrack?.id, started.leg.trackId);
        expect(
          (await lab.tracking.startTrip(request)).leg.trackId,
          started.leg.trackId,
        );
        expect(await lab.query('SELECT id FROM tracks'), hasLength(1));
      });
    });

    test('a day already ended is not ended again', () async {
      await PhoneLab.run((lab) async {
        await lab.open();
        final started = await lab.tracking.startTrip(
          const TripStartRequest(routeId: 'trip'),
        );
        lab.recordFix();
        await lab.tracking.endCurrentDay(operationId: 'end-1');
        await lab.tracking.continueTrip(started.trip.id);
        final replayed = await lab.tracking.endCurrentDay(operationId: 'end-1');
        expect(replayed.leg.trackId, started.leg.trackId);
        expect(lab.session.isRecordingNow, isTrue);
        // The phone's service records a moment after it answered.
        await lab.settle();
        expect(lab.device.capturing, isTrue);
      });
    });

    test('buttons tapped twice do their work once', () async {
      await PhoneLab.run((lab) async {
        await lab.open();
        final started = await lab.tracking.startTrip(
          const TripStartRequest(routeId: 'trip'),
        );
        final tripId = started.trip.id;
        lab.recordFix();
        await Future.wait(<Future<Object?>>[
          lab.tracking.endCurrentDay(),
          lab.tracking.endCurrentDay(),
        ]);
        final ended = (await lab.tracking.getTrip(tripId))!;
        expect(ended.status, TripStatus.suspended);
        lab.now = lab.now.add(const Duration(minutes: 1));
        final results = await Future.wait(<Future<TripLifecycleResult>>[
          lab.tracking.completeTrip(tripId),
          lab.tracking.completeTrip(tripId),
          lab.tracking.completeTrip(tripId),
        ]);
        expect(
          results.map((result) => result.trip.status),
          everyElement(TripStatus.completed),
        );
        final completed = (await lab.tracking.getTrip(tripId))!;
        expect(completed.lifecycleRevision, ended.lifecycleRevision + 1);
        expect(
          await lab.query('SELECT 1 FROM trip_upload_outbox'),
          hasLength(1),
        );
      });
    });

    test('a Trip between two days completes while another route records',
        () async {
      await PhoneLab.run((lab) async {
        await lab.open();
        final started = await lab.tracking.startTrip(
          const TripStartRequest(routeId: 'trip'),
        );
        lab.recordFix();
        await lab.tracking.endCurrentDay();
        final other = await startRoute(lab);
        final completed = await lab.tracking.completeTrip(started.trip.id);
        expect(completed.trip.status, TripStatus.completed);
        expect(lab.device.trackId, other);
        expect(lab.session.currentTrack?.id, other);
        expect(lab.session.isRecordingNow, isTrue);
        await lab.settle();
        expect(lab.device.capturing, isTrue);
      });
    });

    test('continuing again with the same operation starts no day twice',
        () async {
      await PhoneLab.run((lab) async {
        await lab.open();
        final started = await lab.tracking.startTrip(
          const TripStartRequest(routeId: 'trip'),
        );
        lab.recordFix();
        await lab.tracking.endCurrentDay();
        final second = await lab.tracking
            .continueTrip(started.trip.id, operationId: 'day-2');
        lab.recordFix();
        await lab.tracking.endCurrentDay();
        final again = await lab.tracking
            .continueTrip(started.trip.id, operationId: 'day-2');
        expect(again.leg.trackId, second.leg.trackId);
        expect(again.trip.legCount, 2);
        expect(lab.session.status.lifecycle, TrackerLifecycle.idle);
        expect(lab.device.capturing, isFalse);
      });
    });

    test('a Trip is deleted although the phone does not answer', () async {
      await PhoneLab.run((lab) async {
        await lab.open();
        final started = await lab.tracking.startTrip(
          const TripStartRequest(routeId: 'trip'),
        );
        lab.recordFix();
        await lab.settle();
        await lab.tracking.completeTrip(started.trip.id);
        lab.app.tracker.faults['clear'] = NativeFault.unanswered;
        await lab.tracking.deleteTrip(started.trip.id);
        expect(await lab.tracking.getTrip(started.trip.id), isNull);
        expect(await lab.query('SELECT 1 FROM track_points'), isEmpty);
      });
    });
  });

  group('keeping only the latest route', () {
    const configuration = TrackingConfiguration(
      recordRetentionPolicy: TrackRecordRetentionPolicy.keepLatestOnly,
    );

    Future<List<Object?>> routes(PhoneLab lab) async => <Object?>[
          for (final row in await lab.query('SELECT id FROM tracks')) row['id'],
        ];

    test('deletes the old one only once the new one records', () async {
      await PhoneLab.run((lab) async {
        await lab.open(configuration: configuration);
        final old = await startRoute(lab);
        lab.recordFix();
        await lab.tracking.completeCurrentTrack();
        lab.app.tracker.faults['start'] = NativeFault.refused;
        await expectLater(startRoute(lab), throwsA(anything));
        expect(await routes(lab), contains(old));
        await lab.tracking.resumeCurrentTrack();
        await lab.tracking.completeCurrentTrack();
        final next = await startRoute(lab);
        expect(await routes(lab), <Object?>[next]);
      });
    });

    test('a failed cleanup does not keep the new one from recording', () async {
      await PhoneLab.run((lab) async {
        await lab.open(configuration: configuration);
        await startRoute(lab);
        await lab.tracking.completeCurrentTrack();
        lab.app.database.faultFor = (write) =>
            write.startsWith('DELETE FROM') ? DatabaseFault.refused : null;
        final next = await startRoute(lab);
        lab.app.database.faultFor = null;
        expect(lab.session.isRecordingNow, isTrue);
        expect(lab.device.trackId, next);
      });
    });
  });

  group('a route ends when it was ended, not when the app opens again', () {
    test('Stop in the notification of a closed app', () async {
      await PhoneLab.run((lab) async {
        await lab.open();
        final trackId = await startRoute(lab);
        lab.recordFix();
        await lab.settle();
        lab.kill();
        lab.device.restartService();
        lab.recordFix();
        lab.recordFix();
        final tapped = lab.now = lab.now.add(const Duration(seconds: 40));
        lab.device.tapNotification(NativeUserActionType.stop, at: tapped);

        lab.now = lab.now.add(const Duration(hours: 16));
        await lab.open();
        final ended = await route(lab, trackId);
        expect(ended.status, TrackStatus.completed);
        expect(ended.endedAt, tapped);
        final summary = await (lab.tracking as TrackingSummaryController)
            .routeSummary(trackId);
        expect(summary.endedAt, tapped);
        // Five seconds to the first fix, and five after the restart.
        expect(summary.recording, const Duration(seconds: 10));
        expect(summary.moving, summary.recording);
        expect(await lab.lostFixes(), isEmpty);
      });
    });

    test('Pause in the notification of a closed app', () async {
      await PhoneLab.run((lab) async {
        await lab.open();
        final trackId = await startRoute(lab);
        lab.recordFix();
        await lab.settle();
        lab.kill();
        lab.device.restartService();
        lab.recordFix();
        final tapped = lab.now = lab.now.add(const Duration(seconds: 40));
        lab.device.tapNotification(NativeUserActionType.pause, at: tapped);

        lab.now = lab.now.add(const Duration(hours: 16));
        await lab.open();
        final paused = await route(lab, trackId);
        expect(paused.status, TrackStatus.paused);
        expect(paused.pausedAt, tapped);
        final bundle = await lab.tracking.loadTrackBundle(trackId);
        expect(bundle.segments.last.segment.endedAt, tapped);
      });
    });

    test('Stop in the notification on a day of a Trip', () async {
      await PhoneLab.run((lab) async {
        await lab.open();
        final started = await lab.tracking.startTrip(
          const TripStartRequest(routeId: 'trip'),
        );
        lab.recordFix();
        await lab.settle();
        lab.kill();
        lab.device.restartService();
        lab.recordFix();
        final tapped = lab.now = lab.now.add(const Duration(seconds: 40));
        lab.device.tapNotification(NativeUserActionType.stop, at: tapped);

        lab.now = lab.now.add(const Duration(hours: 16));
        await lab.open();
        final day = await route(lab, started.leg.trackId);
        expect(day.status, TrackStatus.completed);
        expect(day.endedAt, tapped);
        final trip = await lab.tracking.getTrip(started.trip.id);
        expect(trip?.status, TripStatus.suspended);
        expect(trip?.suspendedAt, tapped);
      });
    });

    test('a completion cut off by the end of the app', () async {
      await PhoneLab.run((lab) async {
        await lab.open();
        final trackId = await startRoute(lab);
        lab.recordFix();
        await lab.settle();
        final asked = lab.now = lab.now.add(const Duration(seconds: 20));
        lab.app.tracker.faults['stop'] = NativeFault.killedAfterwards;
        unawaited(lab.tracking.completeCurrentTrack());
        await lab.killed;

        lab.now = lab.now.add(const Duration(hours: 16));
        await lab.open();
        final ended = await route(lab, trackId);
        expect(ended.status, TrackStatus.completed);
        expect(ended.endedAt, asked);
        expect(await lab.lostFixes(), isEmpty);
      });
    });

    test('the end of a day cut off by the end of the app', () async {
      await PhoneLab.run((lab) async {
        await lab.open();
        final started = await lab.tracking.startTrip(
          const TripStartRequest(routeId: 'trip'),
        );
        lab.recordFix();
        await lab.settle();
        final asked = lab.now = lab.now.add(const Duration(seconds: 20));
        lab.app.tracker.faults['stop'] = NativeFault.killedAfterwards;
        unawaited(lab.tracking.endCurrentDay());
        await lab.killed;

        lab.now = lab.now.add(const Duration(hours: 16));
        await lab.open();
        final day = await route(lab, started.leg.trackId);
        expect(day.status, TrackStatus.completed);
        expect(day.endedAt, asked);
      });
    });

    test('a phone clock that ran ahead ends nothing in the future', () async {
      await PhoneLab.run((lab) async {
        await lab.open();
        final trackId = await startRoute(lab);
        lab.recordFix();
        await lab.settle();
        lab.kill();
        lab.device.restartService();
        lab.recordFix();
        lab.device.tapNotification(
          NativeUserActionType.stop,
          at: lab.now.add(const Duration(days: 1)),
        );
        final opened = lab.now = lab.now.add(const Duration(minutes: 1));
        await lab.open();
        expect((await route(lab, trackId)).endedAt, opened);
      });
    });
  });

  test('erasing a route leaves nothing of it and the recording alone',
      () async {
    await PhoneLab.run((lab) async {
      await lab.open();
      final erased = await startRoute(lab);
      lab.recordFix();
      lab.recordFix();
      await lab.tracking.completeCurrentTrack();
      final recording = await startRoute(lab);
      lab.recordFix();
      await lab.settle();

      final report = await (lab.tracking as TrackingPrivacyController)
          .eraseTrackEverywhere(
        EraseTrackRequest(trackId: erased, confirmed: true),
      );
      expect(report.status, 'completed');
      expect(lab.session.isRecordingNow, isTrue);
      expect(lab.session.currentTrack?.id, recording);
      expect(await lab.placesOf(erased), isEmpty);

      lab.recordFix();
      await lab.settle();
      final points = await lab.query('SELECT track_id FROM track_points');
      expect(points.map((row) => row['track_id']), <String>[
        recording,
        recording,
      ]);
      expect(await lab.query('SELECT id FROM track_segments'), hasLength(1));
      await lab.tracking.completeCurrentTrack();
      expect((await route(lab, recording)).status, TrackStatus.completed);
    });
  });

  test('a settings page the phone does not have leads to the page of the app',
      () async {
    await PhoneLab.run((lab) async {
      await lab.open();
      const location = TrackingSettingsDestination.locationServices;
      const application = TrackingSettingsDestination.application;
      Future<TrackingSettingsResult> open() =>
          lab.tracking.openSettings(location);

      expect((await open()).destination, location);
      expect(lab.app.tracker.calls.last, 'openSettings');

      lab.app.tracker.missingSettings = <TrackingSettingsDestination>{location};
      final result = await open();
      expect(result.destination, application);
      expect(result.opened, isTrue);
      expect(lab.app.tracker.calls.last, 'openAppSettings');
    });
  });

  test('lists hear about every lifecycle command', () async {
    await PhoneLab.run((lab) async {
      await lab.open();
      final events = <TrackHistoryEvent>[];
      final subscription = lab.tracking.trackHistoryEvents.listen(events.add);
      final trackId = await lab.tracking.startTrack(
        userId: _first.userId,
        organizationId: _first.organizationId,
      );
      Future<int> heard() async {
        await lab.settle();
        final count = events.where((event) => event.trackId == trackId).length;
        events.clear();
        return count;
      }

      expect(await heard(), greaterThan(0));
      await lab.tracking.pauseTrack();
      expect(await heard(), greaterThan(0));
      await lab.tracking.resumeTrack(trackId);
      expect(await heard(), greaterThan(0));
      await lab.tracking.completeTrack();
      expect(await heard(), greaterThan(0));
      await subscription.cancel();
    });
  });
}
