import 'package:sqflite/sqflite.dart';

/// Rows as SQLite returns them.
typedef SqliteRows = List<Map<String, Object?>>;

/// A read that can be sent on its own or together with others.
///
/// Every read on its own is a trip to the phone's side of sqflite and back,
/// which takes longer than the read itself.
final class SqliteQuestion {
  const SqliteQuestion(this.sql, [this.arguments = const <Object?>[]]);

  final String sql;
  final List<Object?> arguments;

  Future<SqliteRows> ask(DatabaseExecutor database) =>
      database.rawQuery(sql, arguments);

  /// The answers to [questions], in their order, after [writes] were made.
  static Future<List<SqliteRows>> askAll(
    DatabaseExecutor database,
    List<SqliteQuestion> questions, {
    Batch? writes,
  }) async {
    if (questions.isEmpty) return const <SqliteRows>[];
    final batch = writes ?? database.batch();
    for (final question in questions) {
      batch.rawQuery(question.sql, question.arguments);
    }
    final results = await batch.commit();
    return <SqliteRows>[
      for (final result in results.skip(results.length - questions.length))
        (result! as List<Object?>).cast<Map<String, Object?>>(),
    ];
  }
}
