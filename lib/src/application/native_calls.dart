import 'dart:async';

import 'package:flutter/foundation.dart';

import '../domain/tracking_error.dart';

/// Replaces every time limit of a call to the phone, for tests of a phone
/// that never answers.
@visibleForTesting
Duration? nativeCallLimit;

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
