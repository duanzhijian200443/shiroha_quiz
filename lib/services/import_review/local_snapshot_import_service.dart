import 'dart:typed_data';
import 'package:uuid/uuid.dart';
import '../../application/answer_completion/document_question_set_seed.dart';
import '../../application/backup/backup_restore_gate.dart';
import '../../application/import/snapshot_import.dart';
import '../../application/import/import_target_selection.dart';
import '../../application/import_review/review_session.dart';
import 'import_commit_service.dart';
import '../../data/repositories/question_repository.dart';
import '../../domain/answer_completion/imported_question_set.dart';
import '../import_pipeline/local_question_snapshot.dart';
import '../import_pipeline/import_parse_result.dart';
import '../../application/import_review/typed_review_snapshot.dart';
import '../import_pipeline/import_question_field_policy.dart';
import '../task_manager.dart';

final class LocalSnapshotImportService implements SnapshotImport {
  LocalSnapshotImportService(
      {required this.questions,
      required this.manager,
      ImportCommitService? commitService})
      : _commitService = commitService ??
            ImportCommitService(
                questionRepository: questions, taskManager: manager);
  final ImportCommitService _commitService;
  final QuestionRepository questions;
  final TaskManager manager;
  static const _id = Uuid();
  final _verified = Expando<bool>('verified local snapshot');

  bool _active = true;

  /// A B0 replacement ends the lifetime of open file selections and Review pages.
  void invalidate() => _active = false;

  void _requireActive() {
    if (!_active) throw const SnapshotImportException('request_expired');
  }

  void _requireVerified(SnapshotPreview preview) {
    _requireActive();
    if (_verified[preview] != true) {
      throw const SnapshotImportException('malformed_package');
    }
  }

  @override
  Future<Map<int, String>> conflicts(
      SnapshotPreview preview, SnapshotTarget target) {
    _requireVerified(preview);
    return questions.previewSnapshotConflicts(preview, target);
  }

  @override
  Future<List<String>> banks() async =>
      [for (final b in await questions.listImportTargets()) b.bankName];
  @override
  SnapshotPreview inspect(Uint8List bytes, {String displayName = '题目快照'}) {
    _requireActive();
    try {
      final p = LocalQuestionSnapshot.decode(bytes);
      final name = isValidImportedQuestionSetDisplayName(displayName)
          ? displayName
          : '题目快照';
      final preview =
          SnapshotPreview(p.packageId, p.fingerprint, name, p.items);
      _verified[preview] = true;
      return preview;
    } on SnapshotFormatException catch (e) {
      throw SnapshotImportException(e.code, itemIndex: e.itemIndex);
    }
  }

  @override
  Future<SnapshotTarget> target(String bankName) =>
      questions.snapshotTarget(bankName);

  @override
  Future<SnapshotReview> adopt(
          SnapshotPreview preview, SnapshotTarget target) =>
      BackupRestoreMutationGate.instance.runMutation(() async {
        _requireVerified(preview);
        await manager.ready;
        final id = _id.v4();
        final items = [
          for (final i in preview.items)
            SnapshotItem.initial(i.itemKey, _id.v4(), i.draft)
        ];
        for (final i in items) {
          validateSnapshotDraft(i.original);
        }
        final seed = DocumentQuestionSetSeed(displayName: preview.displayName);
        final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
        final task = ImportTask(
            id: id,
            title: preview.displayName,
            status: TaskStatus.pendingReview,
            progressText: '等待审校',
            percent: 1,
            bankName: target.bankName,
            folderName: target.folderName,
            parsedAt: now,
            createdAt: now,
            parsedData: [
              for (final i in items) i.toMap()
            ],
            diagnostics: {
              documentImportEntryMarkerKey: snapshotEntry,
              questionSetCaptureMetadataKey:
                  const DocumentQuestionSetSeedCodec().encode(seed),
              importTargetKindMarkerKey: 'existing',
              TaskManager.keyTraceId: _id.v4(),
              TaskManager.keyAttemptToken: _id.v4(),
              TaskManager.keyAttemptNumber: 1,
              TaskManager.keyAttemptState: 'readyForReview',
              TaskManager.keyImportStorageRoute: 'typedV2',
              TaskManager.keyImportStorageReason: snapshotReason,
              TaskManager.keyReviewDraftRevision: 0,
              TaskManager.keyParseExplanationRetentionMode:
                  ExplanationRetentionMode.allQuestionTypes.name,
            });
        return _load(
            await questions.adoptSnapshot(preview, target, task.toMap()));
      });

  Future<SnapshotReview> _load(String id) async {
    _requireActive();
    await manager.ready;
    final result = await questions.loadSnapshot(id);
    if (result.task case final row?) {
      final task = ImportTask.fromMap(Map<String, dynamic>.from(row));
      final meta = task.diagnostics;
      validateImportStorageMetadata(
          route: decodeImportStorageRoute(
              meta?[TaskManager.keyImportStorageRoute]),
          reason: meta?[TaskManager.keyImportStorageReason],
          entry: meta?[documentImportEntryMarkerKey]);
      manager.publishSnapshotTask(task);
    }
    return result.review;
  }

  @override
  Future<SnapshotReview> open(String taskId) =>
      BackupRestoreMutationGate.instance.runMutation(() => _load(taskId));

  @override
  Future<SnapshotReview> save(
          SnapshotReview review, List<SnapshotItem> items) =>
      BackupRestoreMutationGate.instance.runMutation(() async {
        final current = await _load(review.taskId);
        if (current.state != 'pending' ||
            current.revision != review.revision ||
            items.length != current.itemCount) {
          throw const SnapshotImportException('stale_review');
        }
        final maps = <Map<String, dynamic>>[];
        for (var n = 0; n < items.length; n++) {
          final prior = current.items[n], next = items[n];
          if (prior.key != next.key ||
              prior.snapshot != next.snapshot ||
              (next.working != prior.working &&
                  next.decision != ReviewDecision.unreviewed)) {
            throw const SnapshotImportException('invalid_draft');
          }
          final map = next.toMap();
          SnapshotItem.decode(map);
          maps.add(map);
        }
        final saved = await manager.saveSnapshotDraft(
            current.taskId, maps, current.revision);
        if (!saved.saved) {
          throw SnapshotImportException(
              saved.status == ReviewDraftSaveStatus.stale
                  ? 'stale_review'
                  : 'draft_save_failed');
        }
        return _load(review.taskId);
      });

  @override
  Future<SnapshotReview> reconfirm(
          SnapshotReview review, SnapshotTarget observed) =>
      BackupRestoreMutationGate.instance.runMutation(() async {
        _requireActive();
        await questions.reconfirmSnapshot(review, observed);
        return _load(review.taskId);
      });

  @override
  Future<SnapshotReview> finish(SnapshotReview review) =>
      BackupRestoreMutationGate.instance.runMutation(() async {
        final current = await _load(review.taskId);
        if (current.state != 'pending') return current;
        if (review.bankName != current.bankName) {
          throw const SnapshotImportException('target_changed');
        }
        if (review.revision != current.revision) {
          throw const SnapshotImportException('stale_review');
        }
        try {
          await _commitService.commitSnapshotReview(current);
        } on SnapshotImportException catch (e) {
          if (e.code == 'commit_in_progress') {
            final latest = await _load(review.taskId);
            if (latest.state != 'pending') return latest;
          }
          rethrow;
        } catch (_) {
          final latest = await _load(review.taskId);
          if (latest.state != 'pending') return latest;
          throw const SnapshotImportException('recovery_required');
        }
        return _load(review.taskId);
      });
}
