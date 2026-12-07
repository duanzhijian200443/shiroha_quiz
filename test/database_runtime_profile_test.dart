import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shiroha_quiz/core/database/database_helper.dart';
import 'package:shiroha_quiz/data/models/ai_engine_profile.dart';
import 'package:shiroha_quiz/data/repositories/ai_engine_repository.dart';
import 'package:shiroha_quiz/data/repositories/question_repository.dart';
// sqflite's global factory setter requires this interface, also in tests.
// ignore: depend_on_referenced_packages, implementation_imports
import 'package:sqflite_common/src/factory.dart' show SqfliteDatabaseFactory;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'support/memory_engine_credential_store.dart';

String _sharedCachePath(String path) =>
    File(path).uri.replace(queryParameters: {'cache': 'shared'}).toString();

class _PageIndexTestFactory extends Fake implements SqfliteDatabaseFactory {
  _PageIndexTestFactory(this.delegate, {required this.sharedCache});
  final DatabaseFactory delegate;
  final bool sharedCache;

  @override
  Future<Database> openDatabase(String path, {OpenDatabaseOptions? options}) {
    if (sharedCache) {
      return delegate.openDatabase(_sharedCachePath(path), options: options);
    }
    final original = options!;
    return delegate.openDatabase(path,
        options: OpenDatabaseOptions(
          version: original.version,
          onConfigure: original.onConfigure,
          onCreate: original.onCreate,
          onUpgrade: original.onUpgrade,
          onDowngrade: original.onDowngrade,
          onOpen: (db) async {
            final pages = (await db.rawQuery('PRAGMA page_count'))
                .single
                .values
                .single as int;
            expect(
                (await db.rawQuery('PRAGMA freelist_count'))
                    .single
                    .values
                    .single,
                0);
            expect(
                (await db.rawQuery('PRAGMA max_page_count=$pages'))
                    .single
                    .values
                    .single,
                pages);
            await original.onOpen!(db);
          },
          readOnly: original.readOnly,
          singleInstance: original.singleInstance,
        ));
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tempDir;

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfiNoIsolate;
  });

  setUp(() async {
    await DatabaseHelper.resetRuntimeProfileForTesting();
    tempDir = await Directory.systemTemp.createTemp('database_runtime_');
  });

  tearDown(() async {
    try {
      await DatabaseHelper.resetRuntimeProfileForTesting();
    } finally {
      if (tempDir.existsSync()) {
        await tempDir.delete(recursive: true);
      }
    }
  });

  test('isolated smoke profile is selected before repository database access',
      () async {
    final repository = AiEngineRepository(
      store: DatabaseHelper.instance,
      credentialStore: MemoryEngineCredentialStore(),
    );

    DatabaseHelper.configureRuntimeProfile(
      DatabaseRuntimeProfile.isolatedSmokeInMemory,
    );

    await repository.saveEngine(const AiEngineProfile(
      id: 'runtime-profile-fixture',
      engineType: AiEngineType.ocr,
      name: 'runtime-profile-fixture',
      apiKey: 'fixture-value',
      baseUrl: 'https://example.invalid',
      modelName: 'fixture-model',
      temperature: 0,
      reasoningEffort: '',
      isActive: true,
    ));

    expect(
      DatabaseHelper.runtimeProfile,
      DatabaseRuntimeProfile.isolatedSmokeInMemory,
    );
    expect(
      DatabaseHelper.openedDatabasePathForTesting,
      inMemoryDatabasePath,
    );
  });

  test('runtime profile cannot change after database opening begins', () async {
    await DatabaseHelper.instance.database;

    expect(
      () => DatabaseHelper.configureRuntimeProfile(
        DatabaseRuntimeProfile.isolatedSmokeInMemory,
      ),
      throwsStateError,
    );
  });

  test('runtime profile can only be configured once', () {
    DatabaseHelper.configureRuntimeProfile(
      DatabaseRuntimeProfile.isolatedSmokeInMemory,
    );

    expect(
      () => DatabaseHelper.configureRuntimeProfile(
        DatabaseRuntimeProfile.isolatedSmokeInMemory,
      ),
      throwsStateError,
    );
  });

  test('closing a previously opened database does not unlock the profile',
      () async {
    await DatabaseHelper.instance.database;
    await DatabaseHelper.instance.close();

    expect(
      () => DatabaseHelper.configureRuntimeProfile(
        DatabaseRuntimeProfile.isolatedSmokeInMemory,
      ),
      throwsStateError,
    );
  });

  test('isolated delete only closes the in-memory database', () async {
    DatabaseHelper.configureRuntimeProfile(
      DatabaseRuntimeProfile.isolatedSmokeInMemory,
    );
    await DatabaseHelper.instance.database;

    await DatabaseHelper.deleteDatabaseFile();

    expect(DatabaseHelper.openedDatabasePathForTesting, isNull);
    expect(
      DatabaseHelper.runtimeProfile,
      DatabaseRuntimeProfile.isolatedSmokeInMemory,
    );
  });

  test('explicit read-only profile requires an existing absolute path', () {
    expect(
      () => DatabaseHelper.configureRuntimeProfile(
        DatabaseRuntimeProfile.explicitReadOnly,
      ),
      throwsA(
        isA<DatabaseRuntimeException>().having(
          (error) => error.failure,
          'failure',
          DatabaseRuntimeFailure.invalidPath,
        ),
      ),
    );

    expect(
      () => DatabaseHelper.configureRuntimeProfile(
        DatabaseRuntimeProfile.explicitReadOnly,
        databasePath: 'relative.db',
      ),
      throwsA(isA<DatabaseRuntimeException>()),
    );

    final missingPath = p.join(tempDir.path, 'missing.db');
    expect(
      () => DatabaseHelper.configureRuntimeProfile(
        DatabaseRuntimeProfile.explicitReadOnly,
        databasePath: missingPath,
      ),
      throwsA(isA<DatabaseRuntimeException>()),
    );
    expect(File(missingPath).existsSync(), isFalse);
  });

  test('non-read-only profiles reject an explicit path', () async {
    final path = p.join(tempDir.path, 'existing.db');
    await File(path).create();

    expect(
      () => DatabaseHelper.configureRuntimeProfile(
        DatabaseRuntimeProfile.production,
        databasePath: path,
      ),
      throwsA(
        isA<DatabaseRuntimeException>().having(
          (error) => error.failure,
          'failure',
          DatabaseRuntimeFailure.unexpectedPath,
        ),
      ),
    );
  });

  test(
      'ordinary page index installs on writable open and stays optional for read-only v40',
      () async {
    final path = p.join(tempDir.path, DatabaseHelper.databaseFileName);
    final helper = DatabaseHelper.instance;
    var db = await helper.openPathForTesting(path);
    Future<List<Map<String, Object?>>> indexes() =>
        db.rawQuery('PRAGMA index_list(questions)');
    bool hasPageIndex(List<Map<String, Object?>> rows) =>
        rows.any((r) => r['name'] == 'idx_questions_bank_page');
    expect(hasPageIndex(await indexes()), isTrue);
    await db.execute('DROP INDEX idx_questions_bank_page');
    await db.execute(
        'CREATE INDEX idx_questions_bank_name ON questions(bank_name)');
    await db.rawInsert("""
      WITH RECURSIVE seq(n) AS (SELECT 1 UNION ALL SELECT n+1 FROM seq WHERE n < 61)
      INSERT INTO questions(id,type,content,standard_answer,created_at,bank_name)
      SELECT printf('key-%03d',(n*11)%61),3,printf('row-%03d',n),'A',9,'Bank' FROM seq
    """);
    Future<List<Map<String, Object?>>> questionRows() =>
        db.rawQuery('SELECT rowid, * FROM questions ORDER BY rowid');
    final original = await questionRows();
    await DatabaseHelper.validateStagedBackupSchema(db);
    await db.close();
    final beforeReadOnly = await File(path).readAsBytes();

    DatabaseHelper.configureRuntimeProfile(
        DatabaseRuntimeProfile.explicitReadOnly,
        databasePath: path);
    db = await helper.database;
    expect(await db.getVersion(), 40);
    expect(hasPageIndex(await indexes()), isFalse);
    final repo = QuestionRepository(databaseHelper: helper);
    final fullBefore = (await repo.listQuestionsForBank('Bank'))
        .map((q) => q.storageId)
        .toList();
    final first = await repo.readQuestionListPage('Bank');
    final second = await repo.readQuestionListPage('Bank', after: first.next!);
    expect(first.bankCount, 61);
    expect([...first.questions, ...second.questions].map((q) => q.storageId),
        [for (var i = 60; i >= 0; --i) 'key-${i.toString().padLeft(3, '0')}']);
    expect(second.bankCount, isNull);
    expect(second.next, isNull);
    await DatabaseHelper.resetRuntimeProfileForTesting();
    expect(await File(path).readAsBytes(), beforeReadOnly);

    DatabaseHelper.configureRuntimeProfile(DatabaseRuntimeProfile.explicitFile,
        databasePath: tempDir.path);
    db = await helper.database;
    final installed = await indexes();
    expect(
        installed.singleWhere(
            (r) => r['name'] == 'idx_questions_bank_page')['unique'],
        0);
    expect(
        installed.map((r) => r['name']), contains('idx_questions_bank_name'));
    expect(await db.getVersion(), 40);
    expect(await questionRows(), original);
    expect((await repo.listQuestionsForBank('Bank')).map((q) => q.storageId),
        fullBefore);
    final schemaCookie = await db.rawQuery('PRAGMA schema_version');
    await helper.close();
    db = await helper.database;
    expect(await indexes(), installed);
    expect(await db.rawQuery('PRAGMA schema_version'), schemaCookie);
  });

  for (final (obstruction, resultCode) in [
    ('busy', 5),
    ('shared-cache locked', 262),
    ('disk-full', 13),
  ]) {
    test('v40 remains readable when page index installation is $obstruction',
        () async {
      final helper = DatabaseHelper.instance;
      final path = p.join(tempDir.path, DatabaseHelper.databaseFileName);
      final fixture = await helper.openPathForTesting(path);
      final ddl = (await fixture.rawQuery(
              "SELECT sql FROM sqlite_master WHERE name='idx_questions_bank_page'"))
          .single['sql'] as String;
      await fixture.execute('DROP INDEX idx_questions_bank_page');
      await fixture.rawQuery('PRAGMA journal_mode=DELETE');
      await fixture.rawInsert("""
        WITH RECURSIVE seq(n) AS (SELECT 1 UNION ALL SELECT n+1 FROM seq WHERE n<151)
        INSERT INTO questions(id,type,content,standard_answer,created_at,bank_name)
        SELECT printf('q%03d',n),3,'legacy','A',1,'Bank' FROM seq
      """);
      await fixture.execute('VACUUM');
      await fixture.close();
      DatabaseHelper.configureRuntimeProfile(
          DatabaseRuntimeProfile.explicitFile,
          databasePath: tempDir.path);
      final originalFactory = databaseFactory;
      Database? reader;
      late Database opened;
      final repo = QuestionRepository(databaseHelper: helper);
      Future<List<Map<String, Object?>>> pageIndex(Database db) => db.rawQuery(
          "SELECT name FROM sqlite_master WHERE type='index' AND name='idx_questions_bank_page'");
      try {
        final sharedCache = resultCode == 262;
        if (resultCode != 5) {
          databaseFactoryOrNull =
              _PageIndexTestFactory(originalFactory, sharedCache: sharedCache);
        }
        if (resultCode != 13) {
          reader = await originalFactory.openDatabase(
              sharedCache ? _sharedCachePath(path) : path,
              options: OpenDatabaseOptions(
                  readOnly: !sharedCache, singleInstance: false));
          // A shared pager inherits its first handle's file access. Restrict
          // just the reader connection so the writer can encounter LOCKED.
          if (sharedCache) await reader.execute('PRAGMA query_only=ON');
          await reader.execute('BEGIN');
          await reader.rawQuery('SELECT rowid FROM questions LIMIT 1');
        }
        opened = await helper.database;
        expect(await opened.getVersion(), 40);
        expect(await pageIndex(opened), isEmpty);
        expect(await repo.listQuestionsForBank('Bank'), hasLength(151));
        // The same DDL still fails on this handle while the limit/lock is held.
        await expectLater(
            opened.execute(ddl),
            throwsA(isA<DatabaseException>().having(
                (e) => e.getResultCode(), 'SQLite result code', resultCode)));
      } finally {
        databaseFactoryOrNull = originalFactory;
        if (reader != null) {
          await reader.execute('ROLLBACK');
          await reader.close();
        }
      }
      final first = await repo.readQuestionListPage('Bank');
      final second =
          await repo.readQuestionListPage('Bank', after: first.next!);
      expect(first.bankCount, 151);
      expect([...first.questions, ...second.questions].map((q) => q.storageId),
          [for (var i = 151; i >= 52; --i) 'q${i.toString().padLeft(3, '0')}']);
      expect(await pageIndex(opened), isEmpty);
      await helper.close();
      expect(await pageIndex(await helper.database), hasLength(1));
      expect((await repo.readQuestionListPage('Bank')).bankCount, 151);
    });
  }

  test('writable open propagates unexpected page-index DDL errors', () async {
    final path = p.join(tempDir.path, DatabaseHelper.databaseFileName);
    final helper = DatabaseHelper.instance;
    final fixture = await helper.openPathForTesting(path);
    await fixture.execute('DROP INDEX idx_questions_bank_page');
    await fixture
        .execute('CREATE TABLE idx_questions_bank_page (user_value INTEGER)');
    await fixture.close();
    DatabaseHelper.configureRuntimeProfile(DatabaseRuntimeProfile.explicitFile,
        databasePath: tempDir.path);
    await expectLater(
        helper.database,
        throwsA(isA<DatabaseException>().having(
            (e) => (e.getResultCode() ?? 0) & 0xff, 'SQLITE_ERROR', 1)));
    final raw = await databaseFactory.openDatabase(path,
        options: OpenDatabaseOptions(readOnly: true));
    try {
      expect(await raw.getVersion(), 40);
      expect(
          (await raw.rawQuery(
                  "SELECT type FROM sqlite_master WHERE name='idx_questions_bank_page'"))
              .single['type'],
          'table');
    } finally {
      await raw.close();
    }
  });

  test('explicit read-only opens existing v19 without permitting writes',
      () async {
    final path = p.join(tempDir.path, 'read_only_v19.db');
    final created = await DatabaseHelper.instance.openPathForTesting(path);
    try {
      await created.insert('bank_folders', <String, Object?>{
        'bank_name': 'Runtime Proof',
        'folder_name': 'Unchanged',
      });
    } finally {
      await created.close();
    }

    DatabaseHelper.configureRuntimeProfile(
      DatabaseRuntimeProfile.explicitReadOnly,
      databasePath: path,
    );
    try {
      final database = await DatabaseHelper.instance.database;

      expect(
        DatabaseHelper.runtimeProfile,
        DatabaseRuntimeProfile.explicitReadOnly,
      );
      expect(
        DatabaseHelper.openedDatabasePathForTesting,
        File(path).resolveSymbolicLinksSync(),
      );
      expect(
        await database.query(
          'bank_folders',
          where: 'bank_name = ?',
          whereArgs: <Object?>['Runtime Proof'],
        ),
        <Map<String, Object?>>[
          <String, Object?>{
            'bank_name': 'Runtime Proof',
            'folder_name': 'Unchanged',
          },
        ],
      );
      await expectLater(
        database.insert('bank_folders', <String, Object?>{
          'bank_name': 'Forbidden',
          'folder_name': 'Write',
        }),
        throwsA(isA<DatabaseException>()),
      );
    } finally {
      await DatabaseHelper.deleteDatabaseFile();
    }
    expect(File(path).existsSync(), isTrue);
  });

  test('explicit read-only rejects v18 without migrating it', () async {
    final path = p.join(tempDir.path, 'read_only_v18.db');
    final raw = await databaseFactory.openDatabase(path);
    try {
      await raw.execute('PRAGMA user_version = 18');
    } finally {
      await raw.close();
    }

    DatabaseHelper.configureRuntimeProfile(
      DatabaseRuntimeProfile.explicitReadOnly,
      databasePath: path,
    );

    await expectLater(
      DatabaseHelper.instance.database,
      throwsA(
        isA<DatabaseRuntimeException>().having(
          (error) => error.failure,
          'failure',
          DatabaseRuntimeFailure.unsupportedSchemaVersion,
        ),
      ),
    );

    final reopened = await databaseFactory.openDatabase(path);
    try {
      final version = await reopened.rawQuery('PRAGMA user_version');
      expect(version.single['user_version'], 18);
    } finally {
      await reopened.close();
    }
  });
}
