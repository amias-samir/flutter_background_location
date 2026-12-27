import 'package:flutter/widgets.dart';
import 'package:flutter_background_location_tracker/flutter_background_location_tracker.dart';
import 'package:flutter_background_location_tracker/src/application/upload_cadence.dart';
import 'package:flutter_test/flutter_test.dart';

import 'native_session_fake.dart';
import 'phone_lab.dart';

/// While a route records, Android may let the phone sleep between two fixes.
/// The app's timers stand still then.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  void show(AppLifecycleState state) =>
      TestWidgetsFlutterBinding.instance.handleAppLifecycleStateChanged(state);

  void hide() {
    for (final state in <AppLifecycleState>[
      AppLifecycleState.inactive,
      AppLifecycleState.hidden,
      AppLifecycleState.paused,
    ]) {
      show(state);
    }
  }

  void bringBack() {
    for (final state in <AppLifecycleState>[
      AppLifecycleState.hidden,
      AppLifecycleState.inactive,
      AppLifecycleState.resumed,
    ]) {
      show(state);
    }
  }

  tearDown(bringBack);

  Future<void> startRoute(PhoneLab lab) => lab.tracking.startNewTrack(
        const TrackStartRequest(owner: PhoneLab.firstOwner, routeId: 'route'),
      );

  test("a silent GPS is noticed at the phone's next check", () async {
    await PhoneLab.run((lab) async {
      await lab.open();
      await startRoute(lab);
      lab.recordFix();
      await lab.settle();

      await lab.sleep(const Duration(minutes: 5));
      expect(lab.session.fixState, isNot(TrackingFixState.stale));
      lab.app.tracker.emitStatus();
      await lab.settle();
      expect(lab.session.fixState, TrackingFixState.stale);
    });
  });

  test('a stop says nothing for hours and no alarm is raised', () async {
    await PhoneLab.run((lab) async {
      await lab.open();
      await startRoute(lab);
      lab.recordFix();
      lab.device.profile = SamplingProfile.stationary;
      lab.app.tracker.emitStatus();
      await lab.settle();
      for (var check = 0; check < 8; check += 1) {
        await lab.sleep(const Duration(minutes: 15));
        lab.app.tracker.emitStatus();
        await lab.settle();
      }
      expect(lab.session.fixState, isNot(TrackingFixState.stale));
      expect(lab.session.isRecordingNow, isTrue);
    });
  });

  test('uploads go every five minutes and hold the phone awake', () async {
    await PhoneLab.run((lab) async {
      final heldDuringUpload = <int>[];
      late final LabApp app;
      final uploader = LabUploader(
        onUpload: () => heldDuringUpload.add(app.tracker.processorHolds.length),
      );
      app = await lab.open(uploader: uploader);
      await startRoute(lab);
      hide();
      // 21 minutes; the phone delivers every 30 seconds.
      final sentAt = <DateTime>[];
      for (var batch = 0; batch < 42; batch += 1) {
        await lab.sleep(const Duration(seconds: 5));
        for (var index = 0; index < 5; index += 1) {
          lab.recordFix();
        }
        final before = uploader.batches.length;
        await lab.settle();
        if (uploader.batches.length > before) sentAt.add(lab.now);
      }
      expect(sentAt, hasLength(4));
      for (var index = 1; index < sentAt.length; index += 1) {
        expect(
          sentAt[index].difference(sentAt[index - 1]),
          UploadCadence.hiddenInterval,
        );
      }
      expect(heldDuringUpload, everyElement(1));
      expect(app.tracker.processorHolds, isEmpty);

      // In sight again, what waited goes at once.
      final sent = uploader.batches.length;
      bringBack();
      await lab.settle();
      expect(uploader.batches.length, greaterThan(sent));
      final points = <int>{
        for (final batch in uploader.batches)
          for (final point in batch.points) point.sequence,
      };
      final track = await app.repository.findActiveTrack();
      expect(points, hasLength(track!.acceptedPointCount));
    });
  });

  test('what waits when a stop begins is sent before the phone sleeps',
      () async {
    await PhoneLab.run((lab) async {
      final uploader = LabUploader();
      final app = await lab.open(uploader: uploader);
      await startRoute(lab);
      hide();
      // The first upload, and the look for leftovers after opening.
      for (var minute = 0; minute < 6; minute += 1) {
        lab.recordFix();
        await lab.sleep(const Duration(minutes: 1));
        app.tracker.emitStatus();
        await lab.settle();
      }
      final before = uploader.batches.length;
      for (var index = 0; index < 10; index += 1) {
        lab.recordFix();
      }
      await lab.settle();
      expect(uploader.batches, hasLength(before));
      lab.recordFix();
      lab.device.profile = SamplingProfile.stationary;
      app.tracker.emitStatus();
      await lab.settle();
      final track = await app.repository.findActiveTrack();
      expect(
        <int>[
          for (final batch in uploader.batches)
            for (final point in batch.points) point.sequence,
        ],
        hasLength(track!.acceptedPointCount),
      );

      // Once, not with every report of the same stop.
      final sent = uploader.batches.length;
      app.tracker.emitStatus();
      await lab.settle();
      expect(uploader.batches, hasLength(sent));
      expect(app.tracker.processorHolds, isEmpty);
    });
  });

  test('an upload that hangs ends after its lease, also if the phone slept',
      () async {
    await PhoneLab.run((lab) async {
      final uploader = LabUploader()..hangs = true;
      final app = await lab.open(uploader: uploader);
      await startRoute(lab);
      for (var index = 0; index < 30; index += 1) {
        lab.recordFix();
      }
      await lab.settle();
      expect(uploader.batches, hasLength(1));

      uploader.hangs = false;
      await lab.sleep(const Duration(minutes: 3));
      app.tracker.emitStatus();
      await lab.settle();
      expect(app.tracker.processorHolds, isEmpty);
      // Its next try is due within seconds.
      await lab.sleep(const Duration(seconds: 30));
      app.tracker.emitStatus();
      await lab.settle();
      expect(uploader.batches.length, greaterThan(1));
      expect(
        uploader.batches[1].idempotencyKey,
        uploader.batches.first.idempotencyKey,
      );
    });
  });

  test('the phone stays awake from one batch to the next', () async {
    await PhoneLab.run((lab) async {
      late final LabApp app;
      final uploader = LabUploader();
      app = await lab.open(uploader: uploader);
      await startRoute(lab);
      hide();
      for (var index = 0; index < 120; index += 1) {
        lab.recordFix();
      }
      await lab.settle();
      app.tracker.calls.clear();
      bringBack();
      await lab.settle();
      expect(uploader.batches.length, greaterThan(2));
      var held = 0;
      final calls = app.tracker.calls
          .where((call) => call.endsWith('Processor'))
          .toList();
      for (final (index, call) in calls.indexed) {
        held += call == 'holdProcessor' ? 1 : -1;
        if (index < calls.length - 1) expect(held, greaterThan(0));
      }
      expect(held, 0);
    });
  });

  test('an upload goes on when the phone cannot be held', () async {
    await PhoneLab.run((lab) async {
      final uploader = LabUploader();
      final app = await lab.open(uploader: uploader);
      app.tracker.faultFor =
          (call) => call == 'holdProcessor' ? NativeFault.refused : null;
      await startRoute(lab);
      for (var index = 0; index < 30; index += 1) {
        lab.recordFix();
      }
      await lab.settle();
      expect(uploader.batches, isNotEmpty);
      expect(app.tracker.calls, contains('holdProcessor'));
    });
  });

  test('without a recording nothing is held', () async {
    await PhoneLab.run((lab) async {
      final uploader = LabUploader();
      final app = await lab.open(uploader: uploader);
      await startRoute(lab);
      lab.recordFix();
      await lab.settle();
      await lab.tracking.completeCurrentTrack();
      await lab.settle();
      expect(uploader.completed, hasLength(1));
      expect(app.tracker.processorHolds, isEmpty);
    });
  });
}
