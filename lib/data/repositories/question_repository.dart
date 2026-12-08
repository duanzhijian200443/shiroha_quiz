import 'dart:convert';
import 'dart:typed_data';

import '../../application/import/snapshot_import.dart';
import '../../application/import_review/typed_review_snapshot.dart';
import '../../application/import_review/review_session.dart';
import '../../core/database/snapshot_receipt_v39_schema.dart';
import '../../domain/generated_question/generated_question_contract.dart';
import '../../services/backup/sha256.dart';
import '../models/review_draft_cas.dart';

import 'package:uuid/uuid.dart';

import '../../application/answer_completion/document_question_set_seed.dart';
import '../../application/safe_write/typed_answer_command.dart';
import '../../application/import/import_target_catalog_service.dart';
import '../../application/import/import_target_selection.dart';
import '../../application/questions/folder_query_port.dart';
import '../../application/questions/question_list_query_port.dart';
import '../../application/questions/question_presentation_read.dart';
import '../../application/questions/question_mutation_command.dart';
import '../../application/questions/question_bank_folder_mutation_command.dart';
import '../../application/questions/question_bank_mutation_command.dart';
import '../../application/questions/question_write_mutation_command.dart';
import '../../application/practice/practice_session_mutation_command.dart';
import '../../application/study_query/study_query_dtos.dart';
import '../../application/study_query/study_query_ports.dart';
import '../../core/database/database_helper.dart';
import '../../application/backup/backup_restore_gate.dart';
import 'content_asset_reclamation_observation_repository.dart';
import '../../core/database/sqflite_runtime.dart';
import '../../core/database/training_content_binding_lifecycle.dart';
import '../../domain/question/question_draft_v2.dart';
import '../models/persisted_question.dart';
import '../models/question_draft.dart';
import '../models/subject_tree_index.dart';
import '../models/typed_import_commit_guard.dart';
import '../persistence/imported_question_set_persistence_kernel.dart';
import '../persistence/question_v2_persistence_mapper.dart';
import '../persistence/typed_question_batch_writer.dart';
import '../persistence/typed_answer_persistence.dart';

// Legacy compatibility export only: existing callers (for example the P5.2
// typed repair screen) still resolve the typed mutation failure contract
// through QuestionRepository. The authoritative definitions live in the
// Application layer; new Presentation/Agent callers must import
// package:shiroha_quiz/application/safe_write/typed_answer_command.dart
// directly and must not rely on this data-layer re-export.
export '../../application/safe_write/typed_answer_command.dart'
    show TypedAnswerMutationException, TypedAnswerMutationFailure;

import '../../utils/ai_data_sanitizer.dart';
import '../../data/repositories/settings_repository.dart';

part 'snapshot_import_repository.dart';

const String _globalWrongBookBankName = '🔥 全局错题本';
const String _uncategorizedFolderName = '📁 未分类题库';

/// Raw SQLite TEXT uses the database encoding. Passing the key as a BLOB
/// avoids text bridges that strip a BOM or truncate an embedded NUL.
enum _BankNameEncoding {
  utf8Text(null),
  utf16le(Endian.little),
  utf16be(Endian.big);

  const _BankNameEncoding(this.endian);
  final Endian? endian;

  static Future<_BankNameEncoding> read(Database db) async {
    final rows = await db.rawQuery('PRAGMA encoding');
    return switch (rows.single['encoding']) {
      'UTF-8' => utf8Text,
      'UTF-16le' => utf16le,
      'UTF-16be' => utf16be,
      _ => throw const FormatException('Unknown database encoding'),
    };
  }

  Uint8List encode(String name) {
    final order = endian;
    if (order == null) return utf8.encode(name);
    final bytes = ByteData(name.length * 2);
    for (var i = 0; i < name.length; i++) {
      bytes.setUint16(i * 2, name.codeUnitAt(i), order);
    }
    return bytes.buffer.asUint8List();
  }

  String decode(Uint8List bytes) {
    final order = endian;
    // Dart's UTF-8 decoder drops one leading BOM. Give it a neutral prefix.
    if (order == null) return utf8.decode([0x20, ...bytes]).substring(1);
    final data = ByteData.sublistView(bytes);
    return String.fromCharCodes([
      for (var i = 0; i < bytes.length; i += 2) data.getUint16(i, order),
    ]);
  }
}

/// Keep SQLite values private and bind them with the same storage classes as
/// the ORDER BY expressions. Historical review metrics can be fractional or
/// nonnumeric even though their presentation projection is an integer.
final class _SqlQuestionListCursor implements QuestionListCursor {
  _SqlQuestionListCursor(Map<String, Object?> row)
      : _values = [row['sort_time']!, row['sort_id']!, row['row_key']!],
        _textTime = row['sort_time_is_text'] == 1,
        _textId = row['sort_id_is_text'] == 1;

  final List<Object> _values;
  final bool _textTime;
  final bool _textId;

  static String selectKey(String column) => """
    typeof(page.$column) = 'text' AS ${column}_is_text,
    CASE WHEN typeof(page.$column) = 'text' THEN CAST(page.$column AS BLOB)
         ELSE page.$column END AS $column""";

  // Concatenation restores TEXT in the database encoding without stripping a
  // BOM or losing a NUL. It adds no affinity to the SQLite comparison.
  static String _parameter(bool text, int index) =>
      text ? "('' || ?$index)" : '?$index';

  String timeParameter(int index) => _parameter(_textTime, index);
  String idParameter(int index) => _parameter(_textId, index);
}

const _questionListOrder = 'sort_time DESC, sort_id DESC, row_key DESC';

String _ordinaryQuestionListContinuation(
    String keys, String sortId, _SqlQuestionListCursor cursor) {
  final id = cursor.idParameter(3);
  String range(String bounds, String remainingOrder) => '''
    SELECT * FROM (
      $keys AND $bounds ORDER BY $remainingOrder LIMIT ?5
    )
  ''';

  // A row-value inequality only seeks created_at on this expression index.
  // Each disjoint range seeks its first unread key, including rowid for NULL
  // and empty IDs. Merge at most three pages of keys before joining content.
  return '''
    ${range('q.created_at = ?2 AND $sortId = $id AND q.rowid < ?4', 'row_key DESC')}
    UNION ALL
    ${range('q.created_at = ?2 AND $sortId < $id', 'sort_id DESC, row_key DESC')}
    UNION ALL
    ${range('q.created_at < ?2', _questionListOrder)}
    ORDER BY $_questionListOrder LIMIT ?5
  ''';
}

class QuestionRepository
    implements
        StudyQuestionQueryPort,
        TypedAnswerPersistencePort,
        QuestionMutationPersistencePort,
        QuestionBankMutationPersistencePort,
        QuestionBankFolderMutationPersistencePort,
        QuestionWriteMutationPersistencePort,
        PracticeSessionMutationPersistencePort,
        QuestionListQueryPort,
        FolderQueryPort,
        ImportTargetCatalogPort {
  QuestionRepository({
    DatabaseHelper? databaseHelper,
    Uuid? uuid,
    QuestionV2PersistenceMapper mapper = const QuestionV2PersistenceMapper(),
    TypedAnswerPersistenceKernel? typedAnswerKernel,
  })  : _databaseHelper = databaseHelper ?? DatabaseHelper.instance,
        _uuid = uuid ?? const Uuid(),
        _mapper = mapper,
        _typedAnswerKernel =
            typedAnswerKernel ?? TypedAnswerPersistenceKernel(mapper);

  static final QuestionRepository instance = QuestionRepository();

  final DatabaseHelper _databaseHelper;
  final Uuid _uuid;
  final QuestionV2PersistenceMapper _mapper;
  final TypedAnswerPersistenceKernel _typedAnswerKernel;

  @override
  Future<void> saveQuestionsToBank({
    required String bankName,
    required String? folderName,
    required List<Map<String, dynamic>> questions,
  }) async {
    return saveQuestionDraftsToBank(
      bankName: bankName,
      folderName: folderName,
      questions: QuestionDraft.listFromMaps(questions),
    );
  }

  Future<void> saveQuestionDraftsToBank({
    required String bankName,
    required String? folderName,
    required List<QuestionDraft> questions,
  }) async {
    final trimmedBankName = bankName.trim();
    if (trimmedBankName.isEmpty) {
      throw ArgumentError.value(bankName, 'bankName', 'Bank name is required.');
    }
    if (questions.isEmpty) return;

    final db = await _databaseHelper.database;
    final nowUnix = DateTime.now().millisecondsSinceEpoch ~/ 1000;

    await db.transaction((txn) async {
      await reconcilePreexistingTrainingBindingDrift(txn,
          affectedBankNames: [trimmedBankName]);
      for (final question in questions) {
        final row = _questionToRow(
          question,
          bankName: trimmedBankName,
          createdAt: nowUnix,
        );
        await txn.insert('questions', row);
        await txn.insert(
          'review_states',
          _initialReviewState(row['id'] as String),
          conflictAlgorithm: ConflictAlgorithm.ignore,
        );
      }
    });

    await _syncBankFolder(trimmedBankName, folderName);
  }

  /// Typed additive V2 persistence: writes the full V2 payload sidecar, the
  /// V1 compatibility row, and the initial review state for every draft in
  /// one atomic SQLite transaction, then optionally upserts the frozen
  /// folder mapping inside the same transaction.
  ///
  /// All mapper/privacy/format failures happen before the transaction and
  /// propagate their safe typed errors with zero database writes. The
  /// folder-decision reads and the folder upsert share the transaction
  /// executor and snapshot, so folder state cannot change between the reads
  /// and the write. Every [DatabaseException] from the folder reads, the
  /// database handle, or the transaction maps to the fixed
  /// [QuestionV2WriteException].
  Future<void> saveQuestionDraftsV2ToBank({
    required String bankName,
    required String? folderName,
    required List<QuestionDraftV2> questions,
  }) async {
    final trimmedBankName = bankName.trim();
    if (trimmedBankName.isEmpty) {
      throw ArgumentError('Bank name is required.');
    }
    if (questions.isEmpty) return;

    final lease = BackupRestoreMutationGate.instance.acquireMutationLease();
    try {
      final nowUtcSeconds =
          DateTime.now().toUtc().millisecondsSinceEpoch ~/ 1000;
      final frozenWrites = _freezeV2Writes(
        bankName: trimmedBankName,
        questions: questions,
        createdAt: nowUtcSeconds,
      );
      final assetIdentities = <ContentAssetIdentity>{
        for (final draft in questions)
          for (final asset in draft.assetRefs)
            (asset.sourceId, asset.localAssetId),
      };
      final db = await _databaseHelper.database;
      await db.transaction((txn) async {
        final resolvedFolderName =
            await _resolveV2FolderAction(txn, trimmedBankName, folderName);
        await reconcilePreexistingTrainingBindingDrift(txn,
            affectedBankNames: [trimmedBankName]);
        await _writeFrozenV2Batch(
          txn,
          bankName: trimmedBankName,
          resolvedFolderName: resolvedFolderName,
          frozenWrites: frozenWrites,
          assetIdentities: assetIdentities,
        );
        await invalidateTrainingBindingsAtFinalState(txn,
            affectedBankNames: [trimmedBankName]);
      });
    } on TrainingBindingLifecycleException {
      throw const QuestionV2WriteException(
          QuestionV2WriteFailure.transactionFailed);
    } on DatabaseException {
      throw const QuestionV2WriteException(
        QuestionV2WriteFailure.transactionFailed,
      );
    } finally {
      lease.release();
    }
  }

  /// Attempt-aware atomic typed import commit.
  ///
  /// Runs the persisted `import_tasks` ownership gate, the frozen-target
  /// folder decision, the question/payload/review-state writes, the folder
  /// mapping upsert and the compare-and-set `import_tasks` completion update
  /// in one SQLite transaction. Any ownership mismatch, CAS mismatch or
  /// database failure rolls the whole transaction back with zero question
  /// rows and the task still `pendingReview`.
  ///
  /// The persisted `_importTargetKind` marker decides the folder authority
  /// inside this transaction: an existing frozen bank keeps its current
  /// `bank_folders` mapping (the frozen folder name is display context only),
  /// a proposed bank must still be unused and otherwise fails closed with
  /// [TypedImportCommitPersistenceFailure.proposedTargetExists], and a task
  /// without the marker keeps the compatible save-location semantics.
  ///
  /// [guard] carries the exact attempt/revision/route/reason expected from
  /// the persisted `import_tasks.diagnostics`; the persisted values are
  /// decoded strictly (no `toString()` repair, no trimming, no guessing).
  Future<TypedImportCommitPersistenceResult> commitQuestionDraftsV2ForImport({
    required String bankName,
    required String? folderName,
    required List<QuestionDraftV2> questions,
    required TypedImportCommitGuard guard,
    required String completionText,
  }) async {
    final trimmedBankName = bankName.trim();
    if (trimmedBankName.isEmpty) {
      throw ArgumentError('Bank name is required.');
    }
    if (questions.isEmpty && guard.storageReason != snapshotReason) {
      throw ArgumentError('At least one question is required.');
    }
    _validateImportCommitGuard(guard);

    final lease = BackupRestoreMutationGate.instance.acquireMutationLease();
    try {
      final nowUtcSeconds =
          DateTime.now().toUtc().millisecondsSinceEpoch ~/ 1000;
      final frozenWrites = _freezeV2Writes(
        bankName: trimmedBankName,
        questions: questions,
        createdAt: nowUtcSeconds,
      );
      final assetIdentities = <ContentAssetIdentity>{
        for (final draft in questions)
          for (final asset in draft.assetRefs)
            (asset.sourceId, asset.localAssetId),
      };
      final db = await _databaseHelper.database;
      return await db.transaction((txn) async {
        final authority = await _validatePersistedImportTask(
            txn, guard, trimmedBankName, folderName);
        final snapshot = guard.storageReason == snapshotReason
            ? await _validateSnapshotCommit(
                txn, guard, trimmedBankName, questions, frozenWrites)
            : null;
        final resolvedFolderName = await _resolveImportCommitFolder(
          txn,
          bankName: trimmedBankName,
          folderName: folderName,
          targetKind: authority.targetKind,
        );
        if (frozenWrites.isNotEmpty) {
          await reconcilePreexistingTrainingBindingDrift(txn,
              affectedBankNames: [trimmedBankName]);
          await _writeFrozenV2Batch(
            txn,
            bankName: trimmedBankName,
            resolvedFolderName: resolvedFolderName,
            frozenWrites: frozenWrites,
            assetIdentities: assetIdentities,
          );
        }
        final seed = authority.seed;
        final setId =
            seed != null && frozenWrites.isNotEmpty ? _uuid.v4() : null;
        if (seed != null && setId != null) {
          await const ImportedQuestionSetPersistenceKernel().write(
            txn,
            setId: setId,
            bankName: trimmedBankName,
            seed: seed,
            createdAt: nowUtcSeconds,
            storageIds: frozenWrites
                .map((write) => write.questionRow['id']! as String)
                .toList(growable: false),
          );
        }
        if (snapshot != null) {
          await _recordSnapshotResult(txn, snapshot, frozenWrites, setId);
        }
        final updated = await txn.update(
          'import_tasks',
          <String, Object?>{
            'status': TypedImportCommitPersistence.completedStatusCode,
            'progress_text': completionText,
            'percent': 1.0,
            'error_msg': null,
            'parsed_data': null,
            'completed_at': nowUtcSeconds,
          },
          where: 'id = ? AND status = ?',
          whereArgs: <Object?>[
            guard.taskId,
            TypedImportCommitPersistence.pendingReviewStatusCode,
          ],
        );
        if (updated != 1) {
          throw const TypedImportCommitPersistenceException(
            TypedImportCommitPersistenceFailure.transactionFailed,
          );
        }
        if (frozenWrites.isNotEmpty) {
          await invalidateTrainingBindingsAtFinalState(txn,
              affectedBankNames: [trimmedBankName]);
        }
        return TypedImportCommitPersistenceResult(
          questionCount: frozenWrites.length,
          completedAt: nowUtcSeconds,
        );
      });
    } on _ProposedImportBankExistsException {
      throw const TypedImportCommitPersistenceException(
        TypedImportCommitPersistenceFailure.proposedTargetExists,
      );
    } on TypedImportCommitPersistenceException {
      rethrow;
    } on TrainingBindingLifecycleException {
      throw const TypedImportCommitPersistenceException(
          TypedImportCommitPersistenceFailure.transactionFailed);
    } on DatabaseException {
      throw const TypedImportCommitPersistenceException(
        TypedImportCommitPersistenceFailure.transactionFailed,
      );
    } finally {
      lease.release();
    }
  }

  /// Atomic task-bound legacy compatibility commit.
  ///
  /// The historical task-less writer remains separate. This path binds the
  /// exact persisted nullable attempt identity and ReviewDraft revision, then
  /// writes legacy question rows, review states, folder mapping, and task
  /// completion in one transaction.
  ///
  /// The persisted `_importTargetKind` marker governs the folder mapping with
  /// the same rule as the typed import commit: an existing frozen bank keeps
  /// its current mapping, and a proposed bank that already exists fails closed
  /// with [LegacyImportCommitPersistenceFailure.proposedTargetExists].
  Future<LegacyImportCommitPersistenceResult>
      commitQuestionDraftsLegacyForImport({
    required String bankName,
    required String? folderName,
    required List<QuestionDraft> questions,
    required LegacyImportCommitGuard guard,
    required String completionText,
  }) async {
    final trimmedBankName = bankName.trim();
    if (trimmedBankName.isEmpty) {
      throw ArgumentError('Bank name is required.');
    }
    if (questions.isEmpty) {
      throw ArgumentError('At least one question is required.');
    }
    _validateLegacyImportCommitGuard(guard);

    final nowUtcSeconds = DateTime.now().toUtc().millisecondsSinceEpoch ~/ 1000;
    final frozenRows = <Map<String, Object?>>[
      for (final question in questions)
        _questionToRow(
          question,
          bankName: trimmedBankName,
          createdAt: nowUtcSeconds,
        ),
    ];
    try {
      final db = await _databaseHelper.database;
      return await db.transaction((txn) async {
        final authority = await _validatePersistedLegacyImportTask(
            txn, guard, trimmedBankName, folderName);
        final resolvedFolderName = await _resolveImportCommitFolder(
          txn,
          bankName: trimmedBankName,
          folderName: folderName,
          targetKind: authority.targetKind,
        );
        await reconcilePreexistingTrainingBindingDrift(txn,
            affectedBankNames: [trimmedBankName]);
        for (final row in frozenRows) {
          await txn.insert('questions', row);
          await txn.insert(
            'review_states',
            _initialReviewState(row['id']! as String),
            conflictAlgorithm: ConflictAlgorithm.ignore,
          );
        }
        if (resolvedFolderName != null) {
          await txn.insert(
            'bank_folders',
            <String, Object?>{
              'bank_name': trimmedBankName,
              'folder_name': resolvedFolderName,
            },
            conflictAlgorithm: ConflictAlgorithm.replace,
          );
        }
        final seed = authority.seed;
        if (seed != null) {
          await const ImportedQuestionSetPersistenceKernel().write(
            txn,
            setId: _uuid.v4(),
            bankName: trimmedBankName,
            seed: seed,
            createdAt: nowUtcSeconds,
            storageIds: frozenRows
                .map((row) => row['id']! as String)
                .toList(growable: false),
          );
        }
        final updated = await txn.update(
          'import_tasks',
          <String, Object?>{
            'status': TypedImportCommitPersistence.completedStatusCode,
            'progress_text': completionText,
            'percent': 1.0,
            'error_msg': null,
            'parsed_data': null,
            'completed_at': nowUtcSeconds,
          },
          where: 'id = ? AND status = ?',
          whereArgs: <Object?>[
            guard.taskId,
            TypedImportCommitPersistence.pendingReviewStatusCode,
          ],
        );
        if (updated != 1) {
          throw const LegacyImportCommitPersistenceException(
            LegacyImportCommitPersistenceFailure.transactionFailed,
          );
        }
        await invalidateTrainingBindingsAtFinalState(txn,
            affectedBankNames: [trimmedBankName]);
        return LegacyImportCommitPersistenceResult(
          questionCount: frozenRows.length,
          completedAt: nowUtcSeconds,
        );
      });
    } on _ProposedImportBankExistsException {
      throw const LegacyImportCommitPersistenceException(
        LegacyImportCommitPersistenceFailure.proposedTargetExists,
      );
    } on LegacyImportCommitPersistenceException {
      rethrow;
    } on TrainingBindingLifecycleException {
      throw const LegacyImportCommitPersistenceException(
          LegacyImportCommitPersistenceFailure.transactionFailed);
    } on DatabaseException {
      throw const LegacyImportCommitPersistenceException(
        LegacyImportCommitPersistenceFailure.transactionFailed,
      );
    }
  }

  void _validateLegacyImportCommitGuard(LegacyImportCommitGuard guard) {
    final valid = guard.taskId.trim().isNotEmpty &&
        (guard.attemptToken == null || guard.attemptToken!.isNotEmpty) &&
        (guard.attemptNumber == null || guard.attemptNumber! > 0) &&
        (guard.traceId == null || guard.traceId!.isNotEmpty) &&
        guard.reviewDraftRevision >= 0 &&
        guard.storageRoute == TypedImportCommitPersistence.legacyV1RouteValue &&
        (guard.storageReason == null || guard.storageReason!.isNotEmpty);
    if (!valid) {
      throw ArgumentError('Legacy import commit guard is invalid.');
    }
  }

  Future<({ImportTargetKind? targetKind, DocumentQuestionSetSeed? seed})>
      _validatePersistedLegacyImportTask(
    DatabaseExecutor txn,
    LegacyImportCommitGuard guard,
    String bankName,
    String? folderName,
  ) async {
    final rows = await txn.query(
      'import_tasks',
      where: 'id = ?',
      whereArgs: <Object?>[guard.taskId],
      limit: 2,
    );
    if (rows.isEmpty) {
      throw const LegacyImportCommitPersistenceException(
        LegacyImportCommitPersistenceFailure.taskMissing,
      );
    }
    if (rows.length != 1) {
      throw const LegacyImportCommitPersistenceException(
        LegacyImportCommitPersistenceFailure.invalidTaskMetadata,
      );
    }
    final row = rows.single;
    final status = row['status'];
    if (status is! int ||
        status != TypedImportCommitPersistence.pendingReviewStatusCode) {
      if (status is int &&
          status == TypedImportCommitPersistence.completedStatusCode) {
        throw const LegacyImportCommitPersistenceException(
          LegacyImportCommitPersistenceFailure.alreadyCompleted,
        );
      }
      throw const LegacyImportCommitPersistenceException(
        LegacyImportCommitPersistenceFailure.taskNotPendingReview,
      );
    }
    final parsedData = row['parsed_data'];
    if (parsedData is! String || parsedData.isEmpty) {
      throw const LegacyImportCommitPersistenceException(
        LegacyImportCommitPersistenceFailure.invalidTaskMetadata,
      );
    }
    final diagnostics = _decodeLegacyCommitDiagnostics(row['diagnostics']);
    if (diagnostics == null) {
      throw const LegacyImportCommitPersistenceException(
        LegacyImportCommitPersistenceFailure.invalidTaskMetadata,
      );
    }

    final token = diagnostics[TypedImportCommitPersistence.keyAttemptToken];
    final number = diagnostics[TypedImportCommitPersistence.keyAttemptNumber];
    final trace = diagnostics[TypedImportCommitPersistence.keyTraceId];
    if ((token != null && (token is! String || token.isEmpty)) ||
        (number != null && (number is! int || number <= 0)) ||
        (trace != null && (trace is! String || trace.isEmpty))) {
      throw const LegacyImportCommitPersistenceException(
        LegacyImportCommitPersistenceFailure.invalidTaskMetadata,
      );
    }
    if (token != guard.attemptToken ||
        number != guard.attemptNumber ||
        trace != guard.traceId) {
      throw const LegacyImportCommitPersistenceException(
        LegacyImportCommitPersistenceFailure.staleAttempt,
      );
    }

    final rawRoute =
        diagnostics[TypedImportCommitPersistence.keyImportStorageRoute];
    final route = rawRoute ?? TypedImportCommitPersistence.legacyV1RouteValue;
    final reason =
        diagnostics[TypedImportCommitPersistence.keyImportStorageReason];
    if (route is! String ||
        route != TypedImportCommitPersistence.legacyV1RouteValue ||
        (reason != null && (reason is! String || reason.isEmpty)) ||
        route != guard.storageRoute ||
        reason != guard.storageReason) {
      throw const LegacyImportCommitPersistenceException(
        LegacyImportCommitPersistenceFailure.invalidTaskMetadata,
      );
    }

    final rawTargetKind = diagnostics[importTargetKindMarkerKey];
    final ImportTargetKind? targetKind;
    if (rawTargetKind == null) {
      targetKind = null;
    } else if (rawTargetKind is String) {
      targetKind = ImportTargetKind.values
          .where((kind) => kind.name == rawTargetKind)
          .firstOrNull;
      if (targetKind == null) {
        throw const LegacyImportCommitPersistenceException(
          LegacyImportCommitPersistenceFailure.invalidTaskMetadata,
        );
      }
    } else {
      throw const LegacyImportCommitPersistenceException(
        LegacyImportCommitPersistenceFailure.invalidTaskMetadata,
      );
    }

    final rawRevision =
        diagnostics[TypedImportCommitPersistence.keyReviewDraftRevision];
    final int revision;
    if (rawRevision == null) {
      revision = 0;
    } else if (rawRevision is int && rawRevision >= 0) {
      revision = rawRevision;
    } else {
      throw const LegacyImportCommitPersistenceException(
        LegacyImportCommitPersistenceFailure.invalidTaskMetadata,
      );
    }
    if (revision != guard.reviewDraftRevision) {
      throw const LegacyImportCommitPersistenceException(
        LegacyImportCommitPersistenceFailure.staleReviewDraft,
      );
    }
    final DocumentQuestionSetSeed? seed;
    try {
      seed = readDocumentQuestionSetSeed(diagnostics);
    } on DocumentQuestionSetSeedException {
      throw const LegacyImportCommitPersistenceException(
        LegacyImportCommitPersistenceFailure.invalidTaskMetadata,
      );
    }
    if (seed != null &&
        !_matchesFrozenImportTarget(row, bankName, folderName, targetKind)) {
      throw const LegacyImportCommitPersistenceException(
        LegacyImportCommitPersistenceFailure.invalidTaskMetadata,
      );
    }
    return (targetKind: targetKind, seed: seed);
  }

  Map<String, Object?>? _decodeLegacyCommitDiagnostics(Object? raw) {
    if (raw == null) return <String, Object?>{};
    if (raw is! String || raw.isEmpty) return null;
    final Object? decoded;
    try {
      decoded = jsonDecode(raw);
    } on FormatException {
      return null;
    }
    if (decoded is! Map) return null;
    final result = <String, Object?>{};
    for (final entry in decoded.entries) {
      if (entry.key is! String) return null;
      result[entry.key as String] = entry.value;
    }
    return result;
  }

  void _validateImportCommitGuard(TypedImportCommitGuard guard) {
    final guardValid = guard.taskId.trim().isNotEmpty &&
        guard.attemptToken.trim().isNotEmpty &&
        guard.attemptNumber > 0 &&
        guard.reviewDraftRevision > 0 &&
        guard.storageRoute == TypedImportCommitPersistence.typedV2RouteValue &&
        (guard.storageReason ==
                TypedImportCommitPersistence.typedCandidateReadyReasonValue ||
            guard.storageReason == snapshotReason);
    if (!guardValid) {
      throw ArgumentError('Typed import commit guard is invalid.');
    }
  }

  /// Strict persisted `import_tasks` ownership gate (P2-A, second location).
  ///
  /// Must match exactly one row. Every attempt/revision/route/reason value is
  /// decoded from the diagnostics JSON with strict types; the status must be
  /// the frozen pendingReview code and `parsed_data` must be non-null. The
  /// decoded `_importTargetKind` marker is returned so the caller can apply the
  /// frozen folder authority inside the same transaction.
  Future<({ImportTargetKind? targetKind, DocumentQuestionSetSeed? seed})>
      _validatePersistedImportTask(
    DatabaseExecutor txn,
    TypedImportCommitGuard guard,
    String bankName,
    String? folderName,
  ) async {
    final rows = await txn.query(
      'import_tasks',
      where: 'id = ?',
      whereArgs: <Object?>[guard.taskId],
      limit: 2,
    );
    if (rows.isEmpty) {
      throw const TypedImportCommitPersistenceException(
        TypedImportCommitPersistenceFailure.taskMissing,
      );
    }
    if (rows.length != 1) {
      throw const TypedImportCommitPersistenceException(
        TypedImportCommitPersistenceFailure.invalidTaskMetadata,
      );
    }
    final row = rows.single;
    final status = row['status'];
    if (status is! int ||
        status != TypedImportCommitPersistence.pendingReviewStatusCode) {
      if (status is int &&
          status == TypedImportCommitPersistence.completedStatusCode) {
        throw const TypedImportCommitPersistenceException(
          TypedImportCommitPersistenceFailure.alreadyCompleted,
        );
      }
      throw const TypedImportCommitPersistenceException(
        TypedImportCommitPersistenceFailure.taskNotPendingReview,
      );
    }
    final parsedData = row['parsed_data'];
    if (parsedData is! String || parsedData.isEmpty) {
      throw const TypedImportCommitPersistenceException(
        TypedImportCommitPersistenceFailure.invalidTaskMetadata,
      );
    }
    final diagnosticsText = row['diagnostics'];
    if (diagnosticsText is! String || diagnosticsText.isEmpty) {
      throw const TypedImportCommitPersistenceException(
        TypedImportCommitPersistenceFailure.invalidTaskMetadata,
      );
    }
    final Object? decoded;
    try {
      decoded = jsonDecode(diagnosticsText);
    } on FormatException {
      throw const TypedImportCommitPersistenceException(
        TypedImportCommitPersistenceFailure.invalidTaskMetadata,
      );
    }
    if (decoded is! Map) {
      throw const TypedImportCommitPersistenceException(
        TypedImportCommitPersistenceFailure.invalidTaskMetadata,
      );
    }
    final diagnostics = <String, Object?>{};
    for (final entry in decoded.entries) {
      if (entry.key is! String) {
        throw const TypedImportCommitPersistenceException(
          TypedImportCommitPersistenceFailure.invalidTaskMetadata,
        );
      }
      diagnostics[entry.key as String] = entry.value;
    }

    final attemptToken =
        diagnostics[TypedImportCommitPersistence.keyAttemptToken];
    if (attemptToken is! String) {
      throw const TypedImportCommitPersistenceException(
        TypedImportCommitPersistenceFailure.invalidTaskMetadata,
      );
    }
    if (attemptToken != guard.attemptToken) {
      throw const TypedImportCommitPersistenceException(
        TypedImportCommitPersistenceFailure.staleAttempt,
      );
    }

    final attemptNumber =
        diagnostics[TypedImportCommitPersistence.keyAttemptNumber];
    if (attemptNumber is! int || attemptNumber <= 0) {
      throw const TypedImportCommitPersistenceException(
        TypedImportCommitPersistenceFailure.invalidTaskMetadata,
      );
    }
    if (attemptNumber != guard.attemptNumber) {
      throw const TypedImportCommitPersistenceException(
        TypedImportCommitPersistenceFailure.staleAttempt,
      );
    }

    final attemptState =
        diagnostics[TypedImportCommitPersistence.keyAttemptState];
    if (attemptState is! String ||
        attemptState !=
            TypedImportCommitPersistence.readyForReviewAttemptStateValue) {
      throw const TypedImportCommitPersistenceException(
        TypedImportCommitPersistenceFailure.invalidTaskMetadata,
      );
    }

    final route =
        diagnostics[TypedImportCommitPersistence.keyImportStorageRoute];
    if (route is! String ||
        route != TypedImportCommitPersistence.typedV2RouteValue) {
      throw const TypedImportCommitPersistenceException(
        TypedImportCommitPersistenceFailure.invalidTaskMetadata,
      );
    }

    final reason =
        diagnostics[TypedImportCommitPersistence.keyImportStorageReason];
    if (reason is! String ||
        reason != guard.storageReason ||
        ((diagnostics[documentImportEntryMarkerKey] == snapshotEntry) !=
            (reason == snapshotReason))) {
      throw const TypedImportCommitPersistenceException(
        TypedImportCommitPersistenceFailure.invalidTaskMetadata,
      );
    }

    final rawTargetKind = diagnostics[importTargetKindMarkerKey];
    final ImportTargetKind? targetKind;
    if (rawTargetKind == null) {
      targetKind = null;
    } else if (rawTargetKind is String) {
      targetKind = ImportTargetKind.values
          .where((kind) => kind.name == rawTargetKind)
          .firstOrNull;
      if (targetKind == null) {
        throw const TypedImportCommitPersistenceException(
          TypedImportCommitPersistenceFailure.invalidTaskMetadata,
        );
      }
    } else {
      throw const TypedImportCommitPersistenceException(
        TypedImportCommitPersistenceFailure.invalidTaskMetadata,
      );
    }

    final revision =
        diagnostics[TypedImportCommitPersistence.keyReviewDraftRevision];
    if (revision is! int || revision <= 0) {
      throw const TypedImportCommitPersistenceException(
        TypedImportCommitPersistenceFailure.invalidTaskMetadata,
      );
    }
    if (revision != guard.reviewDraftRevision) {
      throw const TypedImportCommitPersistenceException(
        TypedImportCommitPersistenceFailure.staleReviewDraft,
      );
    }
    final DocumentQuestionSetSeed? seed;
    try {
      seed = readDocumentQuestionSetSeed(diagnostics,
          allowContentTransfer: reason == snapshotReason);
    } on DocumentQuestionSetSeedException {
      throw const TypedImportCommitPersistenceException(
        TypedImportCommitPersistenceFailure.invalidTaskMetadata,
      );
    }
    if (seed != null &&
        !_matchesFrozenImportTarget(row, bankName, folderName, targetKind)) {
      throw const TypedImportCommitPersistenceException(
        TypedImportCommitPersistenceFailure.invalidTaskMetadata,
      );
    }
    return (targetKind: targetKind, seed: seed);
  }

  /// A captured v4 commit stays bound to the whole frozen target: the
  /// persisted kind must be present, the bank must equal the persisted bank,
  /// and a proposed bank must keep the folder frozen at task creation.
  bool _matchesFrozenImportTarget(
    Map<String, Object?> row,
    String bankName,
    String? folderName,
    ImportTargetKind? targetKind,
  ) {
    if (targetKind == null || row['bank_name'] != bankName) return false;
    if (targetKind != ImportTargetKind.proposedNew) return true;
    final frozen =
        row['folder_name'] is String ? row['folder_name']! as String : null;
    return _normalizedFolderName(folderName) == _normalizedFolderName(frozen);
  }

  String? _normalizedFolderName(String? value) {
    final trimmed = value?.trim() ?? '';
    return trimmed.isEmpty ? null : trimmed;
  }

  /// Shared V2 freeze step used by both public typed write APIs.
  List<FrozenQuestionV2Write> _freezeV2Writes({
    required String bankName,
    required List<QuestionDraftV2> questions,
    required int createdAt,
  }) {
    return <FrozenQuestionV2Write>[
      for (final draft in questions)
        _mapper.freezeForWrite(
          storageId: _uuid.v4(),
          bankName: bankName,
          createdAt: createdAt,
          draft: draft,
        ),
    ];
  }

  /// Shared in-transaction V2 batch write: parent rows, sidecar rows, initial
  /// review states and the already-resolved folder mapping upsert.
  Future<void> _writeFrozenV2Batch(
    DatabaseExecutor txn, {
    required String bankName,
    required String? resolvedFolderName,
    required List<FrozenQuestionV2Write> frozenWrites,
    required Set<ContentAssetIdentity> assetIdentities,
  }) async {
    await const TypedQuestionBatchWriter().write(txn,
        bankName: bankName,
        resolvedFolderName: resolvedFolderName,
        frozenWrites: frozenWrites,
        assetIdentities: assetIdentities);
  }

  /// Folder-mapping decision of a task-bound import commit, resolved on the
  /// caller's [DatabaseExecutor] so the enforced rule and the insert share the
  /// transaction snapshot.
  ///
  /// The persisted `_importTargetKind` marker owns the authority:
  ///
  /// - [ImportTargetKind.existing] returns null: the import only appends
  ///   questions to the selected bank, whose current `bank_folders` mapping
  ///   stays untouched. The frozen folder name is display context only; it may
  ///   not move a bank the user has already reorganized.
  /// - [ImportTargetKind.proposedNew] requires the name to still be unused in
  ///   the same transaction, so a proposal that another task/user created in
  ///   the meantime fails closed instead of silently appending to a bank the
  ///   user never selected, and otherwise creates the frozen folder mapping
  ///   with the new bank;
  /// - an absent marker keeps the compatible save-location flow where the
  ///   caller-supplied folder name is an explicit user choice.
  Future<String?> _resolveImportCommitFolder(
    DatabaseExecutor executor, {
    required String bankName,
    required String? folderName,
    required ImportTargetKind? targetKind,
  }) async {
    if (targetKind == ImportTargetKind.existing) return null;
    if (targetKind == ImportTargetKind.proposedNew &&
        await _bankAlreadyExists(executor, bankName)) {
      throw const _ProposedImportBankExistsException();
    }
    return _resolveV2FolderAction(executor, bankName, folderName);
  }

  Future<bool> _bankAlreadyExists(
    DatabaseExecutor executor,
    String bankName,
  ) async {
    final rows = await executor.query(
      'questions',
      columns: <String>['id'],
      where: 'bank_name = ?',
      whereArgs: <Object?>[bankName],
      limit: 1,
    );
    return rows.isNotEmpty;
  }

  /// Frozen typed-save folder rule. An explicit non-empty folder name wins;
  /// otherwise the bank keeps its own name only when it already exists as a
  /// custom folder or as a folder mapped inside `bank_folders`. The
  /// `custom_folders` table is never created here; it is consulted only when
  /// sqlite_master reports that it exists. All reads run on the caller's
  /// [DatabaseExecutor] so they share the active transaction snapshot.
  Future<String?> _resolveV2FolderAction(
    DatabaseExecutor executor,
    String bankName,
    String? folderName,
  ) async {
    final trimmedFolderName = folderName?.trim() ?? '';
    if (trimmedFolderName.isNotEmpty) return trimmedFolderName;

    final customFoldersTable = await executor.rawQuery(
      "SELECT name FROM sqlite_master WHERE type = 'table' "
      "AND name = 'custom_folders'",
    );
    if (customFoldersTable.isNotEmpty) {
      final customMatch = await executor.query(
        'custom_folders',
        columns: ['name'],
        where: 'name = ?',
        whereArgs: [bankName],
        limit: 1,
      );
      if (customMatch.isNotEmpty) return bankName;
    }

    final folderMatch = await executor.query(
      'bank_folders',
      columns: ['folder_name'],
      where: 'folder_name = ?',
      whereArgs: [bankName],
      limit: 1,
    );
    if (folderMatch.isNotEmpty) return bankName;

    return null;
  }

  Future<SubjectTreeIndex> getSubjectTreeIndex() async {
    return SubjectTreeIndex.fromRawTree(await getSubjectTree());
  }

  Future<List<String>> getAvailableBanksAndFolders() async {
    final index = await getSubjectTreeIndex();
    return index.availableBanksAndFolders;
  }

  Future<List<String>> getAvailableFolders() async {
    final index = await getSubjectTreeIndex();
    return index.availableFolders;
  }

  @override
  Future<List<String>> listAvailableFolders() => getAvailableFolders();

  @override
  Future<List<ImportTargetSummary>> listImportTargets() async {
    final db = await _databaseHelper.database;
    final rows = await db.rawQuery('''
      SELECT q.bank_name, bf.folder_name, COUNT(q.id) AS question_count
      FROM questions q
      LEFT JOIN bank_folders bf ON bf.bank_name = q.bank_name
      GROUP BY q.bank_name, bf.folder_name
      ORDER BY q.bank_name COLLATE NOCASE
    ''');
    return List<ImportTargetSummary>.unmodifiable(
        rows.map((row) => ImportTargetSummary(
              bankName: row['bank_name'] as String,
              folderName: row['folder_name'] as String?,
              questionCount: (row['question_count'] as num?)?.toInt() ?? 0,
            )));
  }

  @override
  Future<List<QuestionPresentationRead>> listQuestionsForBank(
    String bankName,
  ) async {
    final rows = await getPersistedQuestionsByBank(bankName);
    return List<QuestionPresentationRead>.unmodifiable(
      rows.map(_toQuestionPresentationRead),
    );
  }

  @override
  Future<QuestionListPage> readQuestionListPage(String bankName,
      {QuestionListCursor? after}) async {
    final bank = bankName.trim();
    if (bank.isEmpty) throw ArgumentError('Bank name is required.');
    final db = await _databaseHelper.database;
    final wrongBook = bank == _globalWrongBookBankName;
    // Page reads opt into the partial index. Legacy bank queries retain their
    // existing index choices and tie order.
    final membership = wrongBook
        ? 'FROM questions q LEFT JOIN review_states r ON r.question_id = q.id WHERE $_wrongBookMembership'
        : "FROM questions q WHERE q.bank_name = ?1 AND q.bank_name <> ''";
    final scopeArgs = <Object?>[if (!wrongBook) bank];
    final sortTime =
        wrongBook ? 'COALESCE(r.last_lapse_time, 0)' : 'q.created_at';
    const sortId = "COALESCE(q.id, '')";
    final cursor = switch (after) {
      null => null,
      _SqlQuestionListCursor cursor => cursor,
      _ => throw ArgumentError('Invalid question list cursor.'),
    };
    final keys = 'SELECT q.rowid AS row_key, $sortTime AS sort_time, '
        '$sortId AS sort_id $membership';
    final cursorFilter = wrongBook && cursor != null
        ? 'AND ($sortTime, $sortId, q.rowid) < '
            '(${cursor.timeParameter(1)}, ${cursor.idParameter(2)}, ?3)'
        : '';
    final pageKeys = !wrongBook && cursor != null
        ? _ordinaryQuestionListContinuation(keys, sortId, cursor)
        : '$keys $cursorFilter ORDER BY $_questionListOrder LIMIT ?';
    final cursorTime = wrongBook
        ? _SqlQuestionListCursor.selectKey('sort_time')
        : 'page.sort_time';
    final cursorId = _SqlQuestionListCursor.selectKey('sort_id');
    final countOrdinaryBank = !wrongBook && cursor == null;

    Future<QuestionListPage> read(DatabaseExecutor reader, int? count) async {
      // The uncorrelated first-page count shares the SQLite statement's
      // snapshot even on read-only sqflite handles that elide BEGIN.
      final rows = await reader.rawQuery("""
        WITH page AS ($pageKeys)
        SELECT q.*, page.row_key, $cursorTime, $cursorId,
          ${countOrdinaryBank ? '(SELECT COUNT(*) $membership) AS bank_count,' : ''}
          ${wrongBook ? 'r.lapses, r.difficulty, r.stability, r.last_lapse_time,' : ''}
          p.payload_schema_version AS ${QuestionV2PersistenceMapper.payloadSchemaVersionAlias},
          p.payload_json AS ${QuestionV2PersistenceMapper.payloadJsonAlias}
        FROM page JOIN questions q ON q.rowid = page.row_key
        ${wrongBook ? 'LEFT JOIN review_states r ON r.question_id = q.id' : ''}
        LEFT JOIN question_v2_payloads p ON p.question_id = q.id
        ORDER BY page.sort_time DESC, page.sort_id DESC, page.row_key DESC
      """, [
        ...scopeArgs,
        if (cursor != null) ...cursor._values,
        QuestionListPage.size
      ]);
      if (countOrdinaryBank) {
        count = rows.isEmpty ? 0 : rows.first['bank_count'] as int;
      }
      final questions = List<QuestionPresentationRead>.unmodifiable(
        rows.map((row) => _toQuestionPresentationRead(
            _attachReviewMetrics(_mapper.decodeJoinedRow(row), row))),
      );
      final more = rows.length == QuestionListPage.size && rows.length != count;
      return QuestionListPage(questions,
          bankCount: count,
          next: more ? _SqlQuestionListCursor(rows.last) : null);
    }

    if (after != null) return read(db, null);
    return db.transaction((txn) async {
      if (countOrdinaryBank) return read(txn, null);
      final counts =
          await txn.rawQuery('SELECT COUNT(*) AS n $membership', scopeArgs);
      return read(txn, counts.single['n'] as int);
    }, exclusive: false);
  }

  QuestionPresentationRead _toQuestionPresentationRead(
    PersistedQuestion row,
  ) {
    final metrics = row.reviewMetrics;
    final reviewMetrics = metrics == null
        ? null
        : QuestionPresentationReviewMetrics(
            lapses: metrics.lapses,
            difficulty: metrics.difficulty,
            stability: metrics.stability,
            lastLapseTime: metrics.lastLapseTime,
          );
    return switch (row) {
      TypedPersistedQuestion(:final draft) => TypedQuestionPresentationRead(
          storageId: row.storageId,
          bankName: row.bankName,
          createdAt: row.createdAt,
          draft: draft,
          reviewMetrics: reviewMetrics,
        ),
      LegacyPersistedQuestion(:final question) =>
        LegacyQuestionPresentationRead(
          storageId: row.storageId,
          bankName: row.bankName,
          createdAt: row.createdAt,
          type: question.type,
          content: question.content,
          options: question.options,
          answer: question.answer,
          explanation: question.explanation,
          rawExplanation: question.rawExplanation,
          reviewMetrics: reviewMetrics,
        ),
    };
  }

  @override
  Future<void> deleteQuestion(String id) async {
    try {
      await _databaseHelper.deleteSingleQuestion(id);
    } on QuestionDeletePersistenceException catch (error) {
      throw switch (error.failure) {
        QuestionDeletePersistenceFailure.examReferenced =>
          const QuestionDeleteException(QuestionDeleteFailure.examReferenced),
        QuestionDeletePersistenceFailure.referenceCheckUnavailable =>
          const QuestionDeleteException(QuestionDeleteFailure.unavailable),
        QuestionDeletePersistenceFailure.transactionFailed =>
          const QuestionDeleteException(
              QuestionDeleteFailure.transactionFailed),
      };
    } catch (_) {
      throw const QuestionDeleteException(
        QuestionDeleteFailure.transactionFailed,
      );
    }
  }

  /// Delete an entire question bank and clear the current-bank cache if needed.
  @override
  Future<void> deleteQuestionBank(String bankName) async {
    try {
      await _databaseHelper.deleteQuestionBank(bankName);
    } on QuestionBankDeletePersistenceException catch (error) {
      throw switch (error.failure) {
        QuestionBankDeletePersistenceFailure.examReferenced =>
          const QuestionBankDeleteException(
            QuestionBankDeleteFailure.examReferenced,
          ),
        QuestionBankDeletePersistenceFailure.referenceCheckUnavailable =>
          const QuestionBankDeleteException(
            QuestionBankDeleteFailure.unavailable,
          ),
        QuestionBankDeletePersistenceFailure.transactionFailed =>
          const QuestionBankDeleteException(
            QuestionBankDeleteFailure.transactionFailed,
          ),
      };
    } catch (_) {
      throw const QuestionBankDeleteException(
        QuestionBankDeleteFailure.transactionFailed,
      );
    }
    SettingsRepository.instance.clearCurrentBankCache();
  }

  // ---------------------------------------------------------------------------
  // Subject-tree & folder management
  // Advanced data structure: the tree is now modelled by SubjectTreeIndex,
  // providing robust normalization, duplicate protection, and unmodifiable indices.
  // ---------------------------------------------------------------------------

  Future<Map<String, List<Map<String, dynamic>>>> getSubjectTree() {
    // The legacy tree reader repairs missing review states and folder tables.
    return BackupRestoreMutationGate.instance
        .runMutation(_databaseHelper.getSubjectTree);
  }

  @override
  Future<void> addCustomFolder(String folderName) {
    return _databaseHelper.addCustomFolder(folderName);
  }

  @override
  Future<void> updateBankFolder(String bankName, String folderName) {
    return _databaseHelper.updateBankFolder(bankName, folderName);
  }

  Future<String> getFolderForBank(String bankName) {
    return _databaseHelper.getFolderForBank(bankName);
  }

  // ---------------------------------------------------------------------------
  // Question read / edit
  // ---------------------------------------------------------------------------

  /// Typed dual-read: V2 sidecar rows decode through the persistence mapper;
  /// wholly legacy rows fall back to [LegacyPersistedQuestion]. Any corrupt,
  /// partial, or unsafe sidecar fails the whole list without V1 fallback.
  Future<List<PersistedQuestion>> getPersistedQuestionsByBank(
    String bankName,
  ) async {
    final trimmedBankName = bankName.trim();
    if (trimmedBankName.isEmpty) {
      throw ArgumentError('Bank name is required.');
    }

    final db = await _databaseHelper.database;
    final rows = trimmedBankName == _globalWrongBookBankName
        ? await _queryWrongBookRows(db)
        : await db.rawQuery('''
            SELECT q.*,
                   p.payload_schema_version AS ${QuestionV2PersistenceMapper.payloadSchemaVersionAlias},
                   p.payload_json AS ${QuestionV2PersistenceMapper.payloadJsonAlias}
            FROM questions q
            LEFT JOIN question_v2_payloads p ON q.id = p.question_id
            WHERE q.bank_name = ?
            ORDER BY q.created_at DESC
          ''', [trimmedBankName]);

    return rows
        .map((row) => _attachReviewMetrics(_mapper.decodeJoinedRow(row), row))
        .toList(growable: false);
  }

  /// Typed dual-read for one explicit ordered id list.
  ///
  /// Returns rows in caller order; missing ids produce no row. Decoding
  /// follows the same strict typed/legacy union rules as the bank read, and
  /// a corrupt/unsafe sidecar fails the whole list without V1 fallback.
  Future<List<PersistedQuestion>> getPersistedQuestionsByIds(
    Iterable<String> storageIds,
  ) async {
    final ids = storageIds.toList(growable: false);
    if (ids.isEmpty) return const <PersistedQuestion>[];
    final placeholders = List<String>.filled(ids.length, '?').join(', ');
    final db = await _databaseHelper.database;
    final rows = await db.rawQuery('''
            SELECT q.*,
                   p.payload_schema_version AS ${QuestionV2PersistenceMapper.payloadSchemaVersionAlias},
                   p.payload_json AS ${QuestionV2PersistenceMapper.payloadJsonAlias}
            FROM questions q
            LEFT JOIN question_v2_payloads p ON q.id = p.question_id
            WHERE q.id IN ($placeholders)
          ''', ids);
    final byId = <String, PersistedQuestion>{
      for (final row in rows)
        (row['id']! as String): _attachReviewMetrics(
          _mapper.decodeJoinedRow(row),
          row,
        ),
    };
    return List<PersistedQuestion>.unmodifiable(
      ids.map((id) => byId[id]).whereType<PersistedQuestion>(),
    );
  }

  /// Typed wrong-book read: lapsed rows from every bank with their review
  /// metrics. Wrong-book filtering (`lapses > 0`) and ordering (last lapse
  /// time descending) stay in SQL at the repository boundary; the UI never
  /// joins `review_states` itself.
  Future<List<PersistedQuestion>> getPersistedWrongQuestions() async {
    final db = await _databaseHelper.database;
    final rows = await _queryWrongBookRows(db);
    return rows
        .map((row) => _attachReviewMetrics(_mapper.decodeJoinedRow(row), row))
        .toList(growable: false);
  }

  // ---------------------------------------------------------------------------
  // T0 read-only study query seam (additive)
  //
  // These read APIs back the application study query layer. They are purely
  // additive: existing method signatures, behavior, and semantics are
  // untouched. Every failure crosses the boundary as a safe
  // [StudyQueryRepositoryException]; corrupt or unsafe V2 sidecars hard-fail
  // without any V1 fallback, and database failures map to the fixed
  // `unavailable` code with no SQL, path, or raw cause.
  // ---------------------------------------------------------------------------

  @override
  Future<StudyPage<QuestionBankSummary>> listStudyQuestionBanks({
    required int nowUnixSeconds,
    required int limit,
    String? afterBankName,
  }) {
    return _studyQuery((db) async {
      late final encoding = _BankNameEncoding.read(db);
      final rows = await db.rawQuery(
        '''
        SELECT q.bank_name,
               CASE WHEN length(CAST(q.bank_name AS BLOB)) <= ${OpaqueCursor.maxEncodedLength * 2}
                    THEN CAST(q.bank_name AS BLOB) END AS bank_key,
               COALESCE(bf.folder_name, ?) AS folder_name,
               COUNT(q.id) AS question_count,
               COALESCE(SUM(CASE WHEN rs.next_review_time <= ? THEN 1 ELSE 0 END), 0) AS due_count,
               COALESCE(SUM(CASE WHEN rs.state = 3 THEN 1 ELSE 0 END), 0) AS mastered_count
        FROM questions q
        LEFT JOIN bank_folders bf ON bf.bank_name = q.bank_name
        LEFT JOIN review_states rs ON rs.question_id = q.id
        ${afterBankName == null ? '' : "WHERE q.bank_name COLLATE BINARY > ('' || ?)"}
        GROUP BY q.bank_name, bf.folder_name
        ORDER BY q.bank_name COLLATE BINARY ASC
        LIMIT ?
      ''',
        <Object?>[
          _uncategorizedFolderName,
          nowUnixSeconds,
          if (afterBankName != null) (await encoding).encode(afterBankName),
          limit + 1,
        ],
      );
      String? nextKey;
      if (rows.length > limit) {
        // A representable token needs at most two database bytes per encoded
        // character (UTF-16). Avoid doubling large display rows on native cursors.
        final bytes = rows[limit - 1]['bank_key'] as Uint8List?;
        if (bytes == null) throw const FormatException('Oversized bank key');
        nextKey = (await encoding).decode(bytes);
      }
      return _bankPageFromRows(rows, limit, nextKey);
    });
  }

  @override
  Future<StudyPage<StudyQuestionRead>> searchStudyQuestions({
    required String bankName,
    required String query,
    required int nowUnixSeconds,
    required int limit,
    int? afterCreatedAt,
    String? afterId,
  }) async {
    final pattern = '%${_escapeLikePattern(query)}%';
    final rows = await _studyQuery((db) {
      return db.rawQuery(
        '''
        SELECT q.*, r.state, r.difficulty, r.stability, r.reps,
               r.next_review_time, r.lapses, r.last_lapse_time,
               p.payload_schema_version AS ${QuestionV2PersistenceMapper.payloadSchemaVersionAlias},
               p.payload_json AS ${QuestionV2PersistenceMapper.payloadJsonAlias}
        FROM questions q
        LEFT JOIN review_states r ON r.question_id = q.id
        LEFT JOIN question_v2_payloads p ON p.question_id = q.id
        WHERE q.bank_name = ?
          AND (q.content LIKE ? ESCAPE '\\' OR q.explanation LIKE ? ESCAPE '\\')
          AND (? IS NULL OR q.created_at < ?
               OR (q.created_at = ? AND q.id < ?))
        ORDER BY q.created_at DESC, q.id DESC
        LIMIT ?
      ''',
        <Object?>[
          bankName,
          pattern,
          pattern,
          afterCreatedAt,
          afterCreatedAt,
          afterCreatedAt,
          afterId,
          limit + 1,
        ],
      );
    });
    return _studyPageFromRows(rows, limit, nowUnixSeconds);
  }

  @override
  Future<StudyQuestionRead?> getStudyQuestionDetail(
    String questionId, {
    required int nowUnixSeconds,
  }) async {
    final rows = await _studyQuery((db) {
      return db.rawQuery(
        '''
        SELECT q.*, r.state, r.difficulty, r.stability, r.reps,
               r.next_review_time, r.lapses, r.last_lapse_time,
               p.payload_schema_version AS ${QuestionV2PersistenceMapper.payloadSchemaVersionAlias},
               p.payload_json AS ${QuestionV2PersistenceMapper.payloadJsonAlias}
        FROM questions q
        LEFT JOIN review_states r ON r.question_id = q.id
        LEFT JOIN question_v2_payloads p ON p.question_id = q.id
        WHERE q.id = ?
        LIMIT 2
      ''',
        <Object?>[questionId],
      );
    });
    if (rows.isEmpty) return null;
    final row = rows.single;
    return _toStudyRead(_decodeJoinedForStudy(row), row, nowUnixSeconds);
  }

  @override
  Future<StudyPage<StudyQuestionRead>> listStudyWeakQuestions({
    required int nowUnixSeconds,
    required int limit,
    String? bankName,
    int? afterLastLapseTime,
    String? afterId,
  }) async {
    final rows = await _studyQuery((db) {
      return db.rawQuery(
        '''
        SELECT q.*, r.state, r.difficulty, r.stability, r.reps,
               r.next_review_time, r.lapses, r.last_lapse_time,
               p.payload_schema_version AS ${QuestionV2PersistenceMapper.payloadSchemaVersionAlias},
               p.payload_json AS ${QuestionV2PersistenceMapper.payloadJsonAlias}
        FROM questions q
        JOIN review_states r ON r.question_id = q.id
        LEFT JOIN question_v2_payloads p ON p.question_id = q.id
        WHERE r.lapses > 0
          AND (? IS NULL OR q.bank_name = ?)
          AND (? IS NULL OR COALESCE(r.last_lapse_time, 0) < ?
               OR (COALESCE(r.last_lapse_time, 0) = ? AND q.id < ?))
        ORDER BY COALESCE(r.last_lapse_time, 0) DESC, q.id DESC
        LIMIT ?
      ''',
        <Object?>[
          bankName,
          bankName,
          afterLastLapseTime,
          afterLastLapseTime,
          afterLastLapseTime,
          afterId,
          limit + 1,
        ],
      );
    });
    return _studyPageFromRows(rows, limit, nowUnixSeconds);
  }

  /// Runs one study query with the fixed boundary failure mapping. Only
  /// [StudyQueryRepositoryException] and [DatabaseException] are translated;
  /// mapper corruption is mapped by [_decodeJoinedForStudy] inside the query.
  Future<T> _studyQuery<T>(
    Future<T> Function(Database db) query,
  ) async {
    try {
      final db = await _databaseHelper.database;
      return await query(db);
    } on StudyQueryRepositoryException {
      rethrow;
    } on DatabaseRuntimeException {
      throw const StudyQueryRepositoryException(
        StudyQueryRepositoryFailure.unavailable,
      );
    } on DatabaseException {
      throw const StudyQueryRepositoryException(
        StudyQueryRepositoryFailure.unavailable,
      );
    }
  }

  StudyPage<QuestionBankSummary> _bankPageFromRows(
    List<Map<String, Object?>> rows,
    int limit,
    String? nextKey,
  ) {
    final items = rows.take(limit).map((row) {
      return QuestionBankSummary(
        bankName: row['bank_name']! as String,
        folderName: row['folder_name']! as String,
        questionCount: (row['question_count'] as num?)?.toInt() ?? 0,
        dueCount: (row['due_count'] as num?)?.toInt() ?? 0,
        masteredCount: (row['mastered_count'] as num?)?.toInt() ?? 0,
      );
    }).toList(growable: false);
    return StudyPage.byTextKey(items: items, nextTextKey: nextKey);
  }

  StudyPage<StudyQuestionRead> _studyPageFromRows(
    List<Map<String, Object?>> rows,
    int limit,
    int nowUnixSeconds,
  ) {
    final hasMore = rows.length > limit;
    final items = rows.take(limit).map((row) {
      return _toStudyRead(_decodeJoinedForStudy(row), row, nowUnixSeconds);
    }).toList(growable: false);
    return StudyPage(items: items, hasMore: hasMore);
  }

  /// Strict typed-aware decode with the fixed repository failure mapping.
  /// A corrupt, partial, or unsafe sidecar never falls back to V1.
  PersistedQuestion _decodeJoinedForStudy(Map<String, Object?> row) {
    try {
      return _mapper.decodeJoinedRow(row);
    } on QuestionV2PayloadException {
      throw const StudyQueryRepositoryException(
        StudyQueryRepositoryFailure.corruptPayload,
      );
    }
  }

  StudyQuestionRead _toStudyRead(
    PersistedQuestion question,
    Map<String, Object?> row,
    int nowUnixSeconds,
  ) {
    final review = _studyReviewFromRow(row, nowUnixSeconds);
    return switch (question) {
      TypedPersistedQuestion(
        :final storageId,
        :final bankName,
        :final createdAt,
        :final draft,
      ) =>
        TypedStudyQuestionRead(
          questionId: storageId,
          bankName: bankName,
          createdAt: createdAt,
          draft: draft,
          review: review,
        ),
      LegacyPersistedQuestion(question: final legacy) =>
        LegacyStudyQuestionRead(
          questionId: legacy.id ?? '',
          bankName: legacy.bankName,
          createdAt: legacy.createdAt,
          stemText: legacy.content,
          optionsText: legacy.options ?? '[]',
          answerText: legacy.answer,
          explanationText: legacy.explanation,
          legacyType: legacy.type,
          review: review,
        ),
    };
  }

  StudyQuestionReviewState _studyReviewFromRow(
    Map<String, Object?> row,
    int nowUnixSeconds,
  ) {
    final metrics = _decodeReviewMetrics(row);
    final nextReviewTime = row['next_review_time'];
    final nextReviewSeconds =
        nextReviewTime is num ? nextReviewTime.toInt() : 0;
    final lastLapse = metrics?.lastLapseTime ?? 0;
    return StudyQuestionReviewState(
      due: row['state'] == 0 ||
          (nextReviewSeconds > 0 && nextReviewSeconds <= nowUnixSeconds),
      lapseCount: metrics?.lapses ?? 0,
      difficulty: metrics?.difficulty ?? 0.0,
      lastLapseTime: lastLapse > 0 ? lastLapse : null,
    );
  }

  /// Escapes SQLite LIKE wildcards so user search text matches literally.
  static String _escapeLikePattern(String value) {
    return value
        .replaceAll(r'\', r'\\')
        .replaceAll('%', r'\%')
        .replaceAll('_', r'\_');
  }

  static const _wrongBookMembership = '''(
        EXISTS (
          SELECT 1 FROM answer_attempts aa
          WHERE aa.question_id = q.id AND aa.correctness = 0
        )
        OR (r.lapses IS NOT NULL AND r.lapses > 0)
      )''';

  Future<List<Map<String, Object?>>> _queryWrongBookRows(Database db) {
    return db.rawQuery('''
      SELECT q.*,
             r.lapses,
             r.difficulty,
             r.stability,
             r.last_lapse_time,
             p.payload_schema_version AS ${QuestionV2PersistenceMapper.payloadSchemaVersionAlias},
             p.payload_json AS ${QuestionV2PersistenceMapper.payloadJsonAlias}
      FROM questions q
      LEFT JOIN review_states r ON q.id = r.question_id
      LEFT JOIN question_v2_payloads p ON q.id = p.question_id
      WHERE $_wrongBookMembership
      ORDER BY COALESCE(r.last_lapse_time, 0) DESC, q.id DESC
    ''');
  }

  /// Projects the joined `review_states` columns into [PersistedQuestionReviewMetrics].
  /// Returns null when the read did not join `review_states` (regular bank
  /// list). Presentation metrics decode leniently: wrong types or missing
  /// values degrade to zero rather than failing the whole list.
  PersistedQuestionReviewMetrics? _decodeReviewMetrics(
    Map<String, Object?> row,
  ) {
    final lapses = row['lapses'];
    final difficulty = row['difficulty'];
    final stability = row['stability'];
    final lastLapseTime = row['last_lapse_time'];
    if (lapses == null &&
        difficulty == null &&
        stability == null &&
        lastLapseTime == null) {
      return null;
    }
    return PersistedQuestionReviewMetrics(
      lapses: lapses is num ? lapses.toInt() : 0,
      difficulty: difficulty is num ? difficulty.toDouble() : 0.0,
      stability: stability is num ? stability.toDouble() : 0.0,
      lastLapseTime: lastLapseTime is num ? lastLapseTime.toInt() : 0,
    );
  }

  /// Rebuilds the decoded union row with review metrics when the read joined
  /// `review_states`; otherwise returns the decoded row unchanged.
  PersistedQuestion _attachReviewMetrics(
    PersistedQuestion question,
    Map<String, Object?> row,
  ) {
    final metrics = _decodeReviewMetrics(row);
    if (metrics == null) return question;
    return switch (question) {
      TypedPersistedQuestion(
        :final storageId,
        :final bankName,
        :final createdAt,
        :final draft,
      ) =>
        TypedPersistedQuestion(
          storageId: storageId,
          bankName: bankName,
          createdAt: createdAt,
          draft: draft,
          reviewMetrics: metrics,
        ),
      LegacyPersistedQuestion(:final question) => LegacyPersistedQuestion(
          question: question,
          reviewMetrics: metrics,
        ),
    };
  }

  @override
  Future<void> updateQuestion(Map<String, dynamic> question) {
    return _databaseHelper.updateQuestion(question);
  }

  /// Atomic typed manual answer mutation (P5.1).
  ///
  /// Opens one SQLite transaction and delegates the strict joined-row read,
  /// structural compare-and-set, answer validation, privacy admission and
  /// the atomic sidecar/V1 `standard_answer` update to the shared
  /// [TypedAnswerPersistenceKernel] on the caller-owned transaction. Each
  /// UPDATE must touch exactly one row and `review_states` is never
  /// modified. Every failure throws [TypedAnswerMutationException] with zero
  /// writes.
  @override
  Future<void> updateTypedAnswer({
    required String storageId,
    required QuestionDraftV2 expectedDraft,
    required QuestionAnswer? newAnswer,
  }) async {
    final lease = BackupRestoreMutationGate.instance.acquireMutationLease();
    try {
      final db = await _databaseHelper.database;
      await db.transaction((txn) async {
        await _typedAnswerKernel.applyAnswerUpdate(
          txn: _TypedAnswerTxnExecutor(txn),
          storageId: storageId,
          expectedDraft: expectedDraft,
          newAnswer: newAnswer,
        );
      });
    } on TypedAnswerMutationException {
      rethrow;
    } on DatabaseException {
      throw const TypedAnswerMutationException(
        TypedAnswerMutationFailure.transactionFailed,
      );
    } finally {
      lease.release();
    }
  }

  Future<List<Map<String, dynamic>>> getQuestionBanksSummary() {
    return _databaseHelper.getQuestionBanksSummary();
  }

  // ---------------------------------------------------------------------------
  // Pomodoro session
  // ---------------------------------------------------------------------------

  @override
  Future<void> insertPomodoroSession(Map<String, dynamic> session) {
    return _databaseHelper.insertPomodoroSession(session);
  }

  // ---------------------------------------------------------------------------
  // Heatmap
  // ---------------------------------------------------------------------------

  /// Returns a date → review-count map for the activity heatmap.
  Future<Map<DateTime, int>> getHeatmapData() {
    return _databaseHelper.getHeatmapData();
  }

  // ---------------------------------------------------------------------------
  // Preview-question persistence
  // Replaces the inline DatabaseHelper.instance.database usage in practice_page.
  // ---------------------------------------------------------------------------

  @override
  Future<void> savePreviewQuestion(Map<String, dynamic> question) async {
    final db = await _databaseHelper.database;
    final now = DateTime.now().toUtc().millisecondsSinceEpoch ~/ 1000;

    final rawId = (question['id'] as String?) ?? _uuid.v4();
    final cleanId = rawId.replaceAll('preview_', '');
    final type = (question['type'] as int?) ?? 0;

    final content = (question['content'] as String?)?.trim() ?? '';
    final options = question['options'] as String? ?? '[]';
    final answer = (question['standard_answer'] as String?)?.trim() ?? '';
    final bankName = (question['bank_name'] as String?)?.trim() ?? '默认题库';

    final row = <String, dynamic>{
      'id': cleanId,
      'type': type,
      'content': content.isEmpty ? '无题干' : content,
      'options': options,
      'standard_answer': answer.isEmpty ? '暂无答案' : answer,
      'created_at': now,
      'bank_name': bankName.isEmpty ? '默认题库' : bankName,
    };

    await db.transaction((txn) async {
      // A preview id that collides with a typed row must never REPLACE the
      // typed parent or cascade its sidecar away.
      final sidecar = await txn.query(
        'question_v2_payloads',
        columns: ['question_id'],
        where: 'question_id = ?',
        whereArgs: [cleanId],
        limit: 1,
      );
      if (sidecar.isNotEmpty) {
        throw const QuestionV2LegacyMutationBlockedException();
      }
      final oldRows = await txn.query('questions',
          columns: ['bank_name'], where: 'id = ?', whereArgs: [cleanId]);
      final affectedBanks = [
        ...oldRows.map((old) => old['bank_name']).whereType<String>(),
        row['bank_name'] as String,
      ];
      await reconcilePreexistingTrainingBindingDrift(txn,
          affectedBankNames: affectedBanks);
      await txn.insert(
        'questions',
        row,
        conflictAlgorithm: ConflictAlgorithm.replace,
      );
      await txn.insert(
        'review_states',
        {
          'question_id': cleanId,
          'state': 0,
          'difficulty': 5.0,
          'stability': 0.0,
          'next_review_time': now,
          'reps': 0,
          'lapses': 0,
        },
        conflictAlgorithm: ConflictAlgorithm.ignore,
      );
      await invalidateTrainingBindingsAtFinalState(txn,
          affectedBankNames: affectedBanks);
    });
  }

  Map<String, dynamic> _questionToRow(
    QuestionDraft question, {
    required String bankName,
    required int createdAt,
  }) {
    final explanation = AiDataSanitizer.cleanLatexBeforeDB(
      question.explanation,
    );
    final answer = AiDataSanitizer.cleanLatexBeforeDB(
      question.standardAnswer,
    );

    return {
      'id': _uuid.v4(),
      'bank_name': bankName,
      'type': question.type.code,
      'content': AiDataSanitizer.cleanLatexBeforeDB(
        question.content.trim().isEmpty ? '无题干' : question.content,
      ),
      'options': jsonEncode(
        question.options
            .map(AiDataSanitizer.cleanLatexBeforeDB)
            .toList(growable: false),
      ),
      'standard_answer': '$answer|||$explanation',
      'explanation': explanation,
      'raw_explanation': question.rawExplanation == null
          ? null
          : AiDataSanitizer.cleanLatexBeforeDB(question.rawExplanation!),
      'created_at': createdAt,
    };
  }

  Map<String, dynamic> _initialReviewState(String questionId) {
    return TypedQuestionBatchWriter.initialReviewState(questionId);
  }

  Future<void> _syncBankFolder(String bankName, String? folderName) async {
    final trimmedFolderName = folderName?.trim() ?? '';
    if (trimmedFolderName.isNotEmpty) {
      await _databaseHelper.updateBankFolder(bankName, trimmedFolderName);
      return;
    }

    if (await _folderExists(bankName)) {
      await _databaseHelper.updateBankFolder(bankName, bankName);
    }
  }

  Future<bool> _folderExists(String name) async {
    await getSubjectTree();
    final db = await _databaseHelper.database;
    final customFolders = await db.query(
      'custom_folders',
      where: 'name = ?',
      whereArgs: [name],
      limit: 1,
    );
    if (customFolders.isNotEmpty) return true;

    final bankFolders = await db.query(
      'bank_folders',
      where: 'folder_name = ?',
      whereArgs: [name],
      limit: 1,
    );
    return bankFolders.isNotEmpty;
  }

  // Get recent wrong questions for AI engine
  Future<List<Map<String, dynamic>>> getRecentWrongQuestions({int limit = 30}) {
    return _databaseHelper.getRecentWrongQuestions(limit: limit);
  }
}

/// Failure taxonomy of the frozen typed V2 write boundary.
enum QuestionV2WriteFailure { transactionFailed }

/// Raised when a typed V2 batch cannot be written atomically. The exception
/// retains no raw cause, message, SQL, arguments, bank, folder, or content.
final class QuestionV2WriteException implements Exception {
  const QuestionV2WriteException(this.failure);

  final QuestionV2WriteFailure failure;

  @override
  String toString() {
    final detail = switch (failure) {
      QuestionV2WriteFailure.transactionFailed =>
        'The typed question batch cannot be written atomically.',
    };
    return 'QuestionV2WriteException(${failure.name}): $detail';
  }
}

/// Internal in-transaction signal: a proposed import bank already exists, so
/// the frozen-target proposal must fail closed with zero writes. Each import
/// commit maps it to its own fixed persistence failure.
final class _ProposedImportBankExistsException implements Exception {
  const _ProposedImportBankExistsException();
}

/// Adapts the caller-owned SQLite transaction to the kernel's minimal
/// transaction surface. The repository owns the transaction; the kernel
/// never starts or nests one.
final class _TypedAnswerTxnExecutor implements TypedAnswerTransactionExecutor {
  _TypedAnswerTxnExecutor(this._txn);

  final DatabaseExecutor _txn;

  @override
  Future<void> resetContentAssetObservations(
    Iterable<ContentAssetIdentity> identities,
  ) =>
      ContentAssetReclamationObservationRepository.resetInTransaction(
        _txn,
        identities,
      );

  @override
  Future<List<Map<String, Object?>>> queryRaw(
    String sql, [
    List<Object?>? arguments,
  ]) {
    return _txn.rawQuery(sql, arguments);
  }

  @override
  Future<int> update(
    String table,
    Map<String, Object?> values, {
    String? where,
    List<Object?>? whereArgs,
  }) {
    return _txn.update(
      table,
      values,
      where: where,
      whereArgs: whereArgs,
    );
  }
}
