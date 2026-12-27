import 'package:flutter/services.dart' show PlatformException;
import 'package:sqflite/sqflite.dart' show DatabaseException;

import '../domain/tracking_error.dart';

/// What may be stored, shown in a status or put in a report about [error]:
/// its type and, when it has one, its stable code.
///
/// The message is never kept. A database error quotes the values it failed
/// on, and a host's uploader may name an account or its server.
String redactedError(Object error) {
  final code = switch (error) {
    TrackingException(:final code) => code,
    PlatformException(:final code) => code,
    DatabaseException() => 'sqlite_${error.getResultCode() ?? 'unknown'}',
    _ => null,
  };
  final type = error.runtimeType.toString();
  return code == null || !_stableCode.hasMatch(code) ? type : '$type($code)';
}

/// Codes are short snake_case names; anything else may be a message.
final _stableCode = RegExp(r'^[a-z][a-z0-9_]{0,63}$');
