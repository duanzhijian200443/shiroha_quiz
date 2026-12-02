import 'dart:convert';

import '../../data/persistence/practice_confirmation_codec.dart';
import 'batch_practice_v38_schema.dart' as legacy;
import 'sqflite_runtime.dart';

const formalPracticeSchemaVersion = 40;

const _sessions = '''CREATE TABLE batch_practice_sessions (
  id TEXT PRIMARY KEY NOT NULL CHECK(typeof(id) = 'text' AND length(id) > 0),
  bank TEXT NOT NULL CHECK(typeof(bank) = 'text'),
  origin_key TEXT NOT NULL CHECK(typeof(origin_key) = 'text' AND length(origin_key) > 0),
  mode TEXT NOT NULL DEFAULT 'batch' CHECK(mode IN ('immediate','batch')),
  session_kind TEXT NOT NULL DEFAULT 'normal' CHECK(session_kind IN ('normal','focused')),
  filter_type INTEGER NOT NULL CHECK(filter_type IN (-1,0,1,2,3)),
  strategy TEXT NOT NULL CHECK(strategy IN ('smart','mixed','self')),
  manual_rating INTEGER NOT NULL CHECK(manual_rating IN (0,1)),
  phase TEXT NOT NULL DEFAULT 'answering' CHECK(phase IN ('answering','review','completed')),
  current_index INTEGER NOT NULL DEFAULT 0 CHECK(typeof(current_index) = 'integer' AND current_index >= 0),
  revision INTEGER NOT NULL DEFAULT 1 CHECK(typeof(revision) = 'integer' AND revision > 0),
  UNIQUE(origin_key,mode)
)''';

const _items = '''CREATE TABLE batch_practice_items (
  id TEXT PRIMARY KEY NOT NULL CHECK(typeof(id) = 'text' AND length(id) > 0),
  session_id TEXT NOT NULL REFERENCES batch_practice_sessions(id) ON DELETE CASCADE,
  position INTEGER NOT NULL CHECK(typeof(position) = 'integer' AND position >= 0),
  question_id TEXT NOT NULL CHECK(typeof(question_id) = 'text' AND length(question_id) > 0),
  fingerprint TEXT NOT NULL CHECK(typeof(fingerprint) = 'text' AND length(fingerprint) = 64 AND fingerprint NOT GLOB '*[^0-9a-f]*'),
  modality TEXT NOT NULL CHECK(modality IN ('text','choice','image')),
  payload TEXT CHECK(payload IS NULL OR typeof(payload) = 'text'),
  answered_at INTEGER NOT NULL DEFAULT 0 CHECK(typeof(answered_at) = 'integer' AND answered_at >= 0),
  revealed INTEGER NOT NULL DEFAULT 0 CHECK(revealed IN (0,1)),
  settled INTEGER NOT NULL DEFAULT 0 CHECK(settled IN (0,1)),
  duration_ms INTEGER CHECK(duration_ms BETWEEN 0 AND 86400000),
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
  UNIQUE(session_id,position)
)''';

Future<void> createFormalPracticeSchema(DatabaseExecutor db) async {
  await db.execute(_sessions);
  await db.execute(_items);
  await validateFormalPracticeSchema(db);
}

/// Keeps legacy batch and immediate drafts in separate mode slots. No learning
/// fact is replayed by migration; original presentation identities are retained.
Future<void> migrateFormalPracticeToV40(DatabaseExecutor db,
    {required int oldVersion}) async {
  final tables = await db.query('sqlite_master',
      columns: ['sql'],
      where: "type='table' AND name='batch_practice_sessions'");
  if (tables.isNotEmpty && tables.single['sql'] == _sessions) {
    if ((await db.query('batch_practice_sessions', columns: ['id'], limit: 1))
        .isNotEmpty) {
      throw const FormatException(
          'Unexpected formal practice data in pre-v40 source');
    }
    await validateFormalPracticeSchema(db);
    return;
  }
  if (tables.isEmpty && oldVersion < legacy.batchPracticeSchemaVersion) {
    await legacy.createBatchPracticeSchema(db);
  }
  await legacy.validateBatchPracticeSchema(db);
  if (oldVersion < legacy.batchPracticeSchemaVersion) {
    for (final table in ['batch_practice_sessions', 'batch_practice_items']) {
      if ((await db.query(table, columns: ['id'], limit: 1)).isNotEmpty) {
        throw const FormatException(
            'Unexpected batch practice data in pre-v38 source');
      }
    }
  }
  await db.execute(
      'ALTER TABLE batch_practice_sessions RENAME TO legacy_batch_sessions');
  await db
      .execute('ALTER TABLE batch_practice_items RENAME TO legacy_batch_items');
  await createFormalPracticeSchema(db);
  for (final row in await db.query('legacy_batch_sessions')) {
    await db.insert('batch_practice_sessions', {
      ...row,
      'origin_key': jsonEncode(['bank', row['bank'], row['filter_type']]),
      'mode': 'batch',
      'session_kind': 'normal',
    });
  }
  await db.execute('''INSERT INTO batch_practice_items
    (id,session_id,position,question_id,fingerprint,modality,payload,answered_at,
     invalid,original,feedback,final_correct,manual_grade,ai_state,ticket,revealed,settled)
    SELECT i.id,i.session_id,i.position,i.question_id,i.fingerprint,i.modality,i.payload,i.answered_at,
     i.invalid,i.original,i.feedback,i.final_correct,i.manual_grade,i.ai_state,i.ticket,
     CASE WHEN s.phase='answering' THEN 0 ELSE 1 END,
     CASE WHEN s.phase='completed' THEN 1 ELSE 0 END
    FROM legacy_batch_items i JOIN legacy_batch_sessions s ON s.id=i.session_id''');
  await db.execute('DROP TABLE legacy_batch_items');
  await db.execute('DROP TABLE legacy_batch_sessions');
  final preferences = await db.query('app_settings',
      columns: ['value'], where: 'key=?', whereArgs: [practicePreferencesKey]);
  final manualRating = preferences.isNotEmpty &&
      decodePracticePreferences(preferences.single['value']).manualRating;
  for (final row in await db.query('practice_pending')) {
    final id = 'legacy-immediate:${row['id']}';
    await db.insert('batch_practice_sessions', {
      'id': id,
      'bank': row['bank'],
      'filter_type': row['filter_type'],
      'origin_key': jsonEncode(['bank', row['bank'], row['filter_type']]),
      'mode': 'immediate',
      'session_kind': 'normal',
      'strategy': row['strategy'],
      'manual_rating': manualRating ? 1 : 0,
      'revision': row['revision'],
    });
    await db.insert('batch_practice_items', {
      for (final key in [
        'id',
        'question_id',
        'fingerprint',
        'modality',
        'payload',
        'answered_at',
        'duration_ms',
        'revealed',
        'original',
        'feedback',
        'final_correct'
      ])
        key: row[key],
      'session_id': id,
      'position': 0,
    });
  }
  await db.delete('practice_pending');
  await validateFormalPracticeSchema(db);
}

Future<void> validateFormalPracticeSchema(DatabaseExecutor db) async {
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
