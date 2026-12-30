import 'dart:async';

import 'package:flutter/foundation.dart';

import '../domain/tracking_error.dart';

/// Replaces every time limit of a call to the phone, for tests of a phone
/// that never answers.
@visibleForTesting
Duration? nativeCallLimit;

/// Replaces the pause between two looks at a phone that is stopping, for
/// tests of a phone that takes its time.
@visibleForTesting
Duration? nativeStopLook;

/// Pause between two looks at a phone that was told to pause or stop. Android
/// goes on recording for up to 4 seconds while it fetches its last fixes and
/// steps.
const _stopLook = Duration(milliseconds: 50);

/// How often the app looks before it gives up: 5 seconds.
const nativeStopLooks = 100;

/// Longest time the app looks at a phone that is stopping. Its answers come
/// at once as a rule; a phone that takes seconds over each would otherwise be
/// watched for a quarter of an hour.
const nativeStopWatchLimit = Duration(seconds: 15);

/// Whether the app looks once more at a phone that is stopping, after [look]
/// looks in the time [watched].
bool looksAgainAtStop(int look, Duration watched) =>
    look < nativeStopLooks && watched < nativeStopWatchLimit;

/// Waits until the next look at a phone that is stopping.
Future<void> untilNextStopLook() =>
    Future<void>.delayed(nativeStopLook ?? _stopLook);

/// Longest wait for the answer to a question.
const _questionLimit = Duration(seconds: 10);

/// Longest wait for a lifecycle command. Android answers a start once its
/// service runs in the foreground, for which it allows itself 10 seconds.
const _commandLimit = Duration(seconds: 20);

/// Asks the phone something and gives up when it never answers. A platform
/// call without an answer would otherwise block every later command, Stop
/// included.
Future<T> askPhone<T>(Future<T> Function() question) =>
    _within(question, nativeCallLimit ?? _questionLimit);

/// Gives the phone a lifecycle command. After `native_call_timeout` it may
/// still carry the command out, so the caller asks what it does now.
Future<T> tellPhone<T>(Future<T> Function() command) =>
    _within(command, nativeCallLimit ?? _commandLimit);

Future<T> _within<T>(Future<T> Function() call, Duration limit) =>
    call().timeout(
      limit,
      onTimeout: () => throw const TrackingNativeException(
        code: 'native_call_timeout',
        message: 'The phone did not answer in time.',
      ),
    );
