import 'sqflite_runtime.dart';

/// Compare only on the same open connection. Together these counters cover
/// local writes and commits by other connections while an authority reads.
Future<(int, int)> readSqliteChangeRevision(Transaction txn) async {
  final local = (await txn.rawQuery('SELECT total_changes() AS n')).single;
  final external = (await txn.rawQuery('PRAGMA data_version')).single;
  return (local['n'] as int, external['data_version'] as int);
}
