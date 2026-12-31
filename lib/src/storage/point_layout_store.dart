import 'dart:collection';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:sqflite/sqflite.dart';

import '../domain/track.dart';
import '../domain/track_point.dart';
import 'derived_path_codec.dart';

/// Route database schema 21: the values that repeat on nearly every point are
/// stored once per capture context, activity readings in a table of their
/// own, and derived paths packed.
///
/// No table is rebuilt: the columns a context replaces stay in `track_points`,
/// empty on new points. A point without a context carries its values itself,
/// as every older version wrote it. [packPoints] and [packDerivedRun] bring
/// finished routes to this layout in the background.
///
/// Every addition is idempotent and ensured on every open.
abstract final class PointLayoutStore {
  /// The columns of `track_points` a capture context holds instead.
  static const List<String> movedColumns = <String>[
    'configuration_epoch_id',
    'monotonic_domain_id',
    'capture_generation_id',
    'native_session_started_at',
    'native_lifecycle',
    'sampling_profile',
    'quality_policy_version',
    'provider',
    'mock_evidence',
    'native_foreground_state',
    'activity_source',
  ];

  /// Everything a capture context holds. CarPlay fixes were never marked
  /// before schema 21.
  static const List<String> contextColumns = <String>[
    ...movedColumns,
    'produced_by_accessory',
  ];

  static Future<void> ensureSchema(DatabaseExecutor database) async {
    final tables = (await database.rawQuery(
      "SELECT name FROM sqlite_master WHERE type = 'table'",
    ))
        .map((row) => row['name']! as String)
        .toSet();
    if (tables.contains('tracks')) {
      // A number is never used twice, so a remembered context can't become
      // another one.
      await database.execute('''
        CREATE TABLE IF NOT EXISTS capture_contexts (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          track_id TEXT NOT NULL,
          configuration_epoch_id TEXT,
          monotonic_domain_id TEXT,
          capture_generation_id TEXT,
          native_session_started_at TEXT,
          native_lifecycle TEXT,
          sampling_profile TEXT,
          quality_policy_version INTEGER,
          provider TEXT,
          mock_evidence TEXT,
          native_foreground_state TEXT,
          activity_source TEXT,
          produced_by_accessory INTEGER,
          FOREIGN KEY(track_id) REFERENCES tracks(id) ON DELETE CASCADE
        )
      ''');
      // Thousands of fixes depend on a row, so the index holds every value a
      // second time, for the day its page is damaged.
      await database.execute('''
        CREATE INDEX IF NOT EXISTS idx_capture_contexts_copy
        ON capture_contexts(track_id, ${contextColumns.join(', ')})
      ''');
      await database.execute('''
        CREATE TABLE IF NOT EXISTS track_point_readings (
          track_id TEXT NOT NULL,
          sequence INTEGER NOT NULL,
          readings_json TEXT NOT NULL,
          PRIMARY KEY(track_id, sequence),
          FOREIGN KEY(track_id) REFERENCES tracks(id) ON DELETE CASCADE
        ) WITHOUT ROWID
      ''');
      await _addColumn(database, 'tracks', 'points_packed_at', 'TEXT');
    }
    if (tables.contains('track_points')) {
      await _addColumn(database, 'track_points', 'context_id', 'INTEGER');
      await _ensurePointIndexes(database);
    }
    if (tables.contains('derived_geometry_runs')) {
      await database.execute('''
        CREATE TABLE IF NOT EXISTS derived_geometry_chunks (
          run_id TEXT NOT NULL,
          first_sequence INTEGER NOT NULL,
          last_sequence INTEGER NOT NULL,
          segment_id TEXT NOT NULL,
          point_count INTEGER NOT NULL,
          points BLOB NOT NULL,
          PRIMARY KEY(run_id, first_sequence),
          FOREIGN KEY(run_id) REFERENCES derived_geometry_runs(id)
            ON DELETE CASCADE,
          CHECK(point_count > 0),
          CHECK(last_sequence >= first_sequence)
        )
      ''');
      await database.execute('''
        CREATE TRIGGER IF NOT EXISTS trg_derived_geometry_chunks_immutable
        BEFORE UPDATE ON derived_geometry_chunks
        BEGIN
          SELECT RAISE(ABORT, 'derived geometry points are immutable');
        END
      ''');
    }
    if (tables.contains('derived_geometry_points')) {
      // The segment first: deleting a segment looks its points up by it, and
      // used to read every stored view of every route.
      await database.execute('''
        CREATE INDEX IF NOT EXISTS idx_derived_points_segment_run_sequence
        ON derived_geometry_points(segment_id, run_id, sequence)
      ''');
      await database.execute(
        'DROP INDEX IF EXISTS idx_derived_geometry_points_run_segment_seq',
      );
    }
  }

  /// The point indexes schema 21 needs. Two become partial, and one goes: a
  /// route is read in order by its own sequence, and the first and newest fix
  /// of a segment by the index of accepted and rejected fixes.
  static Future<void> _ensurePointIndexes(DatabaseExecutor database) async {
    final columns = await _columnsOf(database, 'track_points');
    if (columns.containsAll(
      const <String>{'track_id', 'accepted', 'sequence'},
    )) {
      await database.execute('''
        CREATE INDEX IF NOT EXISTS idx_track_points_accepted
        ON track_points(track_id, sequence) WHERE accepted = 1
      ''');
      await database.execute(
        'DROP INDEX IF EXISTS idx_track_points_track_accepted_sequence',
      );
    }
    if (columns.containsAll(
      const <String>{'segment_id', 'accepted', 'sequence'},
    )) {
      await database.execute('''
        CREATE INDEX IF NOT EXISTS idx_track_points_segment_accepted_sequence
        ON track_points(segment_id, accepted, sequence)
      ''');
      await database.execute(
        'DROP INDEX IF EXISTS idx_track_points_segment_sequence',
      );
    }
    if (columns.contains('configuration_epoch_id')) {
      await database.execute('''
        CREATE INDEX IF NOT EXISTS idx_track_points_own_epoch
        ON track_points(configuration_epoch_id)
        WHERE configuration_epoch_id IS NOT NULL
      ''');
      await database.execute(
        'DROP INDEX IF EXISTS idx_track_points_configuration_epoch',
      );
    }
  }

  /// SQL for [column] of [point], a `track_points` alias, wherever it is
  /// stored; join `capture_contexts` as [context] on the point's context.
  static String valueSql(
    String column, {
    String point = 'point',
    String context = 'context',
  }) =>
      'CASE WHEN $point.context_id IS NULL THEN $point.$column '
      'ELSE $context.$column END';

  /// The sequences of [segmentId]'s first and newest fix, 0 without any.
  static Future<(int, int)> segmentRange(
    DatabaseExecutor database,
    String segmentId,
  ) async {
    String probe(String function, int accepted) =>
        '(SELECT $function(sequence) FROM track_points '
        'WHERE segment_id = ? AND accepted = $accepted)';
    final row = (await database.rawQuery(
      'SELECT ${probe('MIN', 1)} AS a, ${probe('MIN', 0)} AS b, '
      '${probe('MAX', 1)} AS c, ${probe('MAX', 0)} AS d',
      <Object?>[segmentId, segmentId, segmentId, segmentId],
    ))
        .single;
    int? at(String name) => (row[name] as num?)?.toInt();
    final (firstKept, firstHeld) = (at('a'), at('b'));
    final (lastKept, lastHeld) = (at('c'), at('d'));
    return (
      math.min(firstKept ?? firstHeld ?? 0, firstHeld ?? firstKept ?? 0),
      math.max(lastKept ?? 0, lastHeld ?? 0),
    );
  }

  /// Fixes converted per transaction, so recording never waits for long.
  static const int packChunkSize = 1000;

  /// Ended routes with points still in the older layout, oldest first.
  static Future<List<String>> tracksAwaitingPacking(
    DatabaseExecutor database, {
    required int limit,
  }) async =>
      (await database.rawQuery(
        '''
        SELECT id FROM tracks
        WHERE points_packed_at IS NULL AND status IN (?, ?)
        ORDER BY started_at ASC, id ASC LIMIT ?
        ''',
        <Object?>[TrackStatus.completed.name, TrackStatus.failed.name, limit],
      ))
          .map((row) => row['id']! as String)
          .toList(growable: false);

  /// Brings up to [packChunkSize] of [trackId]'s fixes after sequence
  /// [after] to the new layout. Returns the sequence to go on from, or null
  /// when none is left.
  ///
  /// Every converted row also moves to the end of the table. Emptied where
  /// it lies, its page would stay half full and the file as large as before.
  static Future<int?> packPoints(
    Transaction transaction,
    String trackId, {
    required int after,
  }) async {
    final range = (await transaction.rawQuery(
      '''
      SELECT MAX(sequence) AS through, MIN(place) AS first_place FROM (
        SELECT sequence, rowid AS place FROM track_points
        WHERE track_id = ? AND sequence > ? AND context_id IS NULL
        ORDER BY sequence LIMIT ?
      )
      ''',
      <Object?>[trackId, after, packChunkSize],
    ))
        .single;
    final through = (range['through'] as num?)?.toInt();
    if (through == null) return null;
    final firstPlace = (range['first_place']! as num).toInt();
    final lastPlace = ((await transaction.rawQuery(
      'SELECT MAX(rowid) AS place FROM track_points',
    ))
            .single['place']! as num)
        .toInt();
    final bounds = <Object?>[trackId, after, through];
    const chunk = 'track_id = ? AND sequence > ? AND sequence <= ? '
        'AND context_id IS NULL';
    final columns = movedColumns.join(', ');
    // EXCEPT treats two missing values as equal, as the match below does.
    await transaction.rawInsert(
      '''
      INSERT INTO capture_contexts (track_id, $columns)
      SELECT DISTINCT track_id, $columns FROM track_points WHERE $chunk
      EXCEPT
      SELECT track_id, $columns FROM capture_contexts
      WHERE track_id = ? AND produced_by_accessory IS NULL
      ''',
      <Object?>[...bounds, trackId],
    );
    if (await _hasInlineReadings(transaction)) {
      await transaction.rawInsert(
        '''
        INSERT OR IGNORE INTO track_point_readings
          (track_id, sequence, readings_json)
        SELECT track_id, sequence, activity_readings_json FROM track_points
        WHERE $chunk AND activity_readings_json IS NOT NULL
        ''',
        bounds,
      );
    }
    await transaction.rawUpdate(
      '''
      UPDATE track_points SET
        context_id = (
          SELECT MIN(context.id) FROM capture_contexts AS context
          WHERE context.track_id = track_points.track_id
            AND context.produced_by_accessory IS NULL
            ${<String>[
        for (final column in movedColumns)
          'AND context.$column IS track_points.$column',
      ].join('\n            ')}
        ),
        ${movedColumns.map((column) => '$column = NULL').join(', ')},
        activity_readings_json = NULL,
        rowid = rowid + ?
      WHERE $chunk
      ''',
      <Object?>[lastPlace - firstPlace + 1, ...bounds],
    );
    return through;
  }

  static Future<bool> _hasInlineReadings(DatabaseExecutor database) async =>
      (await _columnsOf(database, 'track_points'))
          .contains('activity_readings_json');

  /// Marks [trackId] as converted, unless it records again or has points in
  /// the older layout.
  static Future<bool> markPacked(
    DatabaseExecutor database,
    String trackId, {
    required String packedAt,
  }) async =>
      await database.rawUpdate(
        '''
        UPDATE tracks SET points_packed_at = ?
        WHERE id = ? AND status IN (?, ?) AND NOT EXISTS (
          SELECT 1 FROM track_points
          WHERE track_id = ? AND context_id IS NULL
        )
        ''',
        <Object?>[
          packedAt,
          trackId,
          TrackStatus.completed.name,
          TrackStatus.failed.name,
          trackId,
        ],
      ) ==
      1;

  /// Completed views of [trackId] the package derived itself, with
  /// [algorithms], that still have a row per point.
  static Future<List<String>> derivedRunsAwaitingPacking(
    DatabaseExecutor database,
    String trackId,
    List<String> algorithms,
  ) async =>
      (await database.rawQuery(
        '''
        SELECT id FROM derived_geometry_runs AS run
        WHERE track_id = ? AND status = 'completed'
          AND algorithm IN (${List<String>.filled(algorithms.length, '?').join(', ')})
          AND EXISTS (
            SELECT 1 FROM derived_geometry_points WHERE run_id = run.id
          )
        ''',
        <Object?>[trackId, ...algorithms],
      ))
          .map((row) => row['id']! as String)
          .toList(growable: false);

  /// Packs up to [packChunkSize] of [runId]'s points, without their
  /// coordinates when they are those recorded ([sequencesOnly]). Returns
  /// whether there were any.
  static Future<bool> packDerivedRun(
    Transaction transaction,
    String runId, {
    required bool sequencesOnly,
  }) async {
    final rows = await transaction.query(
      'derived_geometry_points',
      columns: <String>['segment_id', 'sequence', 'latitude', 'longitude'],
      where: 'run_id = ?',
      whereArgs: <Object?>[runId],
      orderBy: 'sequence ASC',
      limit: packChunkSize,
    );
    if (rows.isEmpty) return false;
    await insertChunks(transaction, runId, <(String, DerivedPathFix)>[
      for (final row in rows)
        (
          row['segment_id']! as String,
          (
            sequence: (row['sequence']! as num).toInt(),
            latitude:
                sequencesOnly ? null : (row['latitude']! as num).toDouble(),
            longitude:
                sequencesOnly ? null : (row['longitude']! as num).toDouble(),
          ),
        ),
    ]);
    await transaction.delete(
      'derived_geometry_points',
      where: 'run_id = ? AND sequence <= ?',
      whereArgs: <Object?>[runId, rows.last['sequence']],
    );
    return true;
  }

  /// Stores [fixes] of [runId], in rising sequence order with the segment of
  /// each, one chunk per segment.
  static Future<void> insertChunks(
    Transaction transaction,
    String runId,
    List<(String, DerivedPathFix)> fixes,
  ) async {
    final batch = transaction.batch();
    var start = 0;
    while (start < fixes.length) {
      final segmentId = fixes[start].$1;
      var end = start + 1;
      while (end < fixes.length && fixes[end].$1 == segmentId) {
        end += 1;
      }
      final part = <DerivedPathFix>[
        for (final (_, fix) in fixes.getRange(start, end)) fix,
      ];
      batch.insert('derived_geometry_chunks', <String, Object?>{
        'run_id': runId,
        'first_sequence': part.first.sequence,
        'last_sequence': part.last.sequence,
        'segment_id': segmentId,
        'point_count': part.length,
        'points': DerivedPathCodec.encode(part),
      });
      start = end;
    }
    await batch.commit(noResult: true);
  }

  /// The packed fixes of [runId] with sequences from [from] to [to], in
  /// order, with the segment of each.
  static Future<List<(String, DerivedPathFix)>> packedFixes(
    DatabaseExecutor database,
    String runId, {
    int from = 0,
    int? to,
  }) async {
    final fixes = <(String, DerivedPathFix)>[];
    var after = -1;
    while (true) {
      // A few chunks at a time: Android hands over at most 2 MB at once.
      final chunks = await database.query(
        'derived_geometry_chunks',
        columns: <String>['segment_id', 'first_sequence', 'points'],
        where: 'run_id = ? AND first_sequence > ? AND last_sequence >= ?'
            '${to == null ? '' : ' AND first_sequence <= ?'}',
        whereArgs: <Object?>[runId, after, from, if (to != null) to],
        orderBy: 'first_sequence ASC',
        limit: _chunksPerRead,
      );
      for (final chunk in chunks) {
        final segmentId = chunk['segment_id']! as String;
        for (final fix
            in DerivedPathCodec.decode(chunk['points']! as Uint8List)) {
          if (fix.sequence < from || (to != null && fix.sequence > to)) {
            continue;
          }
          fixes.add((segmentId, fix));
        }
      }
      if (chunks.length < _chunksPerRead) return fixes;
      after = (chunks.last['first_sequence']! as num).toInt();
    }
  }

  /// Like [packedFixes], with coordinates always: where the view kept the
  /// recorded ones (a route review), they come from the points.
  static Future<List<(String, DerivedPathFix)>> packedPath(
    DatabaseExecutor database,
    String runId, {
    int from = 0,
    int? to,
  }) async {
    final fixes = await packedFixes(database, runId, from: from, to: to);
    final result = <(String, DerivedPathFix)>[];
    for (var start = 0; start < fixes.length; start += packChunkSize) {
      final page = fixes.sublist(
        start,
        math.min(start + packChunkSize, fixes.length),
      );
      if (page.every((entry) => entry.$2.latitude != null)) {
        result.addAll(page);
        continue;
      }
      final recorded = <int, Map<String, Object?>>{
        for (final row in await database.rawQuery(
          '''
          SELECT sequence, latitude, longitude FROM track_points
          WHERE track_id = (
            SELECT track_id FROM derived_geometry_runs WHERE id = ?
          ) AND sequence BETWEEN ? AND ?
          ''',
          <Object?>[runId, page.first.$2.sequence, page.last.$2.sequence],
        ))
          (row['sequence']! as num).toInt(): row,
      };
      for (final (segmentId, fix) in page) {
        final row = recorded[fix.sequence];
        final latitude = fix.latitude ?? (row?['latitude'] as num?);
        final longitude = fix.longitude ?? (row?['longitude'] as num?);
        if (latitude == null || longitude == null) continue;
        result.add((
          segmentId,
          (
            sequence: fix.sequence,
            latitude: latitude.toDouble(),
            longitude: longitude.toDouble(),
          ),
        ));
      }
    }
    return result;
  }

  static const int _chunksPerRead = 32;

  static Future<Set<String>> _columnsOf(
    DatabaseExecutor database,
    String table,
  ) async =>
      (await database.rawQuery('PRAGMA table_info($table)'))
          .map((row) => row['name']! as String)
          .toSet();

  static Future<void> _addColumn(
    DatabaseExecutor database,
    String table,
    String column,
    String type,
  ) async {
    // Result-returning PRAGMAs go through rawQuery on Android.
    final columns = await _columnsOf(database, table);
    if (columns.isEmpty || columns.contains(column)) return;
    await database.execute('ALTER TABLE $table ADD COLUMN $column $type');
  }
}

/// The capture contexts a repository has read or written: a point's row only
/// names its context.
///
/// A transaction works on its own [CaptureContexts.within] and hands it back
/// with [absorb] once it is committed, so a context that was rolled back is
/// never remembered.
final class CaptureContexts {
  CaptureContexts() : _parent = null;
  CaptureContexts._(this._parent);

  /// Contexts remembered before the oldest are read again.
  static const int _maximum = 2000;

  final CaptureContexts? _parent;
  final Map<int, Map<String, Object?>> _byId = <int, Map<String, Object?>>{};
  final Map<String, int> _ids = <String, int>{};
  final Set<String> _complete = <String>{};

  CaptureContexts within() => CaptureContexts._(this);

  void absorb(CaptureContexts committed) {
    if (_byId.length > _maximum) clear();
    _byId.addAll(committed._byId);
    _ids.addAll(committed._ids);
    _complete.addAll(committed._complete);
  }

  /// Forgets everything, for when routes were deleted.
  void clear() {
    _byId.clear();
    _ids.clear();
    _complete.clear();
  }

  static String _key(String trackId, Map<String, Object?> values) => <Object?>[
        trackId,
        for (final column in PointLayoutStore.contextColumns) values[column],
      ].join('\u0000');

  Map<String, Object?>? _find(int id) => _byId[id] ?? _parent?._find(id);

  int? _idOf(String key) => _ids[key] ?? _parent?._idOf(key);

  bool _knowsAllOf(String trackId) =>
      _complete.contains(trackId) || (_parent?._knowsAllOf(trackId) ?? false);

  void _remember(String trackId, int id, Map<String, Object?> row) {
    final values = <String, Object?>{
      for (final column in PointLayoutStore.contextColumns) column: row[column],
    };
    _byId[id] = values;
    _ids.putIfAbsent(_key(trackId, values), () => id);
  }

  Future<void> _load(DatabaseExecutor database, String trackId) async {
    final rows = await database.query(
      'capture_contexts',
      where: 'track_id = ?',
      whereArgs: <Object?>[trackId],
      orderBy: 'id ASC',
    );
    for (final row in rows) {
      _remember(trackId, (row['id']! as num).toInt(), row);
    }
    _complete.add(trackId);
  }

  /// The number of [trackId]'s context with [values], stored when it is new.
  Future<int> idFor(
    DatabaseExecutor database,
    String trackId,
    Map<String, Object?> values,
  ) async {
    final key = _key(trackId, values);
    var id = _idOf(key);
    if (id == null && !_knowsAllOf(trackId)) {
      await _load(database, trackId);
      id = _idOf(key);
    }
    if (id != null) return id;
    final created = await database.insert(
      'capture_contexts',
      <String, Object?>{'track_id': trackId, ...values},
    );
    _remember(trackId, created, values);
    return created;
  }

  /// The points in [rows], all of one route, with the values their contexts
  /// hold and, with [readings], the activity readings journaled with them.
  Future<List<TrackPoint>> pointsFrom(
    DatabaseExecutor database,
    List<Map<String, Object?>> rows, {
    bool readings = false,
  }) async {
    if (rows.isEmpty) return const <TrackPoint>[];
    for (final row in rows) {
      final id = (row['context_id'] as num?)?.toInt();
      if (id != null && _find(id) == null) {
        await _load(database, row['track_id']! as String);
        break;
      }
    }
    final journaled = <int, Object?>{};
    if (readings) {
      final first = (rows.first['sequence']! as num).toInt();
      final last = (rows.last['sequence']! as num).toInt();
      for (final row in await database.query(
        'track_point_readings',
        columns: <String>['sequence', 'readings_json'],
        where: 'track_id = ? AND sequence >= ? AND sequence <= ?',
        whereArgs: <Object?>[
          rows.first['track_id'],
          math.min(first, last),
          math.max(first, last),
        ],
      )) {
        journaled[(row['sequence']! as num).toInt()] = row['readings_json'];
      }
    }
    return <TrackPoint>[
      for (final row in rows)
        _point(
          row,
          journaled[
              journaled.isEmpty ? null : (row['sequence']! as num).toInt()],
        ),
    ];
  }

  TrackPoint _point(Map<String, Object?> row, Object? readings) {
    final id = (row['context_id'] as num?)?.toInt();
    if (id == null && readings == null) return TrackPoint.fromDatabase(row);
    return pointOf(
      row,
      id == null ? const <String, Object?>{} : _find(id) ?? const {},
      readings,
    );
  }

  /// [row] with the values of its [context] and its [readings].
  static TrackPoint pointOf(
    Map<String, Object?> row,
    Map<String, Object?> context,
    Object? readings,
  ) =>
      TrackPoint.fromDatabase(_PointRow(row, context, readings));
}

/// A point's row as if it still held the values stored elsewhere.
final class _PointRow extends UnmodifiableMapBase<String, Object?> {
  _PointRow(this._row, this._context, this._readings);

  final Map<String, Object?> _row;
  final Map<String, Object?> _context;
  final Object? _readings;

  @override
  Object? operator [](Object? key) {
    if (key == 'activity_readings_json' && _readings != null) return _readings;
    return _context.containsKey(key) ? _context[key] : _row[key];
  }

  @override
  Iterable<String> get keys => <String>{
        ..._row.keys,
        ..._context.keys,
        if (_readings != null) 'activity_readings_json',
      };
}
