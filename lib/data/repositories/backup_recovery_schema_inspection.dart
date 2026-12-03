import 'package:sqflite/sqflite.dart';

import '../../application/external/external_authorization.dart';
import '../../core/database/ai_config_v24_schema.dart';
import '../../core/database/answer_attempt_v23_schema.dart';
import '../../core/database/answer_completion_v28_schema.dart';
import '../../core/database/content_asset_reclamation_v27_schema.dart';
import '../../core/database/database_helper.dart';
import '../../core/database/import_task_v31_schema.dart';
import '../../core/database/question_v2_schema_exception.dart';
import '../../core/database/retrieval_v21_schema.dart';
import '../../core/database/study_activity_v30_schema.dart';
import '../../core/database/study_plan_v22_schema.dart';
import '../../core/database/training_content_v29_schema.dart';
import '../../domain/backup/backup_failure.dart';
import '../../domain/backup/backup_manifest.dart';
import '../../domain/generated_question/generated_question_contract.dart';

/// Some schema owners deliberately redact driver exceptions into the same
/// typed failure as a rejected row or DDL. Remember whether their SQL actually
/// completed before using that rejection to authorize replacing LIVE.
final class BackupRecoverySchemaInspection implements Database {
  BackupRecoverySchemaInspection(this._copy);

  final Database _copy;
  bool _driverFailure = false;
  bool _probeStarted = false;

  Future<T> inspect<T>(Future<T> Function(Database) validate) async {
    try {
      final value = await validate(this);
      if (!_driverFailure) return value;
    } catch (error) {
      final confirmed = switch (error) {
        LibraryFilesSchemaException() ||
        ProjectSchemaException() ||
        LibraryFolderSchemaException() ||
        ConversationSchemaException() ||
        ParsedArtifactSchemaException() ||
        StudyPlanSchemaException() ||
        AnswerAttemptSchemaException() ||
        AnswerCompletionSchemaException() ||
        AiConfigSchemaException() ||
        ContentAssetReclamationSchemaException() ||
        TrainingContentSchemaException() ||
        StudyActivitySchemaException() ||
        ImportTaskSchemaException() ||
        FormatException() ||
        BackupException(failure: BackupFailure.databaseInvalid) ||
        GeneratedQuestionException(failure: GeneratedFailure.corruptState) ||
        ExternalAuthException(failure: ExternalAuthFailure.corruptState) ||
        RetrievalSchemaException(
          failure: RetrievalSchemaFailure.malformedSchema
        ) =>
          true,
        QuestionV2SchemaException(:final failure) => switch (failure) {
            QuestionV2SchemaFailure.malformedParentSchema ||
            QuestionV2SchemaFailure.foreignKeyViolation =>
              true,
            // The same v15 code also represents an inconclusive write probe.
            QuestionV2SchemaFailure.malformedSidecarSchema => !_probeStarted,
            _ => false,
          },
        _ => false,
      };
      if (confirmed && !_driverFailure) {
        throw const BackupException(BackupFailure.databaseInvalid);
      }
    }
    throw const BackupException(BackupFailure.storageUnavailable);
  }

  Future<T> _observe<T>(Future<T> Function() operation,
      {bool constraintProbe = false}) async {
    try {
      return await operation();
    } catch (error) {
      // The v15 validator intentionally inserts invalid rows inside a
      // rollback-only savepoint. SQLite's primary CONSTRAINT code is 19.
      if (!(constraintProbe &&
          error is DatabaseException &&
          ((error.getResultCode() ?? 0) & 0xff) == 19)) {
        _driverFailure = true;
      }
      rethrow;
    }
  }

  @override
  Future<List<Map<String, Object?>>> rawQuery(String sql,
          [List<Object?>? arguments]) =>
      _observe(() => _copy.rawQuery(sql, arguments));

  @override
  Future<List<Map<String, Object?>>> query(String table,
          {bool? distinct,
          List<String>? columns,
          String? where,
          List<Object?>? whereArgs,
          String? groupBy,
          String? having,
          String? orderBy,
          int? limit,
          int? offset}) =>
      _observe(() => _copy.query(table,
          distinct: distinct,
          columns: columns,
          where: where,
          whereArgs: whereArgs,
          groupBy: groupBy,
          having: having,
          orderBy: orderBy,
          limit: limit,
          offset: offset));

  @override
  Future<void> execute(String sql, [List<Object?>? arguments]) {
    _probeStarted = true;
    return _observe(() => _copy.execute(sql, arguments));
  }

  @override
  Future<int> insert(String table, Map<String, Object?> values,
          {String? nullColumnHack, ConflictAlgorithm? conflictAlgorithm}) =>
      _observe(
          () => _copy.insert(table, values,
              nullColumnHack: nullColumnHack,
              conflictAlgorithm: conflictAlgorithm),
          constraintProbe: true);

  // The schema and relationship checks use only the operations above. A
  // future unobserved operation must never turn into evidence of corruption.
  @override
  dynamic noSuchMethod(Invocation invocation) {
    _driverFailure = true;
    throw UnsupportedError('Unsupported recovery inspection operation.');
  }
}
