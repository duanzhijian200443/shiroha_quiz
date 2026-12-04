import '../../application/retrieval/retrieval.dart';
import '../../application/retrieval/retrieval_service.dart';
import '../../application/retrieval/semantic_embedding.dart';
import '../../application/retrieval/semantic_retrieval.dart';
import '../../core/database/database_helper.dart';
import '../../core/database/sqflite_runtime.dart';

/// Reads only membership IDs. The owner row distinguishes an empty selection
/// from an owner that disappeared, even when no file matches.
final class SqliteSemanticScopeResolver implements SemanticScopeResolver {
  SqliteSemanticScopeResolver({DatabaseHelper? databaseHelper})
      : _databaseHelper = databaseHelper ?? DatabaseHelper.instance;

  final DatabaseHelper _databaseHelper;

  @override
  Future<List<String>> resolveFileIds(
      RetrievalScopeRequest scope, void Function() check) async {
    check();
    final String sql;
    final String ownerId;
    switch (scope) {
      case RetrievalFilesScope(:final fileIds):
        return fileIds;
      case RetrievalProjectScope(:final projectId):
        ownerId = projectId;
        sql = '''
          SELECT m.file_id FROM projects p LEFT JOIN project_files m
            ON m.project_id = p.project_id WHERE p.project_id = ? LIMIT ?
        ''';
      case RetrievalConversationAttachmentsScope(:final conversationId):
        ownerId = conversationId;
        sql = '''
          SELECT m.file_id FROM conversations c LEFT JOIN conversation_files m
            ON m.conversation_id = c.conversation_id WHERE c.conversation_id = ? LIMIT ?
        ''';
    }
    if (ownerId.isEmpty || ownerId.length > 128 || ownerId.contains('\u0000')) {
      throw const SemanticException(SemanticFailure.invalidRequest);
    }
    final db = _databaseHelper.alreadyOpenDatabase;
    if (db == null || !db.isOpen) {
      throw const SemanticException(SemanticFailure.outcomeUnknown);
    }
    try {
      check();
      final rows =
          await db.rawQuery(sql, [ownerId, RetrievalService.maxFiles + 1]);
      check();
      if (rows.isEmpty) {
        throw const SemanticException(SemanticFailure.scopeChanged);
      }
      if (rows.length == 1 && rows.single['file_id'] == null) return const [];
      final ids = <String>[];
      for (final row in rows) {
        final id = row['file_id'];
        if (id is! String) {
          throw const SemanticException(SemanticFailure.outcomeUnknown);
        }
        ids.add(id);
      }
      return ids;
    } on DatabaseException {
      check();
      throw const SemanticException(SemanticFailure.outcomeUnknown);
    }
  }
}
