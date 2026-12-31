import 'dart:io';

import 'package:sqflite/sqflite.dart';

import '../domain/route_storage.dart';
import '../domain/tracking_start.dart';
import '../domain/trip.dart';
import 'damaged_route_restore.dart';

/// SQL behind `RouteStorageRepository`: what routes take up, and deleting
/// them without a trace. Internal.
abstract final class RouteStorageStore {
  static const String _exportFiles = 'export_files';
  static const String _notes = 'storage_notes';

  /// Whose routes must not come back out of a damaged file nobody could read
  /// when they were erased. Goes with that file, which names them too.
  static const String _erasedOwners = 'erased_owners';

  /// Erased routes may still lie in the damaged copy and the log.
  static const String _tracesLeft = 'traces_left';

  /// Rows were deleted before the file was set to overwrite them.
  static const String _oldContent = 'old_content';

  static Future<void> ensureSchema(DatabaseExecutor database) async {
    await database.execute('''
      CREATE TABLE IF NOT EXISTS $_exportFiles (
        path TEXT PRIMARY KEY,
        user_id TEXT NOT NULL,
        organization_id TEXT NOT NULL,
        created_at TEXT NOT NULL
      )
    ''');
    await database.execute(
      'CREATE TABLE IF NOT EXISTS $_notes (name TEXT PRIMARY KEY)',
    );
    await database.execute('''
      CREATE TABLE IF NOT EXISTS $_erasedOwners (
        user_id TEXT NOT NULL,
        organization_id TEXT NOT NULL,
        PRIMARY KEY (user_id, organization_id)
      )
    ''');
  }

  static Future<void> noteErased(
    DatabaseExecutor database,
    TrackingOwner owner,
  ) =>
      database.insert(
        _erasedOwners,
        <String, Object?>{
          'user_id': owner.userId,
          'organization_id': owner.organizationId,
        },
        conflictAlgorithm: ConflictAlgorithm.ignore,
      );

  /// As `(user_id, organization_id)`.
  static Future<Set<(Object?, Object?)>> erasedOwners(
    DatabaseExecutor database,
  ) async =>
      <(Object?, Object?)>{
        for (final row in await database.query(_erasedOwners))
          (row['user_id'], row['organization_id']),
      };

  /// Marks a database from before schema 21, whose free pages may hold what
  /// was deleted from it.
  static Future<void> noteOldContent(DatabaseExecutor database) =>
      _note(database, _oldContent);

  static Future<void> noteTraces(DatabaseExecutor database) =>
      _note(database, _tracesLeft);

  static Future<void> _note(DatabaseExecutor database, String name) =>
      database.insert(
        _notes,
        <String, Object?>{'name': name},
        conflictAlgorithm: ConflictAlgorithm.ignore,
      );

  static Future<bool> _has(DatabaseExecutor database, String name) async =>
      (await database.query(
        _notes,
        where: 'name = ?',
        whereArgs: <Object?>[name],
      ))
          .isNotEmpty;

  static Future<bool> hasTraces(DatabaseExecutor database) =>
      _has(database, _tracesLeft);

  static Future<void> _done(DatabaseExecutor database, String name) =>
      database.delete(
        _notes,
        where: 'name = ?',
        whereArgs: <Object?>[name],
      );

  /// Overwrites what earlier deletions left in the database at [path], and
  /// deletes the damaged copy. Whoever calls it has taken everything out of
  /// that copy.
  static Future<void> removeTraces(Database database, String path) async {
    await deleteDamagedCopies(path);
    await database.delete(_erasedOwners);
    if (await _has(database, _oldContent)) {
      // Writes the file anew, without its free pages. Outside a transaction,
      // because SQLite allows it nowhere else.
      await database.execute('VACUUM');
      await _done(database, _oldContent);
    }
    // The log still has the pages as they were before.
    final answer = await database.rawQuery('PRAGMA wal_checkpoint(TRUNCATE)');
    if (answer.firstOrNull?.values.first == 1) {
      throw StateError('The log of the route database is in use.');
    }
    final log = File('$path-wal');
    if (await log.exists() && await log.length() > 0) {
      // SQLite before 3.8.8, on Android 5 and 6, doesn't know TRUNCATE and
      // leaves the log. Turning it off deletes it.
      await database.rawQuery('PRAGMA journal_mode = DELETE');
      await database.rawQuery('PRAGMA journal_mode = WAL');
      if (await log.exists() && await log.length() > 0) {
        throw StateError('The log of the route database is in use.');
      }
    }
    await _done(database, _tracesLeft);
  }

  static List<String> _filesOf(String path) => <String>[
        for (final suffix in const <String>['', '-wal', '-shm', '-journal'])
          '$path$suffix',
      ];

  static Future<void> deleteDamagedCopies(String path) async {
    await _delete('$path${DamagedRouteRestore.damagedSuffix}');
    await deleteOlderCopies(path);
  }

  static Future<void> deleteOlderCopies(String path) async {
    for (final number in DamagedRouteRestore.olderCopies(path)) {
      await _delete(DamagedRouteRestore.olderCopy(path, number));
    }
  }

  static Future<int> damagedBytes(String path) async {
    var bytes = await bytesOf('$path${DamagedRouteRestore.damagedSuffix}');
    for (final number in DamagedRouteRestore.olderCopies(path)) {
      bytes += await bytesOf(DamagedRouteRestore.olderCopy(path, number));
    }
    return bytes;
  }

  static Future<void> _delete(String path) async {
    // On iOS a note beside the copy says when it was made, and on both
    // systems another one that it has not been read.
    for (final name in <String>[
      ..._filesOf(path),
      '$path.set-aside',
      '$path${DamagedRouteRestore.unreadSuffix}',
    ]) {
      final file = File(name);
      if (await file.exists()) await file.delete();
    }
  }

  static Future<int> bytesOf(String path) async {
    var bytes = 0;
    for (final name in _filesOf(path)) {
      final stat = await FileStat.stat(name);
      if (stat.type == FileSystemEntityType.file) bytes += stat.size;
    }
    return bytes;
  }

  static Future<List<RouteCleanupItem>> cleanupItems(
    DatabaseExecutor database,
    TrackingOwner owner, {
    required Set<String> notUploaded,
    DateTime? before,
  }) async {
    final trackIds = <String, List<String>>{};
    for (final leg in await database.rawQuery(
      '''
      SELECT leg.trip_id, leg.track_id FROM trip_legs AS leg
      JOIN trips AS trip ON trip.id = leg.trip_id
      WHERE trip.user_id = ? AND trip.organization_id = ?
      ORDER BY leg.trip_id, leg.leg_number
      ''',
      <Object?>[owner.userId, owner.organizationId],
    )) {
      (trackIds[leg['trip_id']! as String] ??= <String>[])
          .add(leg['track_id']! as String);
    }
    final rows = await database.rawQuery(
      '''
      SELECT trip.*,
        EXISTS (
          SELECT 1 FROM trip_legs AS leg
          JOIN managed_exports AS export ON export.track_id = leg.track_id
          WHERE leg.trip_id = trip.id AND export.state = 'committed'
        ) AS has_exports,
        EXISTS (
          SELECT 1 FROM trip_upload_outbox AS upload
          WHERE upload.trip_id = trip.id AND upload.state != 'acknowledged'
        ) AS completion_waits
      FROM trips AS trip
      WHERE trip.user_id = ? AND trip.organization_id = ?
      ORDER BY trip.started_at, trip.id
      ''',
      <Object?>[owner.userId, owner.organizationId],
    );
    // Every completed Trip is entered there; only some apps ever send it.
    final sendsTrips = (await database.rawQuery(
      'SELECT 1 FROM trip_upload_outbox '
      "WHERE state != 'pending' OR attempt_count > 0 LIMIT 1",
    ))
        .isNotEmpty;
    final items = <RouteCleanupItem>[];
    for (final row in rows) {
      final trip = Trip.fromDatabase(row);
      final legs = trackIds[trip.id] ?? const <String>[];
      final ended = trip.status == TripStatus.completed ||
          trip.status == TripStatus.failed;
      final until = ended ? trip.endedAt ?? trip.updatedAt : trip.startedAt;
      if (before != null && !until.isBefore(before)) continue;
      items.add(
        RouteCleanupItem(
          trip: trip,
          trackIds: legs,
          keptBecause: !ended
              ? RouteKeptReasons.notEnded
              : row['has_exports'] == 1
                  ? RouteKeptReasons.hasExports
                  : sendsTrips && row['completion_waits'] == 1 ||
                          legs.any(notUploaded.contains)
                      ? RouteKeptReasons.notUploaded
                      : null,
        ),
      );
    }
    return items;
  }

  static Future<void> rememberExportFile(
    DatabaseExecutor database,
    TrackingOwner owner,
    String path, {
    required String now,
  }) =>
      // A name that is free again belongs to whoever exported last.
      database.insert(
        _exportFiles,
        <String, Object?>{
          'path': path,
          'user_id': owner.userId,
          'organization_id': owner.organizationId,
          'created_at': now,
        },
        conflictAlgorithm: ConflictAlgorithm.replace,
      );

  static Future<void> forgetExportFile(
    DatabaseExecutor database,
    String path,
  ) =>
      database.delete(
        _exportFiles,
        where: 'path = ?',
        whereArgs: <Object?>[path],
      );

  static Future<List<String>> exportFiles(
    DatabaseExecutor database,
    TrackingOwner owner,
  ) async =>
      <String>[
        for (final row in await database.query(
          _exportFiles,
          columns: <String>['path'],
          where: 'user_id = ? AND organization_id = ?',
          whereArgs: <Object?>[owner.userId, owner.organizationId],
        ))
          row['path']! as String,
      ];

  /// The [days] since 1970 (UTC) on which [owner] has a route and nobody
  /// else has one. A route that was left open counts until its newest fix,
  /// not for every day since.
  static Future<Set<int>> daysOnlyOf(
    DatabaseExecutor database,
    TrackingOwner owner,
    Iterable<int> days,
  ) async {
    String start(int day) =>
        DateTime.fromMillisecondsSinceEpoch(day * Duration.millisecondsPerDay,
                isUtc: true)
            .toIso8601String();
    final own = <int>{};
    for (final day in days.toSet()) {
      final rows = await database.rawQuery(
        '''
        SELECT
          COUNT(*) AS routes,
          SUM(user_id = ? AND organization_id = ?) AS own
        FROM tracks
        WHERE started_at < ?
          AND COALESCE(ended_at, last_point_at, started_at) >= ?
        ''',
        <Object?>[
          owner.userId,
          owner.organizationId,
          start(day + 1),
          start(day),
        ],
      );
      final routes = (rows.single['routes'] as num?)?.toInt() ?? 0;
      if (routes > 0 && rows.single['own'] == routes) own.add(day);
    }
    return own;
  }

  static Future<int> failedUploadAttempts(
    DatabaseExecutor database,
    TrackingOwner owner,
  ) async {
    final rows = await database.rawQuery(
      '''
      SELECT MAX(upload.attempt_count) AS attempts
      FROM upload_outbox AS upload
      JOIN tracks AS track ON track.id = upload.track_id
      WHERE track.user_id = ? AND track.organization_id = ?
      ''',
      <Object?>[owner.userId, owner.organizationId],
    );
    return (rows.single['attempts'] as num?)?.toInt() ?? 0;
  }

  /// Deletes every route of [owner], one Trip per transaction so that the
  /// log stays small and an interrupted run goes on where it was. The names of
  /// export files that could not be deleted stay for the next run.
  static Future<void> eraseOwner(
    Database database,
    TrackingOwner owner,
  ) async {
    await noteTraces(database);
    final whose = <Object?>[owner.userId, owner.organizationId];
    for (final trip in await database.query(
      'trips',
      columns: <String>['id'],
      where: 'user_id = ? AND organization_id = ?',
      whereArgs: whose,
    )) {
      final tripId = trip['id'];
      await database.transaction((transaction) async {
        // Clears the cyclic reference before the routes go.
        await transaction.update(
          'trips',
          <String, Object?>{'current_leg_track_id': null},
          where: 'id = ?',
          whereArgs: <Object?>[tripId],
        );
        await transaction.rawDelete(
          'DELETE FROM tracks WHERE id IN '
          '(SELECT track_id FROM trip_legs WHERE trip_id = ?)',
          <Object?>[tripId],
        );
        await transaction.delete(
          'trips',
          where: 'id = ?',
          whereArgs: <Object?>[tripId],
        );
      });
    }
    await database.transaction((transaction) async {
      await transaction.delete(
        'tracks',
        where: 'user_id = ? AND organization_id = ?',
        whereArgs: whose,
      );
      await forgetLostOperations(transaction);
    });
  }

  /// Deletes what was noted about routes that are gone.
  static Future<void> forgetLostOperations(DatabaseExecutor database) =>
      database.rawDelete(
        'DELETE FROM track_privacy_operations WHERE track_id IS NOT NULL '
        'AND track_id NOT IN (SELECT id FROM tracks)',
      );

  /// Removes the free text older versions stored about errors, which can
  /// name an account, a server or a position, from a database before schema
  /// 21. Newer versions store a type and a code.
  static Future<void> clearOldErrorTexts(DatabaseExecutor database) async {
    // Early versions lack some of the tables and columns.
    Future<bool> has(String table, List<String> columns) async => <Object?>{
          for (final row
              in await database.rawQuery('PRAGMA table_info($table)'))
            row['name'],
        }.containsAll(columns);
    if (await has('upload_outbox', const <String>['attempt_count']) &&
        await has('track_points', const <String>['last_sync_error'])) {
      // Only an upload that has not succeeded yet has points with a text.
      await database.rawUpdate('''
        UPDATE track_points SET last_sync_error = NULL
        WHERE accepted = 1 AND sync_state = 'pending'
          AND last_sync_error IS NOT NULL
          AND track_id IN (
            SELECT track_id FROM upload_outbox WHERE attempt_count > 0
          )
      ''');
    }
    for (final table in const <String>['upload_outbox', 'trip_upload_outbox']) {
      if (!await has(table, const <String>['last_error'])) continue;
      await database.rawUpdate(
        'UPDATE $table SET last_error = NULL WHERE last_error IS NOT NULL',
      );
    }
    if (await has('tracking_health_events', const <String>['details_json'])) {
      await database.rawUpdate('''
        UPDATE tracking_health_events SET details_json = NULL
        WHERE details_json LIKE '%"error":%'
           OR details_json LIKE '%"message":%'
      ''');
    }
  }
}
