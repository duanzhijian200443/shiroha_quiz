import 'sqflite_runtime.dart';

const snapshotReceiptSchemaVersion = 39;
const snapshotReceiptTable = 'snapshot_receipts';

const _ddl = '''CREATE TABLE snapshot_receipts (
  task_id TEXT PRIMARY KEY NOT NULL CHECK(length(task_id) BETWEEN 1 AND 128),
  package_id TEXT NOT NULL CHECK(length(package_id) BETWEEN 1 AND 64),
  bank_name TEXT NOT NULL CHECK(length(bank_name) > 0),
  fingerprint TEXT NOT NULL CHECK(length(fingerprint) = 64 AND fingerprint NOT GLOB '*[^0-9a-f]*'),
  witness TEXT NOT NULL CHECK(typeof(witness) = 'text' AND length(CAST(witness AS BLOB)) BETWEEN 1 AND 65536),
  state TEXT NOT NULL CHECK(state IN ('pending','imported','rejected')),
  item_count INTEGER NOT NULL CHECK(typeof(item_count) = 'integer' AND item_count BETWEEN 1 AND 50),
  terminal_revision INTEGER CHECK(terminal_revision IS NULL OR (typeof(terminal_revision) = 'integer' AND terminal_revision > 0)),
  set_id TEXT CHECK(set_id IS NULL OR length(set_id) BETWEEN 1 AND 128),
  mapping TEXT CHECK(mapping IS NULL OR (typeof(mapping) = 'text' AND length(CAST(mapping AS BLOB)) BETWEEN 2 AND 32768)),
  UNIQUE(package_id,bank_name),
  CHECK((state = 'pending' AND terminal_revision IS NULL AND set_id IS NULL AND mapping IS NULL)
     OR (state = 'imported' AND terminal_revision IS NOT NULL AND set_id IS NOT NULL AND mapping IS NOT NULL)
     OR (state = 'rejected' AND terminal_revision IS NOT NULL AND set_id IS NULL AND (mapping IS NULL OR mapping = '{}')))
)''';

Future<void> createSnapshotReceiptSchema(DatabaseExecutor db) async {
  await db.execute(
      _ddl.replaceFirst('CREATE TABLE ', 'CREATE TABLE IF NOT EXISTS '));
  await validateSnapshotReceiptSchema(db);
  if ((await db.query(snapshotReceiptTable, columns: ['task_id'], limit: 1))
      .isNotEmpty) {
    throw const FormatException('Unexpected pre-v39 snapshot receipt');
  }
}

Future<void> validateSnapshotReceiptSchema(DatabaseExecutor db) async {
  final objects = await db.query('sqlite_master',
      columns: ['type', 'sql'],
      where: 'tbl_name = ? AND sql IS NOT NULL',
      whereArgs: [snapshotReceiptTable]);
  if (objects.length != 1 ||
      objects.single['type'] != 'table' ||
      objects.single['sql'] != _ddl) {
    throw const FormatException('Invalid snapshot receipt schema');
  }
}
