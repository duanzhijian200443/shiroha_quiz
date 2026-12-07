import 'dart:convert';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';

const r5aStorageHashExceptions = {
  'lib/core/database/database_helper.dart',
  'lib/data/repositories/backup_snapshot_repository.dart',
};

/// Undo subsequent B0 amendments before checking the historical storage owners.
String retainedR4StorageSource(String path, String source) {
  source = retainedPreB0RecoverySource(path, source);
  if (!r5aStorageHashExceptions.contains(path)) return source;
  if (path == 'lib/core/database/database_helper.dart') {
    const writable = 'onOpen: _onWritableOpen,';
    expect(source.split(writable).length - 1, 4);
    source = source.replaceAll(writable, 'onOpen: _onGeneratedProposalOpen,');
    const original = '  Future<void> _onGeneratedProposalOpen(Database db)';
    const withIndex = '''  Future<void> _onWritableOpen(Database db) async {
    await _onGeneratedProposalOpen(db);
    try {
      await db.execute("""
        CREATE INDEX IF NOT EXISTS idx_questions_bank_page
        ON questions(bank_name, created_at, COALESCE(id, '')) WHERE bank_name <> ''
      """);
    } on DatabaseException catch (error) {
      // BUSY (5), LOCKED (6) and FULL (13) defer this optional index to the
      // next writable open. Extended codes keep their primary code in byte 0.
      final code = (error.getResultCode() ?? 0) & 0xff;
      if (code != 5 && code != 6 && code != 13) rethrow;
    }
  }

$original''';
    expect(source.split(withIndex).length - 1, 1);
    source = source.replaceFirst(withIndex, original);
  }
  source = _retainedV39Source(path, source);
  final fixtures = jsonDecode(
      File('test/application/modules/fixtures/r5a_storage_additions.json')
          .readAsStringSync()) as Map;
  expect(fixtures.keys.toSet(), r5aStorageHashExceptions);
  final operations = fixtures[path] as List;
  expect(operations, isNotEmpty);
  for (final raw in operations.reversed) {
    final op = raw as Map;
    expect(op.keys.toSet(), {'before', 'after', 'count'});
    final before = op['before'] as String;
    final after = op['after'] as String;
    final count = op['count'] as int;
    expect(before, isNotEmpty);
    expect(after, isNotEmpty);
    expect(count, greaterThan(0));
    final version = path == 'lib/core/database/database_helper.dart' &&
        ((before == 'static const int _dbVersion = importTaskSchemaVersion;' &&
                after ==
                    'static const int _dbVersion = generatedProposalSchemaVersion;') ||
            (before ==
                    'static const int _dbVersion = generatedProposalSchemaVersion;' &&
                after ==
                    'static const int _dbVersion = externalAuthorizationSchemaVersion;') ||
            (before ==
                    'static const int _dbVersion = externalAuthorizationSchemaVersion;' &&
                after ==
                    'static const int _dbVersion = generatedProposalOriginSchemaVersion;') ||
            (before ==
                    'static const int _dbVersion = generatedProposalOriginSchemaVersion;' &&
                after ==
                    'static const int _dbVersion = externalAccessSchemaVersion;') ||
            (before ==
                    'static const int _dbVersion = externalAccessSchemaVersion;' &&
                after ==
                    'static const int _dbVersion = externalStudyStatisticsSchemaVersion;') ||
            (before ==
                    'static const int _dbVersion = externalStudyStatisticsSchemaVersion;' &&
                after ==
                    'static const int _dbVersion = practiceConfirmationSchemaVersion;') ||
            (before ==
                    'static const int _dbVersion = practiceConfirmationSchemaVersion;' &&
                after ==
                    'static const int _dbVersion = batchPracticeSchemaVersion;') ||
            (before ==
                    'static const int _dbVersion = batchPracticeSchemaVersion;' &&
                after ==
                    'static const int _dbVersion = snapshotReceiptSchemaVersion;'));
    if (!version) {
      expect(after.length, greaterThan(before.length));
      expect(after.split(before).length - 1, 1,
          reason: 'Only exact additions may be projected away');
    } else {
      expect(count, 1);
    }
    expect(source.split(after).length - 1, count,
        reason: 'Missing/duplicated R5A storage addition: $path');
    source = source.replaceAll(after, before);
  }
  return source;
}

/// Reverse only the reviewed B0 repair before checking the historical hashes.
String retainedPreB0RecoverySource(String path, String source) {
  const owners = {
    'lib/data/repositories/backup_snapshot_repository.dart',
    'lib/services/backup/backup_restore_runtime.dart',
  };
  if (!owners.contains(path)) return source;
  final amendments = jsonDecode(
      File('test/application/modules/fixtures/b0_recovery_amendments.json')
          .readAsStringSync()) as Map;
  expect(amendments.keys.toSet(), owners);
  for (final op in (amendments[path] as List).reversed.cast<Map>()) {
    final after = op['after'] as String;
    final before = op['before'] as String;
    expect(after, isNotEmpty);
    expect(before, isNotEmpty);
    expect(op['count'], 1);
    expect(source.split(after).length - 1, 1,
        reason: 'Missing, changed or duplicated B0 recovery amendment: $path');
    source = source.replaceFirst(after, before);
  }
  return source;
}

/// The v40 owners replace the old batch DDL and validation calls. Verify each
/// exact replacement before applying the earlier additive projection.
String _retainedV39Source(String path, String source) {
  final helper = path == 'lib/core/database/database_helper.dart';
  const v39Migration = '''    if (oldVersion < snapshotReceiptSchemaVersion) {
      await createSnapshotReceiptSchema(db);
    }
''';
  const previousBatchMigration =
      '''    if (oldVersion < batchPracticeSchemaVersion) {
      await createBatchPracticeSchema(db);
    }
''';
  const formalMigration = '''    if (oldVersion < formalPracticeSchemaVersion) {
      await migrateFormalPracticeToV40(db, oldVersion: oldVersion);
    }
''';
  final prefix = helper ? '' : '../../core/database/';
  final indent = helper ? '    ' : '      ';
  final replacements = [
    (
      "import '${prefix}formal_practice_v40_schema.dart';",
      "import '${prefix}batch_practice_v38_schema.dart';",
      1
    ),
    (
      '${indent}await validateFormalPracticeSchema(db);',
      '${indent}await validateBatchPracticeSchema(db);',
      helper ? 2 : 1
    ),
    if (helper) ...[
      (
        '  static const int _dbVersion = formalPracticeSchemaVersion;',
        '  static const int _dbVersion = snapshotReceiptSchemaVersion;',
        1
      ),
      (
        '    await createFormalPracticeSchema(db);',
        '    await createBatchPracticeSchema(db);',
        1
      ),
      (
        v39Migration + formalMigration,
        previousBatchMigration + v39Migration,
        1
      ),
    ],
  ];
  for (final (current, previous, count) in replacements) {
    expect(source.split(current).length - 1, count,
        reason: 'Missing or duplicated v40 practice amendment in $path');
    source = source.replaceAll(current, previous);
  }
  return source;
}
