import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as path_util;
import 'package:sqflite/sqflite.dart';
import 'package:uuid/uuid.dart';

import '../domain/track.dart';
import '../domain/track_geodesy.dart';
import 'damaged_page_reader.dart';
import 'route_storage_store.dart';

/// Brings what a damaged route database still holds into the new one.
///
/// Native code sets a database aside when SQLite finds damage in it, and the
/// app opens a new one in its place. Damage is usually a few pages, so nearly
/// every row can still be read: [begin] copies the routes that can still
/// record, and everything small, before the database is used; [finish] copies
/// the points of the finished routes in the background, and goes on where a
/// killed app stopped.
///
/// SQL reads around damaged rows. Damage at the top of a table hides all of
/// it from SQL; [DamagedPageReader] then finds the rows page by page.
///
/// The new database can be damaged as well while [finish] still has to read
/// from the first one, and so can the one after that. Native code then keeps
/// every file until it was read: the older ones wait under other names, and
/// [begin] takes over how far each was read.
///
/// The damaged file is only read. It is opened read-only, because Android's
/// default handler deletes a writable database when a read finds damage.
final class DamagedRouteRestore {
  DamagedRouteRestore._(
    this._database,
    this.damagedPath,
    this._slot,
    this._older,
    this._databaseFactory,
  );

  /// One for every damaged file of the database at [databasePath], the newest
  /// first. The first one is there without a file as well.
  static Future<List<DamagedRouteRestore>> of(
    Database database, {
    required String databasePath,
    required DatabaseFactory databaseFactory,
  }) async {
    final newest = '$databasePath$damagedSuffix';
    final older = <String, String>{
      for (final number in olderCopies(databasePath))
        _olderSlot(number): olderCopy(databasePath, number),
    };
    await _follow(database, <String, String>{'': newest, ...older});
    return <DamagedRouteRestore>[
      DamagedRouteRestore._(database, newest, '', older, databaseFactory),
      for (final MapEntry(key: slot, value: path) in older.entries)
        DamagedRouteRestore._(
          database,
          path,
          slot,
          const <String, String>{},
          databaseFactory,
        ),
    ];
  }

  /// What native code adds to the name of a database it sets aside.
  static const String damagedSuffix = '.damaged';

  /// The file from [number] files before the newest one, as native code names
  /// it.
  static String olderCopy(String databasePath, int number) =>
      '$databasePath.damaged-older${number == 1 ? '' : '-$number'}';

  /// The numbers of the older files that are there, also of one that has
  /// moved on so far with only its log or its mark. One can be missing in
  /// between, when the app ended while the files moved on.
  static List<int> olderCopies(String databasePath) {
    final pattern = RegExp(
      '^${RegExp.escape(path_util.basename(databasePath))}'
      r'\.damaged-older(?:-(\d{1,9}))?(?:[-.].*)?$',
    );
    try {
      return <int>{
        for (final file
            in Directory(path_util.dirname(databasePath)).listSync())
          if (pattern.firstMatch(path_util.basename(file.path))
              case final match?)
            int.parse(match.group(1) ?? '1'),
      }.toList()
        ..sort();
    } on FileSystemException {
      // No folder yet, or a database without one.
      return const <int>[];
    }
  }

  /// What native code adds to the name of a copy for a file beside it that
  /// says "not read yet". While that file is there the phone keeps the copy,
  /// and its 30 days begin when the file goes ([noteRead]).
  static const String unreadSuffix = '.unread';

  final Database _database;
  final String damagedPath;
  final DatabaseFactory _databaseFactory;

  static const String _stateTable = 'database_restore';

  /// What the names of this file's rows in [_stateTable] begin with. No table
  /// has a colon in its name.
  final String _slot;
  static String _olderSlot(int number) =>
      number == 1 ? 'older:' : 'older-$number:';

  /// The older files, by slot; only the newest file knows them.
  final Map<String, String> _older;

  String get _inSlot =>
      _slot.isEmpty ? "table_name NOT LIKE '%:%'" : "table_name LIKE '$_slot%'";

  /// The row that says which damaged file was taken over; the others name a
  /// table [finish] still has to read, and the last row it is done with.
  static const String _copyRow = '';

  /// Its row says that the file has to be read page by page after the tables.
  static const String _pagesRow = '*pages';

  /// Why a segment has no other details: its row was lost, not its fixes.
  static const String _restoredSegment = 'database_damaged';

  static const int _window = 1000;

  /// The most routes one statement names.
  static const int _boundRoutes = 500;

  static Future<void> ensureSchema(DatabaseExecutor database) =>
      database.execute('''
        CREATE TABLE IF NOT EXISTS $_stateTable (
          table_name TEXT PRIMARY KEY,
          copy_id TEXT NOT NULL,
          last_row INTEGER NOT NULL,
          context_offset INTEGER NOT NULL DEFAULT 0,
          copied_tracks TEXT NOT NULL DEFAULT '[]'
        )
      ''');

  /// Whether [finish] has something left to do.
  Future<bool> isUnfinished() async => (await _database.query(
        _stateTable,
        columns: <String>['table_name'],
        where: '$_inSlot AND table_name <> ?',
        whereArgs: <Object?>['$_slot$_copyRow'],
        limit: 1,
      ))
          .isNotEmpty;

  /// Forgets how far this file was read; it is gone.
  Future<void> forget() => _database.delete(_stateTable, where: _inSlot);

  /// Tells the phone to keep the file: its routes are not all read. Native
  /// code says so itself when it sets a file aside; this is for a file from
  /// a version of the package that did not, and for one that lost its mark.
  Future<void> noteUnread() async {
    try {
      if (!await File(damagedPath).exists()) return;
      final mark = File('$damagedPath$unreadSuffix');
      if (!await mark.exists()) await mark.create();
    } on FileSystemException {
      // The next opening says it.
    }
  }

  /// Lets the phone count the file's 30 days, when [begin] took this very
  /// file over and [finish] has nothing left to read from it.
  Future<void> noteRead() async {
    final mark = File('$damagedPath$unreadSuffix');
    try {
      if (!await mark.exists()) return;
      final copyId = await _identify(damagedPath);
      final known = await _database.query(
        _stateTable,
        columns: <String>['copy_id'],
        where: 'table_name = ?',
        whereArgs: <Object?>['$_slot$_copyRow'],
      );
      // Another file has taken its place, or nobody has begun to read it.
      if (copyId != null && known.firstOrNull?['copy_id'] != copyId) return;
      if (await isUnfinished()) return;
      await mark.delete();
    } on FileSystemException {
      // The next opening does it.
    }
  }

  /// Copies the small tables, and the points of every route that is not
  /// finished, in one transaction. Returns false when there is no damaged
  /// file, or it was read before.
  Future<bool> begin() async {
    final copyId = await _identify(damagedPath);
    if (copyId == null) return false;
    final known = await _database.query(
      _stateTable,
      where: 'table_name = ?',
      whereArgs: <Object?>['$_slot$_copyRow'],
    );
    if (known.isNotEmpty && known.single['copy_id'] == copyId) return false;
    final damaged = await _openDamaged();
    try {
      final tables = await _tables(damaged);
      final small = await _smallRows(damaged, tables);
      // What the upgrade does to the rows of an older version, which this
      // file never went through.
      if (await _schema < 20) _closeTripsOfAbortedRoutes(small);
      final erased = await RouteStorageStore.erasedOwners(_database);
      for (final rows in small.values) {
        // Their other rows have no route to go to then.
        rows.removeWhere(
          (row) => erased.contains((row['user_id'], row['organization_id'])),
        );
      }
      final older = await _olderState(damaged);
      if (small['tracks']?.isEmpty ?? true) {
        await _database.transaction((transaction) async {
          await _remember(transaction, copyId, 0, const <String>[]);
          await _takeOver(transaction, older, 0);
        });
        return false;
      }
      await _database.transaction((transaction) async {
        final offset =
            await _storeFirst(transaction, damaged, tables, small, copyId);
        await _takeOver(transaction, older, offset);
        if (erased.isNotEmpty) {
          await RouteStorageStore.forgetLostOperations(transaction);
        }
      });
      return true;
    } finally {
      await damaged?.close();
    }
  }

  /// How far the older files were read, as this one says.
  Future<List<Map<String, Object?>>> _olderState(Database? damaged) async {
    if (_older.isEmpty || damaged == null) {
      return const <Map<String, Object?>>[];
    }
    try {
      return await _placed(await damaged.query(_stateTable), _older);
    } on DatabaseException {
      // Read once more then. Whatever is deleted takes these files with it as
      // soon as they are read, so little can come back.
      return const <Map<String, Object?>>[];
    }
  }

  /// The rows of [state] about the files in [files], each under the slot its
  /// file has now. The phone moves the files on, so the file itself tells
  /// which rows are about it, and not the place it lies in.
  static Future<List<Map<String, Object?>>> _placed(
    List<Map<String, Object?>> state,
    Map<String, String> files,
  ) async {
    final bySlot = <String, List<Map<String, Object?>>>{};
    for (final row in state) {
      final name = row['table_name']! as String;
      final slot = name.substring(0, name.lastIndexOf(':') + 1);
      (bySlot[slot] ??= <Map<String, Object?>>[]).add(row);
    }
    final placed = <Map<String, Object?>>[];
    for (final MapEntry(key: slot, value: path) in files.entries) {
      final copyId = await _identify(path);
      if (copyId == null) continue;
      bool isAbout(String slot) =>
          bySlot[slot]?.every((row) => row['copy_id'] == copyId) ?? false;
      final from =
          isAbout(slot) ? slot : bySlot.keys.where(isAbout).firstOrNull;
      if (from == null) continue;
      for (final row in bySlot.remove(from)!) {
        final name = row['table_name']! as String;
        placed.add(<String, Object?>{
          ...row,
          'table_name': '$slot${name.substring(from.length)}',
        });
      }
    }
    return placed;
  }

  /// Lets what [database] says about [files] follow them: the phone can have
  /// moved a file on and ended the app before it set the database aside.
  static Future<void> _follow(
    Database database,
    Map<String, String> files,
  ) async {
    final state = await database.query(_stateTable);
    // Nearly always: no file, or only the newest one.
    if (files.length == 1 &&
        !state.any((row) => '${row['table_name']}'.contains(':'))) {
      return;
    }
    final List<Map<String, Object?>> placed;
    try {
      placed = await _placed(state, files);
    } on FileSystemException {
      // One cannot be read now: they all wait for the next opening.
      return;
    }
    Set<Object?> placesIn(List<Map<String, Object?>> rows) => <Object?>{
          for (final row in rows) (row['table_name'], row['copy_id']),
        };
    final before = placesIn(state);
    final after = placesIn(placed);
    if (after.length == before.length && after.containsAll(before)) return;
    await database.transaction((transaction) async {
      // What is left is about files that are gone.
      await transaction.delete(_stateTable);
      for (final row in placed) {
        await transaction.insert(_stateTable, row);
      }
    });
  }

  /// Goes on with the older files where the damaged database stopped, whose
  /// shared values have moved by [offset].
  static Future<void> _takeOver(
    Transaction transaction,
    List<Map<String, Object?>> older,
    int offset,
  ) async {
    for (final row in older) {
      await transaction.insert(
        _stateTable,
        <String, Object?>{
          ...row,
          'context_offset': (row['context_offset']! as num).toInt() + offset,
        },
        conflictAlgorithm: ConflictAlgorithm.replace,
      );
    }
  }

  /// The rows of the small tables, by table.
  Future<Map<String, List<Map<String, Object?>>>> _smallRows(
    Database? damaged,
    List<_Table> tables,
  ) async {
    final small = <String, List<Map<String, Object?>>>{
      for (final table in tables)
        if (!table.isLarge) table.name: <Map<String, Object?>>[],
    };
    var unreadable = damaged == null;
    if (damaged != null) {
      for (final table in tables.where((table) => !table.isLarge)) {
        await _readAround(
          damaged,
          table: table.name,
          key: 'rowid',
          columns: table.readable,
          after: 0,
          store: (rows, _) async => small[table.name]!.addAll(rows),
          onDamage: () async => unreadable = true,
        );
        // A page that was written only in part can make SQLite pass over
        // rows on healthy pages without an error. What its pages say they
        // hold tells.
        unreadable = unreadable ||
            !await _holds(damaged, table.name, small[table.name]!.length);
      }
    }
    if (!unreadable) return small;
    final known = <String, Set<String>>{
      for (final table in tables)
        if (small[table.name] case final rows?)
          table.name: <String>{for (final row in rows) table.keyOf(row)},
    };
    await _readPages(tables, 0, (rows, _) async {
      for (final (table, row) in rows) {
        if (known[table.name]?.add(table.keyOf(row)) ?? false) {
          small[table.name]!.add(row);
        }
      }
    });
    // A database from before schema 21 has none.
    if (known['capture_contexts'] case final shared?) {
      await _addSharedValues(damaged, small, shared);
    }
    _addLostTracks(small);
    return small;
  }

  /// Whether the pages of [table] hold [rows] rows, counted without an
  /// index and without looking at a single key.
  static Future<bool> _holds(Database damaged, String table, int rows) async {
    try {
      final counted = await damaged.rawQuery(
        'SELECT COUNT(*) AS held FROM $table NOT INDEXED',
      );
      return (counted.single['held'] as num?)?.toInt() == rows;
    } on DatabaseException {
      return false;
    }
  }

  /// The values fixes share lie on a page or two, so an index holds them a
  /// second time.
  static Future<void> _addSharedValues(
    Database? damaged,
    Map<String, List<Map<String, Object?>>> small,
    Set<String> known,
  ) async {
    if (damaged == null) return;
    for (final track in small['tracks']!) {
      try {
        for (final row in await damaged.rawQuery(
          'SELECT * FROM capture_contexts '
          'INDEXED BY idx_capture_contexts_copy WHERE track_id = ?',
          <Object?>[track['id']],
        )) {
          if (known.add('${row['id']}')) small['capture_contexts']!.add(row);
        }
      } on DatabaseException {
        // Damaged as well, or a database from before there was one.
      }
    }
  }

  /// Puts together the rows of routes that lay on a damaged page from what the
  /// other tables say about them. Without a Trip nobody knows whose route it
  /// is, and it stays out.
  void _addLostTracks(Map<String, List<Map<String, Object?>>> small) {
    final tracks = small['tracks']!;
    final known = <Object?>{for (final track in tracks) track['id']};
    final trips = <Object?, Map<String, Object?>>{
      for (final trip in small['trips'] ?? const <Map<String, Object?>>[])
        trip['id']: trip,
    };
    Iterable<Map<String, Object?>> of(String table, Object? trackId) =>
        (small[table] ?? const <Map<String, Object?>>[])
            .where((row) => row['track_id'] == trackId);
    for (final leg in small['trip_legs'] ?? const <Map<String, Object?>>[]) {
      final trackId = leg['track_id'];
      final trip = trips[leg['trip_id']];
      if (trip == null || !known.add(trackId)) continue;
      final segments = of('track_segments', trackId).toList()
        ..sort((a, b) => (a['segment_number']! as int)
            .compareTo(b['segment_number']! as int));
      final epochs = of('tracking_configuration_epochs', trackId).toList();
      final summary = of('track_summaries', trackId).firstOrNull;
      final ended = leg['ended_at'] ?? trip['ended_at'];
      num total(String column) => segments.fold<num>(
            0,
            (sum, segment) => sum + (segment[column] as num? ?? 0),
          );
      tracks.add(<String, Object?>{
        'id': trackId,
        'organization_id': trip['organization_id'],
        'user_id': trip['user_id'],
        'route_id': trip['route_id'],
        'status':
            (ended == null ? TrackStatus.interrupted : TrackStatus.completed)
                .name,
        'started_at': leg['started_at'],
        'ended_at': ended,
        'total_distance_m': total('distance_m').toDouble(),
        'accepted_point_count': total('accepted_point_count').toInt(),
        'segment_count': segments.length,
        'current_segment_id': segments.lastOrNull?['id'],
        'last_point_at': summary?['last_fix_at'],
        'tracker_provider': 'native',
        'configuration_json':
            epochs.lastOrNull?['resolved_configuration_json'] ?? '{}',
        'session_control_token': const Uuid().v4().replaceAll('-', ''),
        'created_at': leg['started_at'],
        'updated_at': ended ?? trip['updated_at'],
      });
    }
  }

  /// Returns by how much the numbers of the shared values moved.
  Future<int> _storeFirst(
    Transaction transaction,
    Database? damaged,
    List<_Table> tables,
    Map<String, List<Map<String, Object?>>> small,
    String copyId,
  ) async {
    final highest = await transaction.rawQuery(
      'SELECT MAX(id) AS id FROM capture_contexts',
    );
    final offset = (highest.single['id'] as num?)?.toInt() ?? 0;
    await transaction.delete(_stateTable, where: _inSlot);
    for (final table in tables.where((table) => !table.isLarge)) {
      final rows = small[table.name]!;
      for (var start = 0; start < rows.length; start += _window) {
        await _insert(
          transaction,
          table,
          rows.skip(start).take(_window).toList(),
          offset,
        );
      }
    }
    final open = <String>[
      for (final row in await transaction.query(
        'tracks',
        columns: <String>['id'],
        where: 'status NOT IN (?, ?)',
        whereArgs: <Object?>[
          TrackStatus.completed.name,
          TrackStatus.failed.name,
        ],
      ))
        row['id']! as String,
    ];
    var unreadable = damaged == null;
    for (final table in tables.where((table) => table.isLarge)) {
      if (damaged == null) continue;
      if (open.isNotEmpty && table.hasTrackId) {
        await _copyTable(
          damaged,
          transaction,
          table,
          contextOffset: offset,
          trackIds: open,
          onDamage: () async => unreadable = true,
        );
      }
      await transaction.insert(_stateTable, <String, Object?>{
        'table_name': '$_slot${table.name}',
        'copy_id': copyId,
        'last_row': 0,
      });
    }
    if (unreadable) {
      if (open.isNotEmpty) {
        for (final (dependent, _) in _pagePasses) {
          await _readPages(tables, 0, (rows, _) async {
            for (final MapEntry(key: table, value: found)
                in _byTable(rows).entries) {
              if (!table.isLarge || table.isDependent != dependent) continue;
              await _insert(
                transaction,
                table,
                <Map<String, Object?>>[
                  for (final row in found)
                    if (open.contains(row['track_id'])) row,
                ],
                offset,
              );
            }
          });
        }
      }
    }
    // Always: a page written only in part can make SQLite pass over rows
    // without a word, and only reading every page shows that.
    await _readPagesLater(transaction, copyId);
    for (final trackId in open) {
      // A route put together from other tables goes on after its last fix.
      await transaction.rawUpdate(
        '''
        UPDATE tracks SET next_sequence = MAX(next_sequence, COALESCE(
          (SELECT MAX(sequence) + 1 FROM track_points WHERE track_id = ?), 1
        )) WHERE id = ?
        ''',
        <Object?>[trackId, trackId],
      );
    }
    await _remember(transaction, copyId, offset, open);
    return offset;
  }

  Future<void> _readPagesLater(
    DatabaseExecutor executor,
    String copyId,
  ) =>
      executor.insert(
        _stateTable,
        <String, Object?>{
          'table_name': '$_slot$_pagesRow',
          'copy_id': copyId,
          'last_row': 0,
        },
        conflictAlgorithm: ConflictAlgorithm.ignore,
      );

  /// Copies what [begin] left for later. [turn] is awaited before each step,
  /// which stores at most [_window] rows, and ends the copy by throwing.
  Future<void> finish({Future<void> Function()? turn}) async {
    if (!await isUnfinished()) return;
    // Deleted after its 30 days, or left behind on another phone: there is
    // nothing more to wait for.
    if (!await File(damagedPath).exists()) return forget();
    final copy = (await _database.query(
      _stateTable,
      where: 'table_name = ?',
      whereArgs: <Object?>['$_slot$_copyRow'],
    ))
        .single;
    // They have gone on since, and what they no longer have must not return.
    final copiedTracks =
        (jsonDecode(copy['copied_tracks']! as String) as List).cast<String>();
    final offset = (copy['context_offset']! as num).toInt();
    final damaged = await _openDamaged();
    try {
      final tables = await _tables(damaged);
      for (final table in tables) {
        final after = await _lastRow(table.name);
        if (after == null) continue;
        if (damaged != null) {
          await _copyTable(
            damaged,
            null,
            table,
            contextOffset: offset,
            exceptTrackIds: copiedTracks,
            after: after,
            turn: turn,
            onDamage: () =>
                _readPagesLater(_database, copy['copy_id']! as String),
          );
        }
        await _forget(table.name);
      }
      await _finishPages(tables, copiedTracks, offset, turn);
      await _measureRestoredSegments();
      // Names routes that may be erased one day.
      await _remember(
        _database,
        copy['copy_id']! as String,
        offset,
        const <String>[],
      );
      // Last: an app that ended before this measures and remembers again.
      await _forget(_pagesRow);
    } finally {
      await damaged?.close();
    }
  }

  Future<int?> _lastRow(String table) async => ((await _database.query(
        _stateTable,
        where: 'table_name = ?',
        whereArgs: <Object?>['$_slot$table'],
      ))
              .firstOrNull?['last_row'] as num?)
          ?.toInt();

  Future<void> _forget(String table) => _database.delete(
        _stateTable,
        where: 'table_name = ?',
        whereArgs: <Object?>['$_slot$table'],
      );

  /// Reads the pages twice: rows that refer to a fix come after the fixes.
  static const List<(bool, int)> _pagePasses = <(bool, int)>[
    (false, 0),
    (true, 1 << 40),
  ];

  Future<void> _finishPages(
    List<_Table> tables,
    List<String> copiedTracks,
    int offset,
    Future<void> Function()? turn,
  ) async {
    final done = await _lastRow(_pagesRow);
    if (done == null) return;
    for (final (dependent, base) in _pagePasses) {
      if (done >= base + (1 << 39)) continue;
      await _readPages(tables, done > base ? done - base : 0,
          (rows, last) async {
        await turn?.call();
        await _database.transaction<void>((transaction) async {
          for (final MapEntry(key: table, value: found)
              in _byTable(rows).entries) {
            if (!table.isLarge || table.isDependent != dependent) continue;
            await _insert(
              transaction,
              table,
              <Map<String, Object?>>[
                for (final row in found)
                  // Only fixes never go away while their route is there.
                  if (table.name == 'track_points' ||
                      !copiedTracks.contains(row['track_id']))
                    row,
              ],
              offset,
            );
          }
          await transaction.update(
            _stateTable,
            <String, Object?>{'last_row': base + last},
            where: 'table_name = ?',
            whereArgs: <Object?>['$_slot$_pagesRow'],
          );
        });
      });
    }
    // Both read, and kept until [finish] is through with what follows.
    await _database.update(
      _stateTable,
      <String, Object?>{'last_row': _pagesRead},
      where: 'table_name = ?',
      whereArgs: <Object?>['$_slot$_pagesRow'],
    );
  }

  /// Past the last page of the second pass.
  static const int _pagesRead = 1 << 41;

  /// Gives the segments [_segmentsFor] added an end and a length.
  Future<void> _measureRestoredSegments() async {
    for (final segment in await _database.query(
      'track_segments',
      columns: <String>['id'],
      where: 'pause_reason = ? AND ended_at IS NULL',
      whereArgs: <Object?>[_restoredSegment],
    )) {
      final fixes = await _database.query(
        'track_points',
        columns: <String>['sequence', 'latitude', 'longitude', 'captured_at'],
        where: 'segment_id = ? AND accepted = 1',
        whereArgs: <Object?>[segment['id']],
        orderBy: 'sequence',
      );
      var length = 0.0;
      for (var index = 1; index < fixes.length; index += 1) {
        double at(int index, String column) =>
            (fixes[index][column]! as num).toDouble();
        length += TrackGeodesy.sphericalHaversineMeters(
          at(index - 1, 'latitude'),
          at(index - 1, 'longitude'),
          at(index, 'latitude'),
          at(index, 'longitude'),
        );
      }
      await _database.update(
        'track_segments',
        <String, Object?>{
          'distance_m': length,
          'accepted_point_count': fixes.length,
          if (fixes.isNotEmpty) ...<String, Object?>{
            'start_sequence': fixes.first['sequence'],
            'end_sequence': fixes.last['sequence'],
            'ended_at': fixes.last['captured_at'],
          },
        },
        where: 'id = ?',
        whereArgs: <Object?>[segment['id']],
      );
    }
  }

  /// Hands [store] the rows found page by page, each with its table. Nothing
  /// is found when the file cannot be read that way either.
  Future<void> _readPages(
    List<_Table> tables,
    int afterPage,
    Future<void> Function(
      List<(_Table, Map<String, Object?>)> rows,
      int lastPage,
    ) store,
  ) async {
    final pages = await DamagedPageReader.open(damagedPath);
    if (pages == null) return;
    try {
      await pages.read(
        afterPage: afterPage,
        store: (rows, lastPage) => store(
          <(_Table, Map<String, Object?>)>[
            for (final row in rows)
              if (_tableOf(row, tables) case final found?) found,
          ],
          lastPage,
        ),
      );
    } finally {
      await pages.close();
    }
  }

  /// The one table [row] fits: the tables differ in the number, type and
  /// meaning of their columns.
  static (_Table, Map<String, Object?>)? _tableOf(
    PageRow row,
    List<_Table> tables,
  ) {
    (_Table, Map<String, Object?>)? found;
    for (final table in tables) {
      final values = table.fit(row);
      if (values == null) continue;
      if (found != null) return null;
      found = (table, values);
    }
    return found;
  }

  static Map<_Table, List<Map<String, Object?>>> _byTable(
    List<(_Table, Map<String, Object?>)> rows,
  ) {
    final result = <_Table, List<Map<String, Object?>>>{};
    for (final (table, row) in rows) {
      (result[table] ??= <Map<String, Object?>>[]).add(row);
    }
    return result;
  }

  Future<void> _remember(
    DatabaseExecutor executor,
    String copyId,
    int offset,
    List<String> copiedTracks,
  ) =>
      executor.insert(
        _stateTable,
        <String, Object?>{
          'table_name': '$_slot$_copyRow',
          'copy_id': copyId,
          'last_row': 0,
          'context_offset': offset,
          'copied_tracks': jsonEncode(copiedTracks),
        },
        conflictAlgorithm: ConflictAlgorithm.replace,
      );

  /// Tells one damaged file from the next: its size and the header of its
  /// first page, which counts the changes to the file.
  static Future<String?> _identify(String path) async {
    final file = File(path);
    if (!await file.exists()) return null;
    final reader = await file.open();
    try {
      var header = const <int>[];
      try {
        header = await reader.read(100);
      } on FileSystemException {
        // The storage lost its first page; the size has to do.
      }
      return '${await reader.length()}:'
          '${header.map((byte) => byte.toRadixString(16)).join()}';
    } finally {
      await reader.close();
    }
  }

  /// Null when SQLite can't make sense of the file. Throws when it can't be
  /// read now, which says nothing about its content.
  Future<Database?> _openDamaged() async {
    final file = File(damagedPath);
    if (!await file.exists()) return null;
    await (await file.open()).close();
    try {
      final damaged = await _databaseFactory.openDatabase(
        damagedPath,
        options: OpenDatabaseOptions(readOnly: true, singleInstance: false),
      );
      try {
        await damaged.rawQuery('SELECT COUNT(*) AS n FROM sqlite_master');
        return damaged;
      } on DatabaseException catch (error) {
        await damaged.close();
        if (_transient.contains((error.getResultCode() ?? 0) & 0xFF)) rethrow;
        return null;
      }
    } on DatabaseException catch (error) {
      if (_transient.contains((error.getResultCode() ?? 0) & 0xFF)) rethrow;
      return null;
    }
  }

  /// Busy, locked, out of memory.
  static const Set<int> _transient = <int>{5, 6, 7};

  /// The tables of the new database the damaged one has too, those others
  /// refer to first.
  Future<List<_Table>> _tables(Database? damaged) async {
    final found = <String, _Table>{};
    for (final row in await _database.rawQuery(
      "SELECT name, sql FROM sqlite_master WHERE type = 'table' "
      "AND name NOT LIKE 'sqlite_%'",
    )) {
      final name = row['name']! as String;
      if (name == _stateTable || name == 'android_metadata') continue;
      final wanted = await _database.rawQuery('PRAGMA table_info($name)');
      final stored = damaged == null
          ? wanted
          : await damaged.rawQuery('PRAGMA table_info($name)');
      if (stored.isEmpty) continue;
      final available = <Object?>{for (final column in stored) column['name']};
      final columns = <_Column>[
        for (final column in wanted) _Column.fromInfo(column),
      ];
      final nullable = <String>{
        for (final column in columns)
          if (!column.isRequired && !column.isKey) column.name,
      };
      final links = <String>{};
      final looseLinks = <String>{};
      for (final link
          in await _database.rawQuery('PRAGMA foreign_key_list($name)')) {
        links.add(link['table']! as String);
        if (nullable.contains(link['from'])) {
          looseLinks.add(link['from']! as String);
        }
      }
      found[name] = _Table(
        name: name,
        columns: columns,
        stored: <_Column>[
          for (final column in stored) _Column.fromInfo(column),
        ],
        readable: <String>[
          for (final column in columns)
            if (available.contains(column.name)) column.name,
        ],
        links: links,
        looseLinks: looseLinks,
        hasRowId:
            !(row['sql']! as String).toUpperCase().contains('WITHOUT ROWID'),
      );
    }
    final ordered = <_Table>[];
    void add(_Table table) {
      if (ordered.contains(table)) return;
      for (final link in table.links) {
        final parent = found[link];
        if (parent != null && parent != table) add(parent);
      }
      table
        ..isDependent = table.links.any((link) => found[link]?.isLarge ?? false)
        ..isLarge = _largeTables.contains(table.name) || table.isDependent;
      ordered.add(table);
    }

    found.values.forEach(add);
    return ordered;
  }

  /// Tables with a row for every fix, or nearly. They, and the tables that
  /// refer to them, are copied in the background.
  static const Set<String> _largeTables = <String>{
    'track_points',
    'track_point_readings',
    'track_motion_evidence',
    'tracking_health_events',
    'derived_geometry_runs',
  };

  Future<void> _copyTable(
    Database damaged,
    Transaction? transaction,
    _Table table, {
    required int contextOffset,
    List<String>? trackIds,
    List<String> exceptTrackIds = const <String>[],
    int after = 0,
    Future<void> Function()? turn,
    Future<void> Function()? onDamage,
  }) async {
    if (!table.hasRowId) {
      return _copyByTrack(
        damaged,
        transaction,
        table,
        trackIds: trackIds,
        exceptTrackIds: exceptTrackIds,
        turn: turn,
      );
    }
    final routes = trackIds ?? exceptTrackIds;
    final named = trackIds != null || (routes.isNotEmpty && table.hasTrackId);
    // Android before 11 binds at most 999 values. More routes than that are
    // compared here, row by row: a statement that fails reads as damage.
    final listed =
        named && routes.length > _boundRoutes ? routes.toSet() : null;
    final marks = List<String>.filled(routes.length, '?').join(',');
    // The plus keeps SQLite from going through an index: a damaged page of it
    // would hide rows that are fine, and it would be read once per window.
    final filter = !named || listed != null
        ? null
        : trackIds != null
            ? '+track_id IN ($marks)'
            : '(track_id IS NULL OR track_id NOT IN ($marks))';
    bool isWanted(Map<String, Object?> row) {
      final route = row['track_id'];
      return trackIds != null
          ? listed!.contains(route)
          : route == null || !listed!.contains(route);
    }

    await _readAround(
      damaged,
      table: table.name,
      key: 'rowid',
      columns: table.readable,
      onDamage: onDamage,
      filter: filter,
      filterArguments: filter == null ? const <Object?>[] : routes,
      after: after,
      store: (found, last) async {
        final rows = listed == null ? found : found.where(isWanted).toList();
        await turn?.call();
        await _within(transaction, (executor) async {
          await _insert(executor, table, rows, contextOffset);
          if (transaction != null) return;
          await executor.update(
            _stateTable,
            <String, Object?>{'last_row': last},
            where: 'table_name = ?',
            whereArgs: <Object?>['$_slot${table.name}'],
          );
        });
      },
    );
  }

  /// A table without row IDs, whose key is a route and a sequence.
  Future<void> _copyByTrack(
    Database damaged,
    Transaction? transaction,
    _Table table, {
    required List<String>? trackIds,
    required List<String> exceptTrackIds,
    required Future<void> Function()? turn,
  }) async {
    final routes = trackIds ??
        <String>[
          for (final row in await _database.query(
            'tracks',
            columns: <String>['id'],
          ))
            if (!exceptTrackIds.contains(row['id'])) row['id']! as String,
        ];
    for (final trackId in routes) {
      await _readAround(
        damaged,
        table: table.name,
        key: 'sequence',
        columns: table.readable,
        scope: 'track_id = ?',
        scopeArguments: <Object?>[trackId],
        after: 0,
        store: (rows, _) async {
          await turn?.call();
          await _within(
            transaction,
            (executor) => _insert(executor, table, rows, 0),
          );
        },
      );
    }
  }

  Future<void> _within(
    Transaction? transaction,
    Future<void> Function(Transaction transaction) action,
  ) =>
      transaction == null
          ? _database.transaction<void>(action)
          : action(transaction);

  Future<void> _insert(
    Transaction transaction,
    _Table table,
    List<Map<String, Object?>> rows,
    int contextOffset,
  ) async {
    final hasOldTexts = await _schema < 21;
    final values = <Map<String, Object?>>[
      for (final row in rows)
        if (_restored(
          table,
          hasOldTexts ? _withoutErrorTexts(table.name, row) : row,
          contextOffset,
        )
            case final restored?)
          restored,
    ];
    if (values.isEmpty) return;
    if (table.name == 'track_points') await _segmentsFor(transaction, values);
    final batch = transaction.batch();
    for (final row in values) {
      batch.insert(table.name, row,
          conflictAlgorithm: ConflictAlgorithm.ignore);
    }
    final results = await batch.commit(continueOnError: true);
    if (table.looseLinks.isEmpty) return;
    // Refused because a row it refers to could not be read. A stop whose
    // arrival fix is gone is still a stop.
    final again = transaction.batch();
    var refused = 0;
    for (var index = 0; index < results.length; index += 1) {
      if (results[index] is! DatabaseException) continue;
      refused += 1;
      again.insert(
        table.name,
        <String, Object?>{
          ...values[index],
          for (final column in table.looseLinks)
            if (_looseLinks.contains(column)) column: null,
        },
        conflictAlgorithm: ConflictAlgorithm.ignore,
      );
    }
    if (refused > 0) await again.commit(noResult: true, continueOnError: true);
  }

  /// Adds the segments of [fixes] whose own rows were lost, so that the fixes
  /// have a place to go.
  static Future<void> _segmentsFor(
    Transaction transaction,
    List<Map<String, Object?>> fixes,
  ) async {
    final segments = <Object?, Map<String, Object?>>{};
    for (final fix in fixes) {
      segments[fix['segment_id']] ??= fix;
    }
    for (final MapEntry(key: segmentId, value: first) in segments.entries) {
      await transaction.rawInsert(
        '''
        INSERT INTO track_segments (
          id, track_id, segment_number, status, started_at, pause_reason,
          created_at, updated_at
        )
        SELECT ?, id, 1 + COALESCE((
          SELECT MAX(segment_number) FROM track_segments
          WHERE track_id = tracks.id
        ), 0), ?, ?, ?, ?, ?
        FROM tracks WHERE id = ? AND NOT EXISTS (
          SELECT 1 FROM track_segments WHERE id = ?
        )
        ''',
        <Object?>[
          segmentId,
          TrackStatus.completed.name,
          first['captured_at'],
          _restoredSegment,
          first['persisted_at'],
          first['persisted_at'],
          first['track_id'],
          segmentId,
        ],
      );
    }
  }

  static const Set<String> _looseLinks = <String>{
    'configuration_epoch_id',
    'arrival_point_id',
    'departure_point_id',
    'before_point_id',
    'after_point_id',
  };

  /// The schema the damaged file was written with, from its first page. One
  /// that page does not tell counts as the oldest.
  late final Future<int> _schema = () async {
    try {
      final file = await File(damagedPath).open();
      try {
        await file.setPosition(60);
        final bytes = await file.read(4);
        if (bytes.length < 4) return 0;
        final version = ByteData.sublistView(bytes).getUint32(0);
        return version > _newestSchema ? 0 : version;
      } finally {
        await file.close();
      }
    } on FileSystemException {
      return 0;
    }
  }();

  /// Above any schema this package will write: a number from a page that
  /// was overwritten.
  static const _newestSchema = 100000;

  /// Versions before schema 21 stored the text of an error, which can name
  /// an account, a server or a position. The upgrade removes it
  /// ([RouteStorageStore.clearOldErrorTexts]); a file that is read here
  /// never went through the upgrade.
  static Map<String, Object?> _withoutErrorTexts(
    String table,
    Map<String, Object?> row,
  ) {
    switch (table) {
      case 'track_points' when row['last_sync_error'] != null:
        return <String, Object?>{...row, 'last_sync_error': null};
      case 'upload_outbox' || 'trip_upload_outbox'
          when row['last_error'] != null:
        return <String, Object?>{...row, 'last_error': null};
      case 'tracking_health_events':
        final details = row['details_json'];
        if (details is String &&
            (details.contains('"error":') || details.contains('"message":'))) {
          return <String, Object?>{...row, 'details_json': null};
        }
    }
    return row;
  }

  /// Before schema 20, aborting a route left its Trip active for ever. The
  /// upgrade ends a Trip whose every day was aborted and suspends one with a
  /// recorded day; the same here, for the rows of [small].
  static void _closeTripsOfAbortedRoutes(
    Map<String, List<Map<String, Object?>>> small,
  ) {
    final trips = small['trips'];
    final legs = small['trip_legs'];
    final tracks = small['tracks'];
    if (trips == null || legs == null || tracks == null) return;
    final status = <Object?, Object?>{
      for (final track in tracks) track['id']: track['status'],
    };
    for (var index = 0; index < trips.length; index += 1) {
      final trip = trips[index];
      if (trip['status'] != 'active' && trip['status'] != 'suspended') continue;
      if (status[trip['current_leg_track_id']] != 'failed') continue;
      final recorded = legs.any(
        (leg) =>
            leg['trip_id'] == trip['id'] &&
            status[leg['track_id']] == 'completed',
      );
      trips[index] = <String, Object?>{
        ...trip,
        'status': recorded ? 'suspended' : 'failed',
        'suspended_at': recorded ? trip['updated_at'] : null,
        'ended_at': recorded ? null : trip['updated_at'],
      };
    }
  }

  /// [row] as the new database stores it, or null when what a damaged page
  /// gave cannot be a fix.
  static Map<String, Object?>? _restored(
    _Table table,
    Map<String, Object?> row,
    int contextOffset,
  ) {
    switch (table.name) {
      case 'track_points':
        final latitude = row['latitude'];
        final longitude = row['longitude'];
        final capturedAt = row['captured_at'];
        if (latitude is! num ||
            longitude is! num ||
            !(latitude.abs() <= 90) ||
            !(longitude.abs() <= 180) ||
            row['sequence'] is! int ||
            capturedAt is! String ||
            DateTime.tryParse(capturedAt) == null) {
          return null;
        }
        final context = row['context_id'];
        if (contextOffset == 0 || context is! int) return row;
        return <String, Object?>{...row, 'context_id': context + contextOffset};
      case 'capture_contexts' when contextOffset > 0:
        final id = row['id'];
        if (id is! int) return null;
        return <String, Object?>{...row, 'id': id + contextOffset};
      case 'derived_geometry_chunks' when row['points'] is! Uint8List:
        return null;
      case 'tracks':
        return <String, Object?>{
          ...row,
          // It can go on in another page, where SQLite does not see damage.
          if (!_isJson(row['configuration_json'])) 'configuration_json': '{}',
          'session_control_token': row['session_control_token'] ??
              const Uuid().v4().replaceAll('-', ''),
        };
      case 'tracking_configuration_epochs'
          when !_isJson(row['resolved_configuration_json']):
        return null;
    }
    return row;
  }

  static bool _isJson(Object? value) {
    if (value is! String) return false;
    try {
      jsonDecode(value);
      return true;
    } on FormatException {
      return false;
    }
  }

  /// Hands [store] the rows of [table] in the order of [key], going around
  /// those on pages SQLite cannot read, with the key it is done with.
  static Future<void> _readAround(
    Database damaged, {
    required String table,
    required String key,
    required List<String> columns,
    required int after,
    required Future<void> Function(List<Map<String, Object?>> rows, int last)
        store,
    Future<void> Function()? onDamage,
    String? scope,
    List<Object?> scopeArguments = const <Object?>[],
    String? filter,
    List<Object?> filterArguments = const <Object?>[],
  }) async {
    final within = scope == null ? '' : '$scope AND ';
    Future<int?> next(int position) async {
      final int? found;
      try {
        found = ((await damaged.rawQuery(
          'SELECT MIN($key) AS next FROM $table WHERE $within$key > ?',
          <Object?>[...scopeArguments, position],
        ))
                .single['next'] as num?)
            ?.toInt();
      } on DatabaseException {
        throw const _Unreadable();
      }
      // A page that was written only in part can name a row that lies before:
      // SQLite trusts the order of a table and reports nothing. Going back
      // would read the same rows for ever.
      if (found != null && found <= position) throw const _Unreadable();
      return found;
    }

    var position = after;
    while (true) {
      final int? found;
      try {
        found = await next(position);
      } on _Unreadable {
        await onDamage?.call();
        final readable = await _nextReadable(next, position);
        if (readable == null) return;
        position = readable - 1;
        continue;
      }
      if (found == null) return;
      position = found - 1;
      var size = _window;
      List<Map<String, Object?>>? rows;
      while (rows == null) {
        try {
          rows = await damaged.rawQuery(
            'SELECT ${columns.join(', ')} FROM $table '
            'WHERE $within$key > ? AND $key <= ?'
            '${filter == null ? '' : ' AND $filter'} ORDER BY $key',
            <Object?>[
              ...scopeArguments,
              position,
              _upTo(position, size),
              ...filterArguments,
            ],
          );
        } on DatabaseException {
          if (size == 1) {
            await onDamage?.call();
            break;
          }
          size = size ~/ 4 + 1;
          if (size == 2) size = 1;
        }
      }
      final last = _upTo(position, size);
      if (rows != null) await store(rows, last);
      // No key lies behind the largest number. Counting on from it would
      // start over at the first row, for ever.
      if (last == _largestKey) return;
      position = last;
    }
  }

  /// A damaged page can give a key near it.
  static const int _largestKey = 0x7fffffffffffffff;

  /// [position] plus [step], and the largest key instead of a number that
  /// has wrapped around.
  static int _upTo(int position, int step) =>
      position > _largestKey - step ? _largestKey : position + step;

  /// The first key after [position] that lies behind the damaged pages, or
  /// null when the table ends in them.
  static Future<int?> _nextReadable(
    Future<int?> Function(int position) next,
    int position,
  ) async {
    var unreadable = 0;
    var step = 1;
    int? found;
    while (true) {
      // Nothing lies behind the largest key.
      if (position > _largestKey - step) return null;
      try {
        found = await next(position + step);
        break;
      } on _Unreadable {
        unreadable = step;
        step *= 2;
        if (step > 1 << 40) return null;
      }
    }
    while (step - unreadable > 1) {
      final middle = unreadable + (step - unreadable) ~/ 2;
      try {
        found = await next(position + middle);
        step = middle;
      } on _Unreadable {
        unreadable = middle;
      }
    }
    return found;
  }
}

/// SQLite could not say which row comes next, or named one that cannot be it.
final class _Unreadable implements Exception {
  const _Unreadable();
}

final class _Table {
  _Table({
    required this.name,
    required this.columns,
    required this.stored,
    required this.readable,
    required this.links,
    required this.looseLinks,
    required this.hasRowId,
  });

  final String name;

  /// The columns of the new database.
  final List<_Column> columns;

  /// Those of the damaged one, in the order of a row's values. An old version
  /// may have added them in another order.
  final List<_Column> stored;

  /// Those the damaged database has as well.
  final List<String> readable;

  /// The tables its rows refer to.
  final Set<String> links;

  /// Columns that refer to a row and may be empty.
  final Set<String> looseLinks;
  final bool hasRowId;

  /// Has a row for every fix, or nearly, or refers to such a table.
  late final bool isLarge;

  /// Refers to a table that [isLarge].
  late final bool isDependent;

  late final bool hasTrackId =
      columns.any((column) => column.name == 'track_id');

  String keyOf(Map<String, Object?> row) => <Object?>[
        for (final column in columns)
          if (column.isKey) row[column.name],
      ].join('|');

  /// The values of [row] by column when it can be a row of this table.
  Map<String, Object?>? fit(PageRow row) {
    final values = row.values;
    if (!hasRowId || values.length > stored.length) return null;
    final result = <String, Object?>{};
    for (final (index, column) in stored.indexed) {
      if (index >= values.length) {
        if (column.isRequired && !column.hasDefault) return null;
        continue;
      }
      // SQLite leaves a key that is the row ID empty.
      final value = values[index] ??
          (column.isKey && column.type == 'INTEGER' ? row.rowId : null);
      if (!column.accepts(value)) return null;
      if (readable.contains(column.name)) result[column.name] = value;
    }
    return result;
  }
}

final class _Column {
  _Column.fromInfo(Map<String, Object?> info)
      : name = info['name']! as String,
        type = (info['type']! as String).toUpperCase(),
        isKey = info['pk'] != 0,
        isRequired = info['notnull'] != 0,
        hasDefault = info['dflt_value'] != null;

  final String name;
  final String type;
  final bool isKey;
  final bool isRequired;
  final bool hasDefault;

  late final bool _isTime = type == 'TEXT' && name.endsWith('_at');

  bool accepts(Object? value) => switch (value) {
        null => !isRequired && !isKey,
        final int _ => type == 'INTEGER' || type == 'REAL',
        final double number => type == 'REAL' && number.isFinite,
        final String text when _isTime => DateTime.tryParse(text) != null,
        final String text => type == 'TEXT' && !text.contains('\u{FFFD}'),
        final Uint8List _ => type == 'BLOB',
        _ => false,
      };
}
