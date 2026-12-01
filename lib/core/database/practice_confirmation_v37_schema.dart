import '../../data/persistence/practice_confirmation_codec.dart';
import 'sqflite_runtime.dart';

const practiceConfirmationSchemaVersion = 37;

const _tables = {
  'practice_pending': '''CREATE TABLE practice_pending (
    id TEXT PRIMARY KEY NOT NULL,
    bank TEXT NOT NULL,
    filter_type INTEGER NOT NULL,
    question_id TEXT NOT NULL REFERENCES questions(id) ON DELETE CASCADE,
    fingerprint TEXT NOT NULL,
    revision INTEGER NOT NULL CHECK(revision > 0),
    payload TEXT,
    modality TEXT NOT NULL CHECK(modality IN ('text','choice')),
    strategy TEXT NOT NULL CHECK(strategy IN ('smart','mixed','self')),
    revealed INTEGER NOT NULL CHECK(revealed IN (0,1)),
    original TEXT NOT NULL CHECK(original IN ('none','correct','incorrect','partial','failed')),
    feedback TEXT NOT NULL CHECK(length(feedback) <= 2048),
    final_correct INTEGER CHECK(final_correct IN (0,1)),
    answered_at INTEGER NOT NULL CHECK(answered_at >= 0),
    duration_ms INTEGER CHECK(duration_ms BETWEEN 0 AND 86400000),
    CHECK(revealed = 0 OR payload IS NOT NULL),
    CHECK(revealed = 1 OR (final_correct IS NULL AND original = 'none')),
    UNIQUE(bank,filter_type)
  )''',
  'practice_confirmations': '''CREATE TABLE practice_confirmations (
    attempt_id TEXT PRIMARY KEY NOT NULL REFERENCES answer_attempts(attempt_id) ON DELETE CASCADE,
    revision INTEGER NOT NULL CHECK(revision > 0),
    strategy TEXT NOT NULL CHECK(strategy IN ('smart','mixed','self')),
    original TEXT NOT NULL CHECK(original IN ('none','correct','incorrect','partial','failed')),
    feedback TEXT NOT NULL CHECK(length(feedback) <= 2048),
    grade INTEGER NOT NULL CHECK(grade BETWEEN 1 AND 4)
  )''',
};

Future<void> createPracticeConfirmationSchema(DatabaseExecutor db) async {
  await db.execute(
      'CREATE TABLE IF NOT EXISTS app_settings (key TEXT PRIMARY KEY, value TEXT)');
  for (final ddl in _tables.values) {
    await db.execute(
        ddl.replaceFirst('CREATE TABLE ', 'CREATE TABLE IF NOT EXISTS '));
  }
  await validatePracticeConfirmationSchema(db);
}

Future<void> validatePracticeConfirmationSchema(DatabaseExecutor db) async {
  for (final entry in _tables.entries) {
    final rows = await db.query('sqlite_master',
        columns: ['sql'],
        where: 'type = ? AND name = ?',
        whereArgs: ['table', entry.key]);
    if (rows.length != 1 || rows.single['sql'] != entry.value) {
      throw const FormatException('Invalid practice confirmation schema.');
    }
  }
}

/// Portable snapshots must be readable by the same decoders as live practice.
Future<void> validatePracticeConfirmationData(DatabaseExecutor db) async {
  final settings = await db.query('app_settings',
      columns: ['value'], where: 'key=?', whereArgs: [practicePreferencesKey]);
  if (settings.isNotEmpty) decodePracticePreferences(settings.single['value']);
  String? lastId;
  while (true) {
    final rows = await db.query('practice_pending',
        orderBy: 'id',
        limit: 64,
        where: lastId == null ? null : 'id > ?',
        whereArgs: lastId == null ? null : [lastId]);
    for (final row in rows) {
      lastId = decodePendingPracticeAnswer(row).id;
    }
    if (rows.length < 64) return;
  }
}
