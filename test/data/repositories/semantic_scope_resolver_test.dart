import 'package:flutter_test/flutter_test.dart';
import 'package:shiroha_quiz/application/retrieval/retrieval.dart';
import 'package:shiroha_quiz/application/retrieval/retrieval_service.dart';
import 'package:shiroha_quiz/application/retrieval/semantic_embedding.dart';
import 'package:shiroha_quiz/core/database/database_helper.dart';
import 'package:shiroha_quiz/data/repositories/semantic_scope_resolver.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'support/retrieval_index_fixture.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(sqfliteFfiInit);
  late RetrievalRuntimeProbe probe;
  late Database db;
  final resolver = SqliteSemanticScopeResolver();

  setUp(() async {
    await DatabaseHelper.resetRuntimeProfileForTesting();
    probe = RetrievalRuntimeProbe();
    databaseFactory = probe.wrap(databaseFactoryFfi);
    db = await DatabaseHelper.instance.database;
  });
  tearDown(() async {
    await DatabaseHelper.resetRuntimeProfileForTesting();
    databaseFactory = databaseFactoryFfi;
  });

  test('explicit files return the supplied IDs without opening a database',
      () async {
    await DatabaseHelper.resetRuntimeProfileForTesting();
    final scope = RetrievalFilesScope(['file-2', 'file-1', 'file-2']);
    probe.reset();
    expect(await resolver.resolveFileIds(scope, () {}), scope.fileIds);
    expect(probe.calls, 0);
    await expectLater(
        resolver.resolveFileIds(const RetrievalProjectScope('p'), () {}),
        _fails(SemanticFailure.outcomeUnknown));
    expect(probe.calls, 0);
  });

  test('one bounded owner and membership SELECT excludes unrelated content',
      () async {
    const project = RetrievalProjectScope('p');
    const conversation = RetrievalConversationAttachmentsScope('c');
    var selects = 0;
    probe.inspectQuery = (sql) {
      selects++;
      final normalized =
          sql.replaceAll(RegExp(r'\s+'), ' ').trim().toLowerCase();
      // Check statement shape without retaining or reporting a query or rows.
      expect(normalized.startsWith('select m.file_id from '), isTrue);
      expect(normalized.contains('conversation_messages'), isFalse);
      expect(normalized.contains('library_files'), isFalse);
      expect(normalized.contains('parsed_artifacts'), isFalse);
    };
    for (final scope in [project, conversation]) {
      await expectLater(resolver.resolveFileIds(scope, () {}),
          _fails(SemanticFailure.scopeChanged));
    }
    await db.insert(
        'projects', {'project_id': 'p', 'display_name': 'P', 'created_at': 1});
    await db.insert('conversations', {
      'conversation_id': 'c',
      'scope_kind': 'global',
      'title': 'C',
      'created_at': 1,
      'updated_at': 1
    });
    for (final scope in [project, conversation]) {
      expect(await resolver.resolveFileIds(scope, () {}), isEmpty);
    }
    final batch = db.batch();
    const fileCount = RetrievalService.maxFiles + 3;
    for (var i = 0; i < fileCount; i++) {
      final id = 'file-$i';
      batch.insert('library_files', {
        'file_id': id,
        'display_name': 'synthetic.txt',
        'mime_type': 'text/plain',
        'size_bytes': 1,
        'sha256': 'a' * 64,
        'storage_key': 'library/$id',
        'created_at': 1
      });
      if (i < fileCount - 1) {
        batch.insert('project_files', {'project_id': 'p', 'file_id': id});
      }
      if (i > 0) {
        batch.insert('conversation_files',
            {'conversation_id': 'c', 'file_id': id, 'attached_at': 1});
      }
    }
    await batch.commit(noResult: true);
    final projectIds = await resolver.resolveFileIds(project, () {});
    final conversationIds = await resolver.resolveFileIds(conversation, () {});
    expect(projectIds.toSet(), hasLength(RetrievalService.maxFiles + 1));
    expect(conversationIds.toSet(), hasLength(RetrievalService.maxFiles + 1));
    expect(projectIds.contains('file-${fileCount - 1}'), isFalse);
    expect(conversationIds.contains('file-0'), isFalse);
    expect(selects, 6);

    var active = true;
    probe.afterQuery = (_) => active = false;
    await expectLater(
        resolver.resolveFileIds(conversation, () {
          if (!active) throw const SemanticException(SemanticFailure.cancelled);
        }),
        _fails(SemanticFailure.cancelled));
    expect(selects, 7);
  });
}

Matcher _fails(SemanticFailure expected) => throwsA(isA<SemanticException>()
    .having((error) => error.failure, 'failure', expected));
