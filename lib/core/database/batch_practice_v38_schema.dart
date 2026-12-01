import 'sqflite_runtime.dart';

const batchPracticeSchemaVersion = 38;
const batchPracticeQuestionLimit = 40;

const _sessions = '''CREATE TABLE batch_practice_sessions (
  id TEXT PRIMARY KEY NOT NULL CHECK(typeof(id) = 'text' AND length(id) > 0),
  bank TEXT NOT NULL CHECK(typeof(bank) = 'text'),
  filter_type INTEGER NOT NULL CHECK(filter_type IN (-1,0,1,2,3)),
  strategy TEXT NOT NULL CHECK(strategy IN ('smart','mixed','self')),
  manual_rating INTEGER NOT NULL CHECK(manual_rating IN (0,1)),
  phase TEXT NOT NULL DEFAULT 'answering' CHECK(phase IN ('answering','review','completed')),
  current_index INTEGER NOT NULL DEFAULT 0 CHECK(typeof(current_index) = 'integer' AND current_index BETWEEN 0 AND 39),
  revision INTEGER NOT NULL DEFAULT 1 CHECK(typeof(revision) = 'integer' AND revision > 0),
  UNIQUE(bank,filter_type)
)''';

const _items = '''CREATE TABLE batch_practice_items (
  id TEXT PRIMARY KEY NOT NULL CHECK(typeof(id) = 'text' AND length(id) > 0),
  session_id TEXT NOT NULL REFERENCES batch_practice_sessions(id) ON DELETE CASCADE,
  position INTEGER NOT NULL CHECK(typeof(position) = 'integer' AND position BETWEEN 0 AND 39),
  question_id TEXT NOT NULL CHECK(typeof(question_id) = 'text' AND length(question_id) > 0),
  fingerprint TEXT NOT NULL CHECK(typeof(fingerprint) = 'text' AND length(fingerprint) = 64 AND fingerprint NOT GLOB '*[^0-9a-f]*'),
  modality TEXT NOT NULL CHECK(modality IN ('text','choice')),
  payload TEXT CHECK(payload IS NULL OR typeof(payload) = 'text'),
  answered_at INTEGER NOT NULL DEFAULT 0 CHECK(typeof(answered_at) = 'integer' AND answered_at >= 0),
  invalid INTEGER NOT NULL DEFAULT 0 CHECK(invalid IN (0,1)),
  original TEXT NOT NULL DEFAULT 'none' CHECK(original IN ('none','correct','incorrect','partial','failed')),
  feedback TEXT NOT NULL DEFAULT '' CHECK(typeof(feedback) = 'text' AND length(feedback) <= 2048),
  final_correct INTEGER CHECK(final_correct IN (0,1)),
  manual_grade INTEGER CHECK(manual_grade IN (1,2,3,4)),
  ai_state TEXT NOT NULL DEFAULT 'none' CHECK(ai_state IN ('none','pending','sending','failed','done')),
  ticket TEXT CHECK(ticket IS NULL OR (typeof(ticket) = 'text' AND length(ticket) = 36
    AND substr(ticket,9,1) = '-' AND substr(ticket,14,1) = '-' AND substr(ticket,19,1) = '-' AND substr(ticket,24,1) = '-'
    AND length(replace(ticket,'-','')) = 32 AND lower(replace(ticket,'-','')) NOT GLOB '*[^0-9a-f]*')),
  CHECK((ai_state = 'sending') = (ticket IS NOT NULL)),
  CHECK(payload IS NOT NULL OR (answered_at = 0 AND original = 'none' AND feedback = '' AND final_correct IS NULL AND manual_grade IS NULL AND ai_state = 'none')),
  UNIQUE(session_id,position),
  UNIQUE(session_id,question_id)
)''';

Future<void> createBatchPracticeSchema(DatabaseExecutor db) async {
  for (final ddl in [_sessions, _items]) {
    await db.execute(
        ddl.replaceFirst('CREATE TABLE ', 'CREATE TABLE IF NOT EXISTS '));
  }
  await validateBatchPracticeSchema(db);
  // Reset-version compatibility fixtures may already contain the empty DDL.
  // A pre-v38 source cannot legitimately own batch practice data.
  for (final table in ['batch_practice_sessions', 'batch_practice_items']) {
    if ((await db.query(table, columns: ['id'], limit: 1)).isNotEmpty) {
      throw const FormatException(
          'Unexpected batch practice data in migration');
    }
  }
}

Future<void> validateBatchPracticeSchema(DatabaseExecutor db) async {
  for (final entry in const {
    'batch_practice_sessions': _sessions,
    'batch_practice_items': _items,
  }.entries) {
    final rows = await db.query('sqlite_master',
        columns: ['sql'],
        where: 'type = ? AND name = ?',
        whereArgs: ['table', entry.key]);
    if (rows.length != 1 || rows.single['sql'] != entry.value) {
      throw const FormatException('Invalid batch practice schema');
    }
  }
  final extras = await db.rawQuery('''
    SELECT 1 FROM sqlite_master
    WHERE tbl_name IN ('batch_practice_sessions','batch_practice_items')
      AND (type = 'trigger' OR (type = 'index' AND sql IS NOT NULL))
    LIMIT 1''');
  if (extras.isNotEmpty) {
    throw const FormatException('Invalid batch practice schema objects');
  }
}
