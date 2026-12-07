import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shiroha_quiz/application/backup/backup_restore_gate.dart';
import 'package:shiroha_quiz/application/import/import_advanced_preferences.dart';
import 'package:shiroha_quiz/application/import/import_target_selection.dart';
import 'package:shiroha_quiz/application/import_review/typed_review_snapshot.dart';
import 'package:shiroha_quiz/core/observability/app_logger.dart';
import 'package:shiroha_quiz/core/observability/log_record.dart';
import 'package:shiroha_quiz/core/observability/trace_context.dart';
import 'package:shiroha_quiz/data/models/review_draft_cas.dart';
import 'package:shiroha_quiz/services/import_pipeline/docx_text_first_parse_service.dart';
import 'package:shiroha_quiz/services/import_pipeline/import_attempt_context.dart';
import 'package:shiroha_quiz/services/import_pipeline/import_failure_classifier.dart';
import 'package:shiroha_quiz/services/import_pipeline/import_parse_request.dart';
import 'package:shiroha_quiz/services/import_pipeline/import_parse_result.dart';
import 'package:shiroha_quiz/services/import_pipeline/import_pipeline_service.dart';
import 'package:shiroha_quiz/services/import_pipeline/import_question_field_policy.dart';
import 'package:shiroha_quiz/services/import_pipeline/import_task_coordinator.dart';
import 'package:shiroha_quiz/services/import_pipeline/ocr_import_service.dart';
import 'package:shiroha_quiz/services/import_pipeline/ocr_request_scheduler.dart';
import 'package:shiroha_quiz/services/task_manager.dart';
import 'package:shiroha_quiz/ui/pages/task_center_projection.dart';
import 'package:shiroha_quiz/domain/backup/backup_failure.dart';
import 'package:shiroha_quiz/domain/backup/backup_manifest.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

Future<ImportTask> _waitForTask(
  TaskManager manager,
  String taskId,
  bool Function(ImportTask task) predicate,
) async {
  for (var attempt = 0; attempt < 100; attempt++) {
    final matches = manager.tasks.where((task) => task.id == taskId);
    if (matches.isNotEmpty && predicate(matches.first)) return matches.first;
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
  throw StateError('Task did not reach the expected state.');
}

Future<ImportTask> _reviewSyntheticDocx(
    TaskManager manager, List<String> paragraphs,
    {ExplanationRetentionMode retention =
        ExplanationRetentionMode.subjectiveOnly}) async {
  final directory = await Directory.systemTemp.createTemp('docx_review_');
  addTearDown(() => directory.delete(recursive: true));
  final body = paragraphs.map((line) {
    final text = const HtmlEscape().convert(line);
    return '<w:p><w:r><w:t>$text</w:t></w:r></w:p>';
  }).join();
  final xml = '<w:document xmlns:w="http://schemas.openxmlformats.org/'
      'wordprocessingml/2006/main"><w:body>'
      '$body</w:body></w:document>';
  final bytes = utf8.encode(xml);
  final archive = Archive()
    ..addFile(ArchiveFile('word/document.xml', bytes.length, bytes));
  final file = File('${directory.path}/sample.docx');
  await file.writeAsBytes(ZipEncoder().encode(archive)!);

  final pipeline = ImportPipelineService.forTesting(
    taskManager: manager,
    textParser: (_, {required taskId, required isMarkdown}) =>
        fail('DOCX called the text provider'),
    visionParser: (_) => fail('DOCX called the vision provider'),
    ocrParser: ({
      required filePath,
      required sourceName,
      required format,
      required explanationRetentionMode,
    }) =>
        fail('DOCX called the OCR provider'),
    questionMerger: (_) => fail('DOCX called the question merger'),
    docxTextFirstParseService: DocxTextFirstParseService(
      importPreferencesLoader: () async =>
          ImportAdvancedPreferences.defaults.copyWith(aiRepairEnabled: false),
    ),
  );
  final coordinator = ImportTaskCoordinator(taskManager: manager);
  final handle = await coordinator.dispatch(
    sourceDescription: 'sample.docx',
    mode: ImportParseMode.text,
    documentImportEntry: true,
    explanationRetentionMode: retention,
    bankName: 'Synthetic bank',
    folderName: 'Synthetic folder',
    parse: (taskId) => pipeline.parseFiles(ImportParseRequest(
      taskId: taskId,
      filePaths: [file.path],
      fileNames: const ['sample.docx'],
      mode: ImportParseMode.text,
      explanationRetentionMode: retention,
      maxConcurrency: 1,
    )),
  );
  final task = await _waitForTask(
      manager, handle.taskId, (task) => task.status != TaskStatus.processing);
  expect(task.status, TaskStatus.pendingReview);
  expect(task.attemptState, ImportAttemptState.readyForReview);
  expect(task.diagnostics?[TaskManager.keyImportStorageRoute], 'legacyV1');
  expect(task.parsedData!.every((row) => row[docxSectionFieldsV1Key] == true),
      isTrue);
  expect(task.bankName, 'Synthetic bank');
  expect(task.folderName, 'Synthetic folder');
  return task;
}

class _MemoryLogSink implements LogSink {
  final List<LogRecord> records = <LogRecord>[];

  @override
  Future<void> flush() async {}

  @override
  Future<void> write(LogRecord record) async {
    records.add(record);
  }
}

class _FailureCase {
  const _FailureCase({
    required this.name,
    required this.error,
    required this.expectedType,
    required this.expectedMessage,
  });

  final String name;
  final Object error;
  final String expectedType;
  final String expectedMessage;
}

class _EmptyOcrFailureCase {
  const _EmptyOcrFailureCase({
    required this.name,
    required this.status,
    required this.expectedType,
    required this.expectedMessage,
    this.ocrErrorType,
  });

  final String name;
  final String status;
  final String? ocrErrorType;
  final String expectedType;
  final String expectedMessage;
}

class _RecordingOcrRequestScheduler extends OcrRequestScheduler {
  _RecordingOcrRequestScheduler({
    this.result = OcrRequestCancellation.notFound,
  }) : super(maxConcurrentRequests: 1);

  final List<(String taskId, String attemptToken)> cancellations =
      <(String, String)>[];
  final OcrRequestCancellation result;

  @override
  OcrRequestCancellation cancel({
    required String taskId,
    required String attemptToken,
  }) {
    cancellations.add((taskId, attemptToken));
    return result;
  }
}

const _sensitiveFragments = <String>[
  'fixture-secret',
  'Authorization: Bearer fixture-token',
  r'C:\private\fixture.pdf',
  'OCR-SENSITIVE-CONTENT',
  '{"rawResponse":"PRIVATE"}',
];
final _sensitiveFailureText = _sensitiveFragments.join(' ');

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;
  final manager = TaskManager.forTesting();
  late _MemoryLogSink logSink;

  setUp(() async {
    BackupRestoreMutationGate.resetForTesting();
    await manager.ready;
    manager.tasks.clear();
    logSink = _MemoryLogSink();
    AppLogger.setSink(logSink);
  });

  tearDown(() async {
    await AppLogger.flush();
    AppLogger.setSink(null);
    manager.tasks.clear();
    BackupRestoreMutationGate.resetForTesting();
  });

  test('waits for task manager readiness before creating or parsing a task',
      () async {
    final readiness = Completer<void>();
    var parserCalled = false;
    final coordinator = ImportTaskCoordinator(
      taskManager: manager,
      readiness: readiness.future,
      parser: (request) async {
        parserCalled = true;
        return const ImportParseResult(questions: [
          {
            'q_num': '1',
            'type': 0,
            'content': 'Synthetic question',
            'options': ['A', 'B'],
            'standard_answer': 'A',
            'explanation': '',
          }
        ]);
      },
      taskIdFactory: () => 'task-readiness',
      traceIdFactory: () => 'trace-readiness',
    );

    final pendingDispatch = coordinator.dispatchRequest(
      sourceDescription: 'fixture.pdf',
      filePaths: const ['fixture.pdf'],
      fileNames: const ['fixture.pdf'],
      mode: ImportParseMode.ocr,
      maxConcurrency: 1,
    );
    await Future<void>.delayed(Duration.zero);

    expect(manager.tasks, isEmpty);
    expect(parserCalled, isFalse);

    readiness.complete();
    final handle = await pendingDispatch;
    final task = await _waitForTask(
      manager,
      handle.taskId,
      (task) => task.status == TaskStatus.pendingReview,
    );

    expect(parserCalled, isTrue);
    expect(task.traceId, 'trace-readiness');
    expect(task.parseMode, 'ocr');
  });

  test('preserves safe diagnostics and transitions successful parse to review',
      () async {
    final coordinator = ImportTaskCoordinator(
      taskManager: manager,
      readiness: Future<void>.value(),
      parser: (request) async => const ImportParseResult(
        questions: [
          {
            'q_num': '1',
            'type': 0,
            'content': 'Synthetic question',
            'options': ['A', 'B'],
            'standard_answer': 'A',
            'explanation': '',
          }
        ],
        warnings: ['synthetic warning'],
        diagnostics: {'safeCount': 1},
      ),
      taskIdFactory: () => 'task-success',
      traceIdFactory: () => 'trace-success',
    );

    final handle = await coordinator.dispatchRequest(
      sourceDescription: 'fixture.pdf',
      filePaths: const ['fixture.pdf'],
      fileNames: const ['fixture.pdf'],
      mode: ImportParseMode.ocr,
      maxConcurrency: 1,
    );
    final task = await _waitForTask(
      manager,
      handle.taskId,
      (task) => task.status == TaskStatus.pendingReview,
    );

    expect(task.warnings, ['synthetic warning']);
    expect(task.diagnostics?['safeCount'], 1);
    expect(task.traceId, 'trace-success');
    expect(task.parsedData, hasLength(1));
  });

  test('DOCX Review keeps identical stems with distinct numbers and options',
      () async {
    final task = await _reviewSyntheticDocx(manager, const [
      '1. 选择正确的结果。',
      'A. 甲',
      'B. 乙',
      '2. 选择正确的结果。',
      'A. 丙',
      'B. 丁',
      '3. 颜色为___。',
      '4. 简述原因。',
      '5. 缺少答案的题目。',
      '参考答案',
      '1. A',
      '2. B',
      '3. 蓝色',
      '4. 温度变化 解析：示例细节。',
    ]);
    final rows = task.parsedData!;
    expect(rows.map((row) => row['question_number']), [1, 2, 3, 4, 5]);
    expect(task.diagnostics?[ImportTaskCoordinator.keySourceQuestionNumbers],
        [1, 2, 3, 4, 5]);
    expect(rows[0]['content'], rows[1]['content']);
    expect(rows[0]['options'], ['A. 甲', 'B. 乙']);
    expect(rows[1]['options'], ['A. 丙', 'B. 丁']);
    expect(rows.map((row) => row['standard_answer']),
        ['A', 'B', '蓝色', '温度变化', '']);
  });

  for (final (heading, row, answer, note) in [
    ('解析', '答案：B', '', '答案：B'),
    ('参考答案', '答案：B', 'B', ''),
    ('答案与解析', '答案：B 解析：说明甲。', 'B', '说明甲。'),
    ('答案及解析', 'B 解析：说明甲。', 'B', '说明甲。'),
    ('答案与解析', 'B', '', 'B'),
    ('答案与解析', '答案：蓝色 解析：说明甲。', '蓝色', '说明甲。'),
    ('答案与解析', '答案：B。解析：说明甲。', 'B', '说明甲。'),
    ('答案与解析', '答案：B；解析：说明甲。', 'B', '说明甲。'),
    ('答案与解析', '解析：说明甲。答案：B', 'B', '说明甲。'),
    ('答案与解析', '解析：说明甲，答案：B', 'B', '说明甲'),
    ('答案与解析', '解析：学生写“错误。答案：A”，另说「反例；答案：B」。', '', '学生写“错误。答案：A”，另说「反例；答案：B」。'),
    ('答案与解析', '蓝色 解析：说明甲。', '', '蓝色 解析：说明甲。'),
    ('答案与解析', '学生写下 B 解析：说明甲。', '', '学生写下 B 解析：说明甲。'),
    ('答案与解析', '示例原文写着“答案：B”。', '', '示例原文写着“答案：B”。'),
  ]) {
    test('DOCX Review dispatch assigns fields by section ($heading $row)',
        () async {
      final task = await _reviewSyntheticDocx(
          manager,
          [
            '1. 请选择符合条件的选项。',
            'A. 甲',
            'B. 乙',
            heading,
            '1. $row',
          ],
          retention: ExplanationRetentionMode.allQuestionTypes);
      final item = task.parsedData!.single;
      expect(item['q_num'], '1');
      expect(item['content'], '请选择符合条件的选项。');
      expect(item['options'], ['A. 甲', 'B. 乙']);
      expect(item['standard_answer'], answer);
      expect(item['explanation'], note);
      expect(item['raw_explanation'], note.isEmpty ? isNull : note);
    });
  }

  for (final extraSource in [false, true]) {
    test(
        'DOCX Review keeps all declared points with their explanation owner ($extraSource)',
        () async {
      final task = await _reviewSyntheticDocx(
          manager,
          [
            '1. 选择符合条件的选项。',
            'A. 甲',
            'B. 乙',
            if (extraSource) ...['2. 选择另一项。', 'A. 丙', 'B. 丁'],
            '解析',
            '1. 下面两点说明第一题。',
            '1. 为什么选甲？',
            '2. 为什么排除乙？',
            'A. 甲满足要求。',
            'B. 乙缺少条件。',
            if (extraSource) '第2题：第二区仅需检查丙丁。',
          ],
          retention: newDocumentImportExplanationRetentionMode);
      final rows = task.parsedData!;
      expect(rows.map((row) => row['q_num']), ['1', if (extraSource) '2']);
      expect(
          rows.map((row) => row['standard_answer']), ['', if (extraSource) '']);
      expect(rows.first['options'], ['A. 甲', 'B. 乙']);
      expect(rows.first['explanation'],
          '下面两点说明第一题。\n1. 为什么选甲？\n2. 为什么排除乙？\nA. 甲满足要求。\nB. 乙缺少条件。');
      if (extraSource) expect(rows.last['explanation'], '第二区仅需检查丙丁。');
    });
  }

  test(
      'DOCX Review keeps an explicit inline subjective answer outside a pure explanation',
      () async {
    final task = await _reviewSyntheticDocx(manager, const [
      '1. 求甲数。 答案：2',
      '解析',
      '1. 学生将答案写为七。',
    ]);
    final row = task.parsedData!.single;
    expect(row['content'], '求甲数。');
    expect(row['standard_answer'], '2');
    expect(row['explanation'], '学生将答案写为七。');
  });

  for (final heading in ['解析', '参考答案']) {
    test(
        'DOCX Review keeps a numbered correction in the declared field ($heading)',
        () async {
      final task = await _reviewSyntheticDocx(manager, [
        '1. 求甲数。',
        '答案',
        '1. 二',
        '2. 求乙数。',
        heading,
        '1. 十二。',
        '2. 六',
      ]);
      final rows = task.parsedData!;
      expect(rows.map((row) => row['q_num']), ['1', '2']);
      expect(rows.map((row) => row['content']), ['求甲数。', '求乙数。']);
      expect(rows.map((row) => row['standard_answer']),
          heading == '解析' ? ['二', ''] : ['十二。', '六']);
      expect(rows.map((row) => row['explanation']),
          heading == '解析' ? ['十二。', '六'] : ['', '']);
      expect(rows.every((row) => row[docxSectionFieldsV1Key] == true), isTrue);
    });
  }
  test(
      'DOCX Review keeps a retrospective mention of two steps with its own source',
      () async {
    final task = await _reviewSyntheticDocx(manager, const [
      '1. 求甲数。',
      '2. 求乙数。',
      '解析',
      '1. 用两步计算得出甲数。',
      '2. 乙数由三与四相加。',
    ]);
    final rows = task.parsedData!;
    expect(rows.map((row) => row['q_num']), ['1', '2']);
    expect(rows.map((row) => row['standard_answer']), ['', '']);
    expect(rows.map((row) => row['explanation']), ['用两步计算得出甲数。', '乙数由三与四相加。']);
  });
  for (final actualKey in [false, true]) {
    test(
        'DOCX Review ignores a quoted heading before the first independent key ($actualKey)',
        () async {
      final task = await _reviewSyntheticDocx(
          manager,
          [
            '1. 请选择正确项。',
            '下面两行是学生的错误作答，仅作解析：',
            '参考答案',
            '1. 正确答案：B',
            'A. 甲',
            'B. 乙',
            if (actualKey) ...['参考答案', '1. A'],
          ],
          retention: newDocumentImportExplanationRetentionMode);
      final row = task.parsedData!.single;
      expect(row['content'], '请选择正确项。');
      expect(row['options'], ['A. 甲', 'B. 乙']);
      expect(row['standard_answer'], actualKey ? 'A' : '');
      expect(row['explanation'], contains('1. 正确答案：B'));
    });
  }

  for (final independentKey in [false, true]) {
    test(
        'DOCX paragraph boundaries keep decimal working with its owner ($independentKey)',
        () async {
      final formula = independentKey ? '2.5 × 2' : '2.5 × 2 = 5';
      final task = await _reviewSyntheticDocx(manager, [
        '1. 求甲数。',
        '2. 求乙数。',
        '解析',
        '1. 按甲题条件计算。',
        formula,
        '2. 乙题无需计算。',
        if (independentKey) ...['参考答案', '2.2.5 解析：五除以二。'],
      ]);
      final rows = task.parsedData!;
      expect(rows.map((r) => r['q_num']), ['1', '2']);
      expect(rows.map((r) => r['content']), ['求甲数。', '求乙数。']);
      expect(rows.map((r) => r['standard_answer']),
          ['', independentKey ? '2.5' : '']);
      expect(rows.map((r) => r['explanation']), [
        '按甲题条件计算。\n$formula',
        independentKey ? '乙题无需计算。\n五除以二。' : '乙题无需计算。',
      ]);
    });
  }

  test('DOCX paragraph boundaries keep option commentary after decimal working',
      () async {
    final task = await _reviewSyntheticDocx(
        manager,
        const [
          '1. 第一题选哪项？',
          'A. 甲',
          'B. 乙',
          '解析',
          '2.5 × 2',
          'A. 此项太小。',
          'B. 此项相符。',
          '2. 第二题选哪项？',
          'A. 丙',
          'B. 丁',
        ],
        retention: newDocumentImportExplanationRetentionMode);
    final rows = task.parsedData!;
    expect(rows.map((r) => r['q_num']), ['1', '2']);
    expect(rows.map((r) => r['content']), ['第一题选哪项？', '第二题选哪项？']);
    expect(rows.map((r) => r['options']), [
      ['A. 甲', 'B. 乙'],
      ['A. 丙', 'B. 丁'],
    ]);
    expect(rows.map((r) => r['standard_answer']), ['', '']);
    expect(
        rows.map((r) => r['explanation']), ['2.5 × 2\nA. 此项太小。\nB. 此项相符。', '']);
  });

  for (final (opening, closing, answer) in [
    ('学生写道：“', '”', ''),
    ('学生写道：“', '”随后继续验算。', 'A'),
    ('“学生写道：', '上文结束。”随后继续验算。', ''),
    ('「', '」', ''),
  ]) {
    test(
        'DOCX paragraph boundaries preserve a quoted key ($opening $closing $answer)',
        () async {
      final task = await _reviewSyntheticDocx(manager, [
        '1. 求甲数。',
        '2. 求乙数。',
        '解析',
        '1. $opening',
        '参考答案',
        '1. B',
        closing,
        '2.5 × 2 = 5',
        '2. 单独核对乙数。',
        if (answer.isNotEmpty) ...['参考答案', '1. $answer'],
      ]);
      final rows = task.parsedData!;
      expect(rows.map((r) => r['q_num']), ['1', '2']);
      expect(rows.map((r) => r['content']), ['求甲数。', '求乙数。']);
      expect(rows.map((r) => r['standard_answer']), [answer, '']);
      expect(rows.map((r) => r['explanation']), [
        '$opening\n参考答案\n1. B\n$closing\n2.5 × 2 = 5',
        '单独核对乙数。',
      ]);
    });
  }

  test(
      'DOCX paragraph boundaries keep the text around a quote starting its own paragraph',
      () async {
    final task = await _reviewSyntheticDocx(manager, const [
      '1. 求甲数。',
      '2. 求乙数。',
      '解析',
      '1. 核对以下摘录。',
      '“在草稿中记录',
      '以下六行是学生的错误作答，仅作解析：',
      '参考答案',
      '2. B',
      '到这里。”学生继续计算。',
      '还需验算。',
      '2. 乙数另算。',
      '参考答案',
      '1. A',
    ]);
    final rows = task.parsedData!;
    expect(rows.map((r) => r['q_num']), ['1', '2']);
    expect(rows.map((r) => r['standard_answer']), ['A', '']);
    expect(rows.map((r) => r['explanation']), [
      '核对以下摘录。\n“在草稿中记录\n以下六行是学生的错误作答，仅作解析：\n参考答案\n2. B\n到这里。”学生继续计算。\n还需验算。',
      '乙数另算。',
    ]);
  });

  test(
      'DOCX paragraph boundaries recognize an independent key after an unmatched opening quote',
      () async {
    final task = await _reviewSyntheticDocx(manager, const [
      '1. 求甲数。',
      '解析',
      '1. 学生漏写了闭引号：“',
      '参考答案',
      '1. B',
    ]);
    final row = task.parsedData!.single;
    expect(row['q_num'], '1');
    expect(row['standard_answer'], 'B');
    expect(row['explanation'], '学生漏写了闭引号：“');
  });

  test(
      'DOCX paragraph boundaries keep an inline explanation around a quoted key',
      () async {
    final task = await _reviewSyntheticDocx(manager, const [
      '1. 求甲数。',
      '解析：学生写道：“',
      '参考答案',
      '2. B',
      '”但仍需验算。',
      '再核一次。',
      '2. 求乙数。',
      '参考答案',
      '2. A',
    ]);
    final rows = task.parsedData!;
    expect(rows.map((r) => r['q_num']), ['1', '2']);
    expect(rows.map((r) => r['content']), ['求甲数。', '求乙数。']);
    expect(rows.map((r) => r['standard_answer']), ['', 'A']);
    expect(rows.map((r) => r['explanation']),
        ['学生写道：“\n参考答案\n2. B\n”但仍需验算。\n再核一次。', '']);
  });

  for (final (secondStem, listedPoints) in [
    ('第二题选哪项？', false),
    ('下列说法正确的是（　）。', false),
    ('为什么排除乙？', true),
  ]) {
    test(
        'DOCX paragraph boundaries distinguish a new choice from declared points ($secondStem)',
        () async {
      final task = await _reviewSyntheticDocx(
          manager,
          [
            '1. 第一题选哪项？',
            'A. 甲',
            'B. 乙',
            '解析',
            if (listedPoints) ...[
              '以下两点说明第一题。',
              '1. 为什么选择甲？',
            ] else
              '按甲题的条件判断。',
            '2. $secondStem',
            'A. 丙',
            'B. 丁',
          ],
          retention: newDocumentImportExplanationRetentionMode);
      final rows = task.parsedData!;
      expect(rows.map((r) => r['q_num']), ['1', if (!listedPoints) '2']);
      expect(rows.map((r) => r['content']),
          ['第一题选哪项？', if (!listedPoints) secondStem]);
      expect(rows.map((r) => r['options']), [
        ['A. 甲', 'B. 乙'],
        if (!listedPoints) ['A. 丙', 'B. 丁'],
      ]);
      expect(
          rows.map((r) => r['standard_answer']), ['', if (!listedPoints) '']);
      expect(rows.map((r) => r['explanation']), [
        if (listedPoints)
          '以下两点说明第一题。\n1. 为什么选择甲？\n2. 为什么排除乙？\nA. 丙\nB. 丁'
        else ...['按甲题的条件判断。', ''],
      ]);
    });
  }

  test('DOCX Review keeps a formula continuation out of an unanswered item',
      () async {
    final task = await _reviewSyntheticDocx(manager, const [
      '1. 请选择。',
      'A. 甲',
      'B. 乙',
      '2. 简述结果。',
      '3. 求变量的值。',
      '参考答案',
      '1. A',
      '3. x = 4 解析：化简如下。',
      '2x = 8',
    ]);
    final rows = task.parsedData!;
    expect(rows.map((row) => row['q_num']), ['1', '2', '3']);
    expect(rows.map((row) => row['standard_answer']), ['A', '', 'X = 4']);
  });
  test(
      'DOCX Review keeps the final question-local answer followed only by an explanation',
      () async {
    final task = await _reviewSyntheticDocx(manager, const [
      '1. 求甲数。',
      '2. 求乙数。',
      '答案',
      '六',
      '解析',
      '乙由两个三组成。',
    ]);
    final rows = task.parsedData!;
    expect(rows.map((row) => row['q_num']), ['1', '2']);
    expect(rows.map((row) => row['content']), ['求甲数。', '求乙数。']);
    expect(rows.map((row) => row['standard_answer']), ['', '六']);
    expect(rows.map((row) => row['explanation']), ['', '乙由两个三组成。']);
  });

  test('DOCX Review keeps a spaced ratio equation with its explanation',
      () async {
    final task = await _reviewSyntheticDocx(manager, const [
      '1. 请选择。',
      'A. 甲',
      'B. 乙',
      '2. 简述结果。',
      '3. 求变量。',
      '参考答案',
      '1. A',
      '3. x = 4 解析：化简如下。',
      '2 : 3 = 4 : 6',
    ]);
    expect(task.parsedData!.map((row) => row['standard_answer']),
        ['A', '', 'X = 4']);
  });

  test('DOCX Review preserves a compact objective answer with an ordinary note',
      () async {
    final task = await _reviewSyntheticDocx(manager, const [
      '1. 请选择。',
      'A. 甲',
      'B. 乙',
      '2. 求比例。',
      '参考答案',
      '1B，理由：由图可得。',
      '第2题：2 : 3 = 4 : 6',
    ]);
    expect(task.parsedData!.map((row) => row['standard_answer']),
        ['B', '2 : 3 = 4 : 6']);
  });

  test('DOCX Review preserves compact decimal answers in a subjective key',
      () async {
    final task = await _reviewSyntheticDocx(manager, const [
      '1. 求数值。',
      '2. 求五的一半。',
      '参考答案',
      '1:3',
      '2.2.5 解析：五除以二。',
    ]);
    expect(task.parsedData!.map((row) => row['standard_answer']), ['3', '2.5']);
  });

  test('DOCX Review retains the question after an inline answer heading',
      () async {
    final task = await _reviewSyntheticDocx(manager, const [
      '1. 第一题。',
      'A. 甲',
      'B. 乙',
      '答案',
      'A',
      '2. 第二题。',
      'A. 丙',
      'B. 丁',
      '解析',
      '1. A',
      '2. B',
    ]);
    final rows = task.parsedData!;
    expect(rows.map((row) => row['q_num']), ['1', '2']);
    expect(rows.map((row) => row['content']), ['第一题。', '第二题。']);
    expect(rows.map((row) => row['options']), [
      ['A. 甲', 'B. 乙'],
      ['A. 丙', 'B. 丁'],
    ]);
    expect(rows.map((row) => row['standard_answer']), ['A', '']);
    expect(rows.last['raw_explanation'], 'B');
  });

  test('DOCX Review keeps compact decimal quantities in subjective keys',
      () async {
    final task = await _reviewSyntheticDocx(manager, const [
      '1. 求色彩。',
      '2. 求五厘米的一半。',
      '参考答案',
      '1 蓝色',
      '2.2.5厘米 解析：五厘米除以二。',
    ]);
    expect(task.parsedData!.map((row) => row['q_num']), ['1', '2']);
    expect(
        task.parsedData!.map((row) => row['standard_answer']), ['蓝色', '2.5厘米']);
  });

  test('DOCX Review keeps a compact choice followed by a prose explanation',
      () async {
    final task = await _reviewSyntheticDocx(manager, const [
      '1. 请选择。',
      'A. 甲',
      'B. 乙',
      '2. 缺答。',
      '3. 求解。',
      '参考答案',
      '1B 由题意可知只有乙满足条件。',
      '3. x = 4 解析：化简如下。',
      '2A = 8',
    ]);
    expect(task.parsedData!.map((row) => row['q_num']), ['1', '2', '3']);
    expect(task.parsedData!.map((row) => row['standard_answer']),
        ['B', '', 'X = 4']);
  });

  test(
      'DOCX Review preserves all four rows in a mixed key with two derivations',
      () async {
    final task = await _reviewSyntheticDocx(manager, const [
      '1. 请选择。',
      'A. 甲',
      'B. 乙',
      '2. 缺答。',
      '3. 求五的一半。',
      '4. 求变量。',
      '参考答案',
      '1B，理由：由图可得。',
      '3.2.5 解析：折半。',
      '4. x = 4 解析：化简如下。',
      '2x = 8',
      '2 : 3 = 4 : 6',
    ]);
    final rows = task.parsedData!;
    expect(rows.map((row) => row['q_num']), ['1', '2', '3', '4']);
    expect(
        rows.map((row) => row['standard_answer']), ['B', '', '2.5', 'X = 4']);
  });

  test('DOCX Review retains a subjective stem after an inline short answer',
      () async {
    final task = await _reviewSyntheticDocx(manager, const [
      '1. 一加一等于多少？',
      '答案',
      '二',
      '2. 三加三等于多少？',
      '解析',
      '1. 二',
      '2. 六',
    ]);
    final rows = task.parsedData!;
    expect(rows.map((row) => row['q_num']), ['1', '2']);
    expect(rows[0]['content'], contains('一加一等于多少？'));
    expect(rows[1]['content'], '三加三等于多少？');
    expect(rows.map((row) => row['standard_answer']), ['二', '']);
    expect(rows.last['raw_explanation'], '六');
  });

  for (final (local, note, stem, answer) in [
    ('二', '解析：两个单位相加。', '三加三等于多少？', '六'),
    ('二', '说明：两个单位合并即可。', '计算三加三的结果。', ''),
    ('1. 二', '', '计算三加三的结果。', ''),
    ('1. 二', '', '计算三加三的结果。', '六'),
    ('1. 二', '解析：两个单位合并即可。', '计算三加三的结果。', ''),
    ('1. 答案：二', '解析：两个单位合并即可。', '写出三加三的结果。', ''),
  ]) {
    for (final heading in ['答案', '参考答案']) {
      test(
          'DOCX Review keeps a local response in $heading ($local $note $stem $answer)',
          () async {
        final task = await _reviewSyntheticDocx(manager, [
          '1. 一加一等于多少？',
          heading,
          local,
          if (note.isNotEmpty) note,
          '2. $stem',
          '解析',
          '1. 二',
          if (answer.isNotEmpty) '2. $answer',
        ]);
        final rows = task.parsedData!;
        expect(rows.map((row) => row['q_num']), ['1', '2']);
        expect(rows.first['content'], contains('一加一等于多少？'));
        expect(rows.last['content'], stem);
        expect(rows.map((row) => row['standard_answer']), ['二', '']);
        expect(rows.last['raw_explanation'], answer.isEmpty ? isNull : answer);
      });
    }
  }

  for (final (intro, points, following) in [
    ('说明：以下两点分析第一题。', ['1. 为什么选择乙？', '2. 为什么排除甲？'], 0),
    ('下面两点只解释第一题。', ['1. 为什么选择乙？', '2. 为什么排除甲？'], 0),
    ('解析：以下两点解释第一题。', ['（1）为什么选择乙？', '（2）为什么排除甲？'], 2),
    ('解析：以下两点解释第一题。', ['1. 为什么选择乙？', '2. 为什么排除甲？'], 2),
    ('说明：以下两点分析第一题。', ['1. 为什么选择乙？', '2. 为什么排除甲？'], 3),
  ]) {
    test(
        'DOCX Review separates explanation subpoints from source numbering ($intro ${points.first} $following)',
        () async {
      final task = await _reviewSyntheticDocx(manager, [
        '1. 哪项符合条件？',
        'A. 甲',
        'B. 乙',
        '参考答案',
        '1. B',
        intro,
        ...points,
        if (following != 0) ...[
          '第$following题 计算三加三的结果。',
          '解析',
          '1. B',
          '$following. 六',
        ],
      ]);
      final rows = task.parsedData!;
      expect(rows.map((row) => row['q_num']),
          ['1', if (following != 0) '$following']);
      expect(rows.first['content'], '哪项符合条件？');
      expect(rows.first['options'], ['A. 甲', 'B. 乙']);
      expect(rows.first['standard_answer'], 'B');
      if (following != 0) {
        expect(rows.last['content'], '计算三加三的结果。');
        expect(rows.last['standard_answer'], '');
        expect(rows.last['raw_explanation'], '六');
      }
    });
  }

  test(
      'DOCX Review preserves the next option group after a local explanation and a partial key',
      () async {
    final task = await _reviewSyntheticDocx(manager, const [
      '1. 哪项符合条件？',
      'A. 甲',
      'B. 乙',
      '答案',
      '1. B',
      '解析：乙满足条件。',
      '2. 下列哪个数是偶数？',
      'A. 三',
      'B. 四',
      '解析',
      '1. B',
    ]);
    final rows = task.parsedData!;
    expect(rows.map((row) => row['q_num']), ['1', '2']);
    expect(rows.map((row) => row['content']), ['哪项符合条件？', '下列哪个数是偶数？']);
    expect(rows.map((row) => row['options']), [
      ['A. 甲', 'B. 乙'],
      ['A. 三', 'B. 四']
    ]);
    expect(rows.map((row) => row['standard_answer']), ['B', '']);
  });

  for (final appendix in [
    <String>[],
    ['解析', '1. 两个单位相加得二。']
  ]) {
    test(
        'DOCX Review keeps a complete operation without a matching footer ($appendix)',
        () async {
      final task = await _reviewSyntheticDocx(manager, [
        '1. 一加一等于多少？',
        '答案',
        '1. 二',
        '2. 计算三加三的结果。',
        ...appendix,
      ]);
      final rows = task.parsedData!;
      expect(rows.map((row) => row['q_num']), ['1', '2']);
      expect(rows.first['content'], '一加一等于多少？');
      expect(rows.last['content'], '计算三加三的结果。');
      expect(rows.map((row) => row['standard_answer']), ['二', '']);
    });
  }

  for (final correction in ['1. 三', '1. 答案：三。']) {
    test(
        'DOCX Review keeps a correction written in a pure explanation as a note ($correction)',
        () async {
      final task = await _reviewSyntheticDocx(manager, [
        '1. 求甲数。',
        '答案',
        '1. 答案：二',
        '解析',
        '两个单位相加。',
        '2. 求乙数。',
        '解析',
        correction,
        '2. 六',
      ]);
      final rows = task.parsedData!;
      expect(rows.map((row) => row['content']), ['求甲数。', '求乙数。']);
      expect(rows.map((row) => row['standard_answer']), ['二', '']);
      expect(rows.first['explanation'], contains(correction.substring(3)));
      expect(rows.last['explanation'], '六');
    });
  }

  test('DOCX Review carries a bare response through a standalone local note',
      () async {
    final task = await _reviewSyntheticDocx(manager, const [
      '1. 求甲数。',
      '答案',
      '二',
      '解析',
      '两个单位相加。',
      '2. 计算三加三的结果。',
      '解析',
      '1. 二',
    ]);
    final rows = task.parsedData!;
    expect(rows.map((row) => row['content']), ['求甲数。', '计算三加三的结果。']);
    expect(rows.map((row) => row['standard_answer']), ['二', '']);
    expect(rows.first['explanation'], contains('两个单位相加'));
  });

  for (final (local, footer) in [
    ('二', '十二。'),
    ('二', '十二'),
    ('二', '答案：十二。'),
    ('三米', '十三米。'),
    ('计算机', '台式计算机。'),
    ('蓝色', '深蓝色。'),
    ('2', 'x=2'),
    ('2', 'x＝2。'),
    ('二', 'x等于二'),
    ('二', '两个单位相加得二。'),
    ('二', '一和一相加为二。'),
    ('二', '两个单位相加是二。'),
    ('二', '计算后得到二'),
  ]) {
    test(
        'DOCX Review retains corrections and restatements as source explanations ($footer)',
        () async {
      final task = await _reviewSyntheticDocx(manager, [
        '1. 写出甲的值。',
        '答案',
        '1. 答案：$local',
        '解析',
        '按已知条件确定。',
        '2. 求乙数。',
        '解析',
        '1. $footer',
        '2. 六',
      ]);
      final rows = task.parsedData!;
      expect(rows.map((row) => row['q_num']), ['1', '2']);
      expect(rows.map((row) => row['content']), ['写出甲的值。', '求乙数。']);
      expect(rows.map((row) => row['standard_answer']), [local, '']);
      expect(rows.first['explanation'], contains(footer));
      expect(rows.last['explanation'], '六');
      expect(rows.first['explanation'], contains('按已知条件确定'));
    });
  }

  test('DOCX Review does not promote a noun after a repeated owner key',
      () async {
    final task = await _reviewSyntheticDocx(manager, const [
      '1. 写出一种输入设备。',
      '答案',
      '1. 鼠标',
      '2. 计算机。',
      '解析',
      '1. 鼠标',
    ]);
    final rows = task.parsedData!;
    expect(rows.map((row) => row['q_num']), ['1']);
    expect(rows.single['content'], '写出一种输入设备。');
    expect(rows.single['standard_answer'], '鼠标');
  });

  for (final (stem, local, footer) in [
    ('材料受力后由哪种形变转为哪种形变？', '塑性形变', '由弹性形变转为塑性形变'),
    ('材料受力后由哪种形变转为哪种形变？', '塑性形变', '答案：由弹性形变转为塑性形变'),
    ('写出初态和终态。', '液态', '从气态转为液态。'),
    ('写出初态和终态。', '液态', '由固态变为液态'),
    ('写出初态和终态。', '乙', '根据图示由甲改为乙'),
    ('写出初态和终态。', '液态', '由题设可知由固态转为液态。'),
    ('写出材料及其提供者。', '铜', '从题意可知由甲提供的材料是铜。'),
    ('求物体的质量。', '2', '由题意可知其质量为2'),
    ('求物体的平均速度。', '2', '由题意可知其平均速度为2'),
    ('写出质量的变化。', '2', '由题意可知其质量由1变为2'),
    ('求甲数。', '二', '解方程后可得二。'),
    ('求甲数。', '二', '解方程后，可得二。'),
    ('求甲数。', '二', '通过解方程可得二。'),
    ('写出完整法律术语。', '利益', '由合同约定的可得利益'),
    ('求甲数。', '二。', '解方程后可得二。'),
    ('求甲数。', '二', '解方程并验算后得到二。'),
    ('求甲数。', '二', '约分后可得二'),
    ('求尾项。', '乙', '根据质量守恒可得乙'),
    ('求甲数。', '二', '由能量守恒可得二。'),
    ('求尾项。', '乙', '由已知条件得乙'),
    ('求甲数。', '二', '这个数是二。'),
    ('求甲数。', '二', '结果为二。'),
    ('求甲数。', '二', '结论等于二。'),
    ('写出赋值等式。', '2', '结果=2。'),
    ('求甲数。', '二', '答案：解方程后可得二。'),
    ('求甲数。', '二', '解方程后可得十二。'),
  ]) {
    test(
        'DOCX Review retains transitions and solution steps in the explanation ($local / $footer)',
        () async {
      final task = await _reviewSyntheticDocx(manager, [
        '1. $stem',
        '答案',
        '1. 答案：$local',
        '解析',
        '按试题要求填写。',
        '2. 求乙数。',
        '解析',
        '1. $footer',
        '2. 六',
      ]);
      final rows = task.parsedData!;
      expect(rows.map((row) => row['q_num']), ['1', '2']);
      expect(rows.map((row) => row['content']), [stem, '求乙数。']);
      expect(rows.map((row) => row['standard_answer']), [local, '']);
      expect(rows.first['explanation'], contains(footer));
      expect(rows.last['explanation'], '六');
    });
  }

  for (final (stem, local, footer) in [
    ('写出字段的赋值等式。', '2', '计算结果=2'),
    ('写出字段的赋值等式。', '2', '计算结果＝2。'),
    ('写出字段的赋值等式。', '2', '化简系数 = 2'),
    ('写出完整名称。', '利益', '可得利益'),
    ('写出完整名称。', '利益', '预期可得利益。'),
    ('写出完整名称。', '利益损失', '可得利益损失'),
    ('写出完整名称。', '的值', '求得的值。'),
    ('求甲数。', '二', '从题意可知这个数是二。'),
    ('求甲数。', '二', '由条件可知其值为二'),
    ('求甲数。', '二', '代入条件可知这个数是二。'),
    ('求甲数。', '2', '根据题意计算可得2。'),
    ('求所得类别。', '利益', '由此可得利益。'),
  ]) {
    test(
        'DOCX Review retains fields, terms and derivations in the explanation ($footer)',
        () async {
      final task = await _reviewSyntheticDocx(manager, [
        '1. $stem',
        '答案',
        '1. 答案：$local',
        '解析',
        '按已知条件确定。',
        '2. 求乙数。',
        '解析',
        '1. $footer',
        '2. 六',
      ]);
      final rows = task.parsedData!;
      expect(rows.map((row) => row['q_num']), ['1', '2']);
      expect(rows.map((row) => row['content']), [stem, '求乙数。']);
      expect(rows.map((row) => row['standard_answer']), [local, '']);
      expect(rows.first['explanation'], contains(footer));
      expect(rows.last['explanation'], '六');
    });
  }

  for (final (stem, footer) in [
    ('求物体的质量。', '由题意可知其质量为2'),
    ('求物体的质量。', '由题意可知质量为2'),
    ('求物体的质量。', '由题意可知该物体的质量为2'),
    ('求物体的平均速度。', '由题意可知其平均速度为2'),
    ('求物体的平均速度。', '由题意可知平均速度为2'),
    ('写出质量的变化。', '由题意可知质量由1变为2'),
  ]) {
    test(
        'DOCX Review preserves the numbered explanation about the requested measure ($stem $footer)',
        () async {
      final task = await _reviewSyntheticDocx(manager, [
        '1. $stem',
        '答案',
        '1. 答案：2',
        '解析',
        '按试题要求填写。',
        '2. 求乙数。',
        '解析',
        '1. $footer',
        '2. 六',
      ]);
      final rows = task.parsedData!;
      expect(rows.map((row) => row['q_num']), ['1', '2']);
      expect(rows.map((row) => row['content']), [stem, '求乙数。']);
      expect(rows.map((row) => row['standard_answer']), ['2', '']);
      expect(rows.first['explanation'], contains(footer));
      expect(rows.last['explanation'], '六');
    });
  }

  for (final (stem, footer) in [
    ('已知密度，求物体的质量。', '由题意可知质量为2'),
    ('已知质量，求密度。', '由题意可知质量为2'),
    ('已知物体的密度，求其速度。', '由题意可知其密度为2'),
    ('已知物体的密度，求其速度。', '由题意可知速度为2'),
    ('甲的质量是多少？', '由题意可知甲的质量为2'),
    ('甲的质量是多少？', '由题意可知乙的质量为2'),
    ('乙球的质量为1，求甲球的质量。', '由题意可知甲球的质量为2'),
    ('乙球的质量为1，求甲球的质量。', '由题意可知乙球的质量为2'),
    ('求甲球的质量。', '由题意可知该球的质量为2'),
    ('已知甲球的速度，求甲球的质量。', '由题意可知速度为2'),
    ('求物体的平均速度。', '由题意可知速度为2'),
    ('求物体的平均速度。', '由题意可知瞬时速度为2'),
    ('求物体的质量。', '由题意可知其速度和质量为2'),
    ('求巡航速度。', '由题意可知速度为2'),
    ('求角速度。', '由题意可知速度为2'),
    ('求角速度。', '由题意可知角速度为2'),
    ('求摩尔质量。', '由题意可知质量为2'),
    ('求摩尔质量。', '由题意可知摩尔质量为2'),
    ('求该物体的质量。', '由题意可知物体的质量为2'),
    ('求甲车的巡航速度。', '由题意可知巡航速度为2'),
    ('求甲乙两球的质量。', '由题意可知质量为2'),
    ('先求速度，求质量。', '由题意可知质量为2'),
    ('求物体的质量和速度。', '由题意可知速度为2'),
    ('求物体的质量。', '由题意可知质量为12'),
    ('求物体的质量。', '由题意可知质量为2千克'),
    ('求物体的质量。', '正确答案：12'),
    ('求物体的质量。', '答案：由题意可知质量为2'),
  ]) {
    test(
        'DOCX Review attaches complete quantity explanations to their source number ($stem $footer)',
        () async {
      final task = await _reviewSyntheticDocx(manager, [
        '1. $stem',
        '答案',
        '1. 答案：2',
        '解析',
        '按试题要求填写。',
        '2. 求乙数。',
        '解析',
        '1. $footer',
        '2. 六',
      ]);
      final rows = task.parsedData!;
      expect(rows.map((row) => row['q_num']), ['1', '2']);
      expect(rows.map((row) => row['content']), [stem, '求乙数。']);
      expect(rows.map((row) => row['standard_answer']), ['2', '']);
      expect(rows.first['explanation'], contains(footer));
      expect(rows.last['explanation'], '六');
    });
  }

  for (final swap in [false, true]) {
    test('DOCX Review binds local quantity evidence by source number ($swap)',
        () async {
      const mass = '由题意可知质量为2';
      const speed = '由题意可知平均速度为2';
      final task = await _reviewSyntheticDocx(manager, [
        '1. 求甲球的质量。',
        '答案',
        '1. 答案：2',
        '解析',
        '按条件计算。',
        '2. 求乙球的平均速度。',
        '答案',
        '2. 答案：2',
        '解析',
        '按条件计算。',
        '3. 求丙数。',
        '解析',
        '1. ${swap ? speed : mass}',
        '2. ${swap ? mass : speed}',
        '3. 六',
      ]);
      final rows = task.parsedData!;
      expect(rows.map((row) => row['q_num']), ['1', '2', '3']);
      expect(
          rows.map((row) => row['content']), ['求甲球的质量。', '求乙球的平均速度。', '求丙数。']);
      expect(rows.map((row) => row['standard_answer']), ['2', '2', '']);
      expect(rows[0]['explanation'], contains(swap ? speed : mass));
      expect(rows[1]['explanation'], contains(swap ? mass : speed));
      expect(rows[2]['explanation'], '六');
    });
  }
  test('DOCX Review declines new quantity evidence for a duplicate number',
      () async {
    const footer = '由题意可知速度为2';
    final task = await _reviewSyntheticDocx(manager, const [
      '1. 求甲球的质量。',
      '1. 求乙球的速度。',
      '答案',
      '1. 答案：2',
      '解析',
      '按条件计算。',
      '2. 求丙数。',
      '解析',
      '1. $footer',
      '2. 六',
    ]);
    final rows = task.parsedData!;
    expect(rows.map((row) => row['q_num']), ['1', '2']);
    expect(rows.map((row) => row['standard_answer']), ['2', '']);
    expect(rows.first['explanation'], contains(footer));
    expect(rows.last['raw_explanation'], '六');
  });

  for (final (tail, thirdAnswer) in [
    (['1. B', '2. 乙', '3. 六'], '六'),
    (['1. B'], ''),
  ]) {
    test(
        'DOCX Review respects the declared two subpoints with a partial or extra key ($tail)',
        () async {
      final task = await _reviewSyntheticDocx(manager, [
        '1. 哪项符合条件？',
        'A. 甲',
        'B. 乙',
        '答案',
        '1. B',
        '说明：以下两点分析第一题。',
        '1. 为什么选择乙？',
        '2. 为什么排除甲？',
        '3. 计算三加三的结果。',
        '解析',
        ...tail,
      ]);
      final rows = task.parsedData!;
      expect(rows.map((row) => row['q_num']), ['1', '3']);
      expect(rows.map((row) => row['content']), ['哪项符合条件？', '计算三加三的结果。']);
      expect(rows.first['options'], ['A. 甲', 'B. 乙']);
      expect(rows.map((row) => row['standard_answer']), ['B', '']);
      expect(rows.last['raw_explanation'],
          thirdAnswer.isEmpty ? isNull : thirdAnswer);
    });
  }

  test('DOCX Review keeps a quoted answer inside its local explanation',
      () async {
    final task = await _reviewSyntheticDocx(
        manager,
        const [
          '1. 哪项符合条件？',
          'A. 甲',
          'B. 乙',
          '答案',
          '1. B',
          '解析：注意。答案：A 是常见误解。',
          '2. 三加三等于多少？',
          '解析',
          '1. B',
          '2. 六',
        ],
        retention: newDocumentImportExplanationRetentionMode);
    final rows = task.parsedData!;
    expect(rows.map((row) => row['q_num']), ['1', '2']);
    expect(rows.first['options'], ['A. 甲', 'B. 乙']);
    expect(rows.first['explanation'], contains('答案：A 是常见误解。'));
    expect(rows.map((row) => row['standard_answer']), ['B', '']);
    expect(rows.last['raw_explanation'], '六');
  });

  test('DOCX Review keeps both answers in a multi-question terminal table',
      () async {
    final task = await _reviewSyntheticDocx(manager, const [
      '1. 写出一种输入设备。',
      '2. 写出另一种输入设备。',
      '参考答案',
      '1. 鼠标',
      '2. 键盘',
      '下面两点说明第一题。',
      '1. 为什么选鼠标？',
      '2. 为什么排除显示器？',
    ]);
    final rows = task.parsedData!;
    expect(rows.map((row) => row['q_num']), ['1', '2']);
    expect(rows.map((row) => row['standard_answer']), ['鼠标', '键盘']);
  });

  for (final separateHeading in [false, true]) {
    test(
        'DOCX Review binds a bare answer and its final point list ($separateHeading)',
        () async {
      final task = await _reviewSyntheticDocx(manager, [
        '1. 哪项符合条件？',
        'A. 甲',
        'B. 乙',
        '答案',
        'B',
        if (separateHeading) '解析',
        '下面两点说明第一题。',
        '1. 为什么选择乙？',
        '2. 为什么排除甲？',
      ]);
      final rows = task.parsedData!;
      expect(rows.map((row) => row['q_num']), ['1']);
      expect(rows.single['content'], '哪项符合条件？');
      expect(rows.single['options'], ['A. 甲', 'B. 乙']);
      expect(rows.single['standard_answer'], 'B');
    });
  }

  test(
      'DOCX Review attaches consecutive local sections to their original stems',
      () async {
    final task = await _reviewSyntheticDocx(manager, const [
      '1. 求甲数。',
      '答案',
      '二',
      '解析：甲由两个单位组成。',
      '',
      '2. 求乙数。',
      '参考答案',
      '2. 四',
      '说明：乙是甲的两倍。',
      '',
      '3. 三加三得多少？',
      '4. 四加四得多少？',
      '解析',
      '1. 二',
      '3. 六',
      '4. 八',
    ]);
    final rows = task.parsedData!;
    expect(rows.map((row) => row['q_num']), ['1', '2', '3', '4']);
    expect(rows.map((row) => row['content']),
        ['求甲数。', '求乙数。', '三加三得多少？', '四加四得多少？']);
    expect(rows.map((row) => row['standard_answer']), ['二', '四', '', '']);
    expect(rows.skip(2).map((row) => row['explanation']), ['六', '八']);
    expect(rows.first['explanation'], contains('甲由两个单位组成'));
    expect(rows[1]['explanation'], contains('乙是甲的两倍'));
  });

  for (final heading in ['答案', '参考答案']) {
    for (final (stem, local, secondAnswer) in [
      ('A 与 B 两点相距多少？', '二', '五米'),
      ('B 与 A 两点相距多少？', '1. 二', '五米'),
      ('A 与 B 两点相距多少？', '二', ''),
      ('B 与 A 两点相距多少？', '1. 二', ''),
      ('答案42是否正确？', '二', '是'),
      ('计算两点间的距离。', '二', '五米'),
    ]) {
      test(
          'DOCX Review resumes the body at $heading after $local for $stem ($secondAnswer)',
          () async {
        final task = await _reviewSyntheticDocx(manager, [
          '1. 一加一等于多少？',
          heading,
          local,
          '2. $stem',
          '解析',
          '1. 二',
          if (secondAnswer.isNotEmpty) '2. $secondAnswer',
        ]);
        final rows = task.parsedData!;
        expect(rows.map((row) => row['q_num']), ['1', '2']);
        expect(rows.first['content'], contains('一加一等于多少？'));
        expect(rows.last['content'], stem);
        expect(rows.map((row) => row['standard_answer']), ['二', '']);
        expect(rows.last['raw_explanation'],
            secondAnswer.isEmpty ? isNull : secondAnswer);
      });
    }
  }

  for (final heading in ['参考答案', '答案']) {
    for (final withNote in [false, true]) {
      test('DOCX Review ignores an orphan in $heading (note $withNote)',
          () async {
        final task = await _reviewSyntheticDocx(manager, [
          '1. 写出一种输入设备。',
          heading,
          '1. 鼠标',
          '2. 计算机。',
          if (withNote) ...['解析', '1. 鼠标属于输入设备。'],
        ]);
        final rows = task.parsedData!;
        expect(rows.map((row) => row['q_num']), ['1']);
        expect(rows.single['content'], '写出一种输入设备。');
        expect(rows.single['standard_answer'], '鼠标');
      });
    }
  }

  test('DOCX Review can resume an empty local heading at a corroborated stem',
      () async {
    final task = await _reviewSyntheticDocx(manager, const [
      '1. 填写结果。',
      '答案',
      '2. A 与 B 两点相距多少？',
      '解析',
      '1. 二',
      '2. 五米',
    ]);
    final rows = task.parsedData!;
    expect(rows.map((row) => row['q_num']), ['1', '2']);
    expect(rows.first['content'], contains('填写结果。'));
    expect(rows.last['content'], 'A 与 B 两点相距多少？');
    expect(rows.map((row) => row['standard_answer']), ['', '']);
    expect(rows.map((row) => row['raw_explanation']), ['二', '五米']);
  });

  for (final heading in ['参考答案', '答案']) {
    for (final lastPoint in ['为什么排除甲？', 'A 与 B 为何不能同时成立？']) {
      test('DOCX Review keeps numbered commentary in $heading for $lastPoint',
          () async {
        final task = await _reviewSyntheticDocx(manager, [
          '1. 哪项符合条件？',
          'A. 甲',
          'B. 乙',
          heading,
          '1. B',
          '解析',
          '下面按两点说明第一题。',
          '1. 为什么选择乙？',
          '2. $lastPoint',
        ]);
        final rows = task.parsedData!;
        expect(rows.map((row) => row['q_num']), ['1']);
        expect(rows.single['content'], '哪项符合条件？');
        expect(rows.single['options'], ['A. 甲', 'B. 乙']);
        expect(rows.single['standard_answer'], 'B');
      });
    }
  }

  for (final (first, second, expected) in [
    ('答案42', '正确答案2.5', ['42', '2.5']),
    ('答案：42', '正确答案：2.5', ['42', '2.5']),
    ('正确答案-2', '答案3.0厘米', ['-2', '3.0厘米']),
  ]) {
    test('DOCX Review reads labelled numeric values $first and $second',
        () async {
      final task = await _reviewSyntheticDocx(manager, [
        '1. 求六乘七的积。',
        '2. 求五除以二。',
        '参考答案',
        '1.$first',
        '2.$second',
      ]);
      final rows = task.parsedData!;
      expect(rows.map((row) => row['q_num']), ['1', '2']);
      expect(rows.map((row) => row['content']), ['求六乘七的积。', '求五除以二。']);
      expect(rows.map((row) => row['standard_answer']), expected);
    });
  }

  test(
      'DOCX Review keeps numbered questions inside an inline option explanation',
      () async {
    final task = await _reviewSyntheticDocx(manager, const [
      '1. 哪项符合条件？',
      'A. 甲',
      'B. 乙',
      '答案',
      '1. B 解析：以下按两点说明第一题。',
      '1. 为什么选择乙？',
      '2. 为什么排除甲？',
    ]);
    final rows = task.parsedData!;
    expect(rows.map((row) => row['q_num']), ['1']);
    expect(rows.single['content'], '哪项符合条件？');
    expect(rows.single['standard_answer'], 'B');
  });

  for (final repeatFirstAnswer in [false, true]) {
    test('DOCX Review treats 答案 inside a stem as prose ($repeatFirstAnswer)',
        () async {
      final task = await _reviewSyntheticDocx(manager, [
        '1. 选出正确的项。',
        'A. 甲',
        'B. 乙',
        '答案',
        'A',
        '2. 答案应保留几位小数？',
        '解析',
        if (repeatFirstAnswer) '1. A',
        '2. 两位',
      ]);
      final rows = task.parsedData!;
      expect(rows.map((row) => row['q_num']), ['1', '2']);
      expect(rows.map((row) => row['content']), ['选出正确的项。', '答案应保留几位小数？']);
      expect(rows.map((row) => row['standard_answer']), ['A', '']);
      expect(rows.last['raw_explanation'], '两位');
    });
  }

  for (final (name, local, stem, appendix, expected) in [
    ('missing answer', ['二'], '三加三等于多少？', ['1. 二'], ['二', '']),
    ('numeric answer', ['2.0'], '求三个六的和。', ['1. 2.0', '2. 十八'], ['2.0', '十八']),
    (
      'numbered local answer',
      ['1. 二', '解析', '可用两个单位计数。'],
      '三加三等于多少？',
      ['1. 二', '2. 六'],
      ['二', '六']
    ),
    (
      'labelled local answer',
      ['1答案：二', '解析', '两个单位相加。'],
      '三加三等于多少？',
      ['1. 二', '2. 六'],
      ['二', '六']
    ),
    (
      'punctuated answer label',
      ['1. 答案：二', '解析', '可用两个单位计数。'],
      '三加三等于多少？',
      ['1. 二', '2. 六'],
      ['二', '六']
    ),
  ]) {
    test('DOCX Review preserves the source stems with a $name', () async {
      final task = await _reviewSyntheticDocx(manager, [
        '1. 一加一等于多少？',
        '答案',
        ...local,
        '2. $stem',
        '解析',
        ...appendix,
      ]);
      final rows = task.parsedData!;
      expect(rows.map((row) => row['q_num']), ['1', '2']);
      expect(rows.first['content'], contains('一加一等于多少？'));
      expect(rows.last['content'], stem);
      expect(rows.map((row) => row['standard_answer']), [expected.first, '']);
      expect(rows.last['raw_explanation'],
          expected.last.isEmpty ? isNull : expected.last);
    });
  }

  test('DOCX Review keeps labelled answer entries and ignores orphan entries',
      () async {
    final task = await _reviewSyntheticDocx(manager, const [
      '1. 写出单位。',
      '2. 保留几位？',
      '参考答案',
      'A',
      '1. 答案：厘米',
      '2. 答案：两位',
      '3. 答案：未知？',
      '4. 蓝色。',
      '解析',
      '4. 蓝色',
      '5. B 你知道原因吗？',
      '6. 本题逐项辨析如下。',
      'A. 第一项不合适。',
      'B. 第二项合适。',
      '7. 计算机',
    ]);
    final rows = task.parsedData!;
    expect(rows.map((row) => row['q_num']), ['1', '2']);
    expect(rows.map((row) => row['content']), ['写出单位。', '保留几位？']);
    expect(rows.map((row) => row['standard_answer']), ['厘米', '两位']);
  });

  for (final quantity in ['2.0', '2.0米']) {
    test('DOCX Review does not turn $quantity into a skipped question number',
        () async {
      final task = await _reviewSyntheticDocx(manager, [
        '1. 填写结果。',
        '答案',
        quantity,
        '3. 求三个六的和。',
        '解析',
        '1. $quantity',
        '3. 十八',
      ]);
      final rows = task.parsedData!;
      expect(rows.map((row) => row['q_num']), ['1', '3']);
      expect(rows.last['content'], '求三个六的和。');
      expect(rows.map((row) => row['standard_answer']), [quantity, '']);
      expect(rows.last['raw_explanation'], '十八');
    });
  }

  test('DOCX Review keeps option commentary across successive note headings',
      () async {
    final task = await _reviewSyntheticDocx(manager, const [
      '1. 请选择正确项。',
      'A. 甲',
      'B. 乙',
      '2. 求颜色。',
      '3. 选出颜色。',
      'A. 青',
      'B. 红',
      '参考答案',
      '1. 见下文',
      '2. 蓝色',
      '3. A',
      '分析：逐题说明。',
      '解析',
      '1. 正确答案：B',
      'A. 第一项错。',
      'B. 第二项对。',
      '解析',
      '2. B 只是选项点评。',
      '3. 正确答案：B',
      'A. 第一项正确。',
      'B. 第二项错误。',
    ]);
    final byNumber = {
      for (final row in task.parsedData!) row['q_num']: row['standard_answer']
    };
    expect(task.parsedData, hasLength(3));
    expect(byNumber, {'1': '见下文', '2': '蓝色', '3': 'A'});
    expect(
        task.parsedData!
            .firstWhere((r) => r['q_num'] == '1')['raw_explanation'],
        contains('正确答案：B'));
  });

  test('DOCX Review confirms an imperative stem from a later spaced key',
      () async {
    final task = await _reviewSyntheticDocx(manager, const [
      '1. 填写结果。',
      '答案',
      '甲',
      '（3）求第二组的和。',
      '解析',
      '1 甲',
      '3 六',
    ]);
    final rows = task.parsedData!;
    expect(rows.map((row) => row['q_num']), ['1', '3']);
    expect(rows.last['content'], contains('求第二组的和。'));
    expect(rows.map((row) => row['standard_answer']), ['甲', '']);
    expect(rows.last['raw_explanation'], '六');
  });

  test('DOCX Review does not promote an unmatched key item to a question',
      () async {
    final task = await _reviewSyntheticDocx(manager, const [
      '1. 填写结果。',
      '答案',
      '甲',
      '3. 另一个值',
      '1. 甲',
      '解析',
      '4. 丁',
    ]);
    final rows = task.parsedData!;
    expect(rows.map((row) => row['q_num']), ['1']);
    expect(rows.single['content'], '填写结果。');
    expect(rows.single['standard_answer'], '甲');
  });

  for (final section in ['分析：逐题说明。', '解析']) {
    test('DOCX Review accepts a labelled choice over a short text in $section',
        () async {
      final task = await _reviewSyntheticDocx(manager, [
        '1. 请选择符合条件的选项。',
        'A. 甲',
        'B. 乙',
        '2. 求颜色。',
        '参考答案',
        '1. 见下文',
        '2. 蓝色',
        section,
        '1. 正确答案：B',
      ]);
      final rows = task.parsedData!;
      expect(rows.map((row) => row['q_num']), ['1', '2']);
      expect(rows[0]['options'], ['A. 甲', 'B. 乙']);
      expect(rows.map((row) => row['standard_answer']),
          [section == '解析' ? '见下文' : 'B', '蓝色']);
      if (section == '解析') {
        expect(rows.first['raw_explanation'], '正确答案：B');
      }
    });
  }

  test('DOCX Review distinguishes a labelled choice from option commentary',
      () async {
    final task = await _reviewSyntheticDocx(manager, const [
      '1. 第一题。',
      'A. 甲',
      'B. 乙',
      '2. 第二题。',
      'A. 丙',
      'B. 丁',
      '3. 第三题。',
      'A. 戊',
      'B. 己',
      '参考答案',
      '1. 见下文',
      '2. 见图',
      '3. A',
      '解析',
      '1. 正确答案：B',
      'A. 甲不符合。',
      'B. 乙符合。',
      '2. B 只是选项点评。',
      '3. 正确答案：B',
    ]);
    final rows = task.parsedData!;
    expect(rows.map((row) => row['q_num']), ['1', '2', '3']);
    expect(rows.map((row) => row['standard_answer']), ['见下文', '见图', 'A']);
    expect(rows.first['raw_explanation'], contains('正确答案：B'));
  });

  for (final (first, intro, choice, expected) in [
    ('见下文', '选择题答案如下：', 'B', 'B'),
    ('见下文', '', 'B', 'B'),
    ('见下文', '选择题答案如下：', '正确答案：B', 'B'),
    ('见图', '以下是选择题的参考答案：', 'B', 'B'),
    ('见下文', '下面引用第1题的选项作为解析：', 'B', '见下文'),
    ('见下文', '对第2题的答案作如下说明：', 'B', '见下文'),
    ('A', '选择题答案如下：', 'B', 'A'),
  ]) {
    test(
        'DOCX Review separates answer groups from notes ($first $intro $choice)',
        () async {
      final task = await _reviewSyntheticDocx(manager, [
        '1. 请选择符合条件的选项。',
        'A. 甲',
        'B. 乙',
        '2. 求颜色。',
        '参考答案',
        '1. $first',
        '2. 蓝色',
        if (intro.isNotEmpty) intro,
        '1. $choice',
      ]);
      final rows = task.parsedData!;
      expect(rows.map((row) => row['q_num']), ['1', '2']);
      expect(rows.map((row) => row['content']), ['请选择符合条件的选项。', '求颜色。']);
      expect(rows.first['options'], ['A. 甲', 'B. 乙']);
      expect(rows.map((row) => row['standard_answer']), [expected, '蓝色']);
    });
  }

  const twoChoiceQuestions = [
    '1. 第一题。',
    'A. 甲',
    'B. 乙',
    '2. 第二题。',
    'A. 丙',
    'B. 丁',
  ];
  for (final resume in [false, true]) {
    test(
        'DOCX Review keeps an answer heading inside the quoted example ($resume)',
        () async {
      final task = await _reviewSyntheticDocx(manager, [
        ...twoChoiceQuestions,
        '参考答案',
        '1. 见下文',
        '2. A',
        '下面两行引用学生的错误作答，仅作解析：',
        '选择题答案如下：',
        '1. B',
        if (resume) ...['以下是选择题的参考答案：', '1. A'],
      ]);
      final rows = task.parsedData!;
      expect(rows.map((row) => row['q_num']), ['1', '2']);
      expect(rows.map((row) => row['content']), ['第一题。', '第二题。']);
      expect(rows.map((row) => row['standard_answer']),
          [resume ? 'A' : '见下文', 'A']);
    });
  }
  test('DOCX Review resumes the answer list after a retrospective note',
      () async {
    final task = await _reviewSyntheticDocx(manager, [
      ...twoChoiceQuestions,
      '参考答案',
      '1. 见下文',
      '2. A',
      '上文引用的错误做法已作说明。',
      '选择题答案如下：',
      '1. B',
    ]);
    final rows = task.parsedData!;
    expect(rows.map((row) => row['q_num']), ['1', '2']);
    expect(rows.map((row) => row['standard_answer']), ['B', 'A']);
  });
  for (final (intro, sample, resume, expected) in [
    ('下面两行是学生的错误作答，仅作解析：', 'B', false, '见下文'),
    ('下面两行是学生的错误作答，不能作为标准答案：', 'B', false, '见下文'),
    ('下列两行不能作为标准答案：', 'B', false, '见下文'),
    ('以下是学生的错误示范：', 'B', false, '见下文'),
    ('学生误答示例：', 'B', false, '见下文'),
    ('学生的错误作答如下，仅作解析：', '正确答案：B', false, '见下文'),
    ('下面仅作解析：', 'B', false, '见下文'),
    ('下面两行是反例：', 'B', true, 'A'),
    ('上面是学生的错误作答，下面给出标准答案：', 'B', false, 'B'),
    ('上述两行是学生的错误作答，仅作解析。', 'B', false, 'B'),
    ('下面两行是正式的标准答案：', 'B', false, 'B'),
  ]) {
    test('DOCX Review follows the declared ownership of an example ($intro)',
        () async {
      final task = await _reviewSyntheticDocx(manager, [
        ...twoChoiceQuestions,
        '参考答案',
        '1. 见下文',
        '2. A',
        intro,
        '选择题答案如下：',
        '1. $sample',
        if (resume) ...['示例到此结束。', '选择题答案如下：', '1. A'],
      ]);
      final rows = task.parsedData!;
      expect(rows.map((row) => row['q_num']), ['1', '2']);
      expect(rows.map((row) => row['content']), ['第一题。', '第二题。']);
      expect(rows.map((row) => row['options']), [
        ['A. 甲', 'B. 乙'],
        ['A. 丙', 'B. 丁']
      ]);
      expect(rows.map((row) => row['standard_answer']), [expected, 'A']);
    });
  }
  test('DOCX Review ignores an example at the start of the answer section',
      () async {
    final task = await _reviewSyntheticDocx(manager, [
      ...twoChoiceQuestions,
      '参考答案',
      '下面两行是学生的错误作答，仅作解析：',
      '参考答案',
      '1. 正确答案：B',
      '选择题答案如下：',
      '2. A',
    ]);
    final rows = task.parsedData!;
    expect(rows.map((row) => row['q_num']), ['1', '2']);
    expect(rows.map((row) => row['standard_answer']), ['', 'A']);
  });
  for (final (name, count, quoted, following, expected) in [
    (
      'retrospective first line',
      '三',
      ['上文条件整理如下：', '选择题答案如下：', '1. B'],
      <String>[],
      '见下文'
    ),
    (
      'neutral first line',
      '三',
      ['先整理条件：', '选择题答案如下：', '1. B'],
      <String>[],
      '见下文'
    ),
    (
      'blank paragraphs',
      '3',
      ['上文条件整理如下：', '', '参考答案', '   ', '1. 正确答案：B'],
      ['正式答案', '1. A'],
      'A'
    ),
    (
      'multiple internal directions',
      '四',
      ['上文指示如下：', '以上结论仅供讨论。', '参考答案', '1. B'],
      ['正式答案', '1. A'],
      'A'
    ),
    (
      'nested directive cannot extend',
      '三',
      ['参考答案', '1. B', '下面八行是学生的错误作答，仅作解析：'],
      ['正式答案', '1. A'],
      'A'
    ),
    (
      'nested directive cannot shorten',
      '四',
      ['下面一行是学生的错误作答：', '先整理条件。', '正式答案', '1. 正确答案：B'],
      <String>[],
      '见下文'
    ),
    (
      'end marker inside the example',
      '三',
      ['示例到此结束。', '正式答案', '1. 正确答案：B'],
      <String>[],
      '见下文'
    ),
    (
      'EOF before requested count',
      '五',
      ['上文所述。', '正式答案', '1. 正确答案：B'],
      <String>[],
      '见下文'
    ),
    (
      'label after final quoted heading',
      '二',
      ['先列条件。', '选择题答案如下：'],
      ['1. 正确答案：A'],
      'A'
    ),
    (
      'normal end for uncounted example',
      '',
      ['选择题答案如下：', '1. B'],
      ['示例到此结束。', '正式答案', '1. A'],
      'A'
    ),
  ]) {
    test('DOCX Review honors the declared example length ($name)', () async {
      final task = await _reviewSyntheticDocx(manager, [
        ...twoChoiceQuestions,
        '参考答案',
        '1. 见下文',
        '2. A',
        '下面${count.isEmpty ? '' : '$count行'}引用学生的错误作答，仅作解析：',
        ...quoted,
        ...following,
      ]);
      final rows = task.parsedData!;
      expect(rows.map((row) => row['q_num']), ['1', '2']);
      expect(rows.map((row) => row['content']), ['第一题。', '第二题。']);
      expect(rows.map((row) => row['options']), [
        ['A. 甲', 'B. 乙'],
        ['A. 丙', 'B. 丁']
      ]);
      expect(rows.map((row) => row['standard_answer']), [expected, 'A']);
    });
  }
  for (final heading in ['正式答案', '上面是学生的错误作答，下面给出标准答案：']) {
    test(
        'DOCX Review resumes at an official heading after an example ($heading)',
        () async {
      final task = await _reviewSyntheticDocx(manager, [
        ...twoChoiceQuestions,
        '参考答案',
        '1. 见下文',
        '2. A',
        '以下是学生的错误示范：',
        '参考答案',
        '1. 正确答案：B',
        heading,
        '1. A',
        '2. B',
      ]);
      final rows = task.parsedData!;
      expect(rows.map((row) => row['q_num']), ['1', '2']);
      expect(rows.map((row) => row['content']), ['第一题。', '第二题。']);
      expect(rows.map((row) => row['standard_answer']), ['A', 'A']);
    });
  }
  test(
      'DOCX Review keeps both items unanswered when the footer contains only an example',
      () async {
    final task = await _reviewSyntheticDocx(manager, [
      ...twoChoiceQuestions,
      '参考答案',
      '以下是学生的错误示范：',
      '参考答案',
      '1. 正确答案：B',
    ]);
    final rows = task.parsedData!;
    expect(rows.map((row) => row['q_num']), ['1', '2']);
    expect(rows.map((row) => row['content']), ['第一题。', '第二题。']);
    expect(rows.map((row) => row['standard_answer']), ['', '']);
  });
  test(
      'DOCX Review ends an uncounted answer example before the next source prompt',
      () async {
    final task = await _reviewSyntheticDocx(manager, const [
      '1. 求甲数。',
      '答案',
      '1. 二',
      '以下是学生的错误示范：',
      '选择题答案如下：',
      '1. B',
      '第2题 计算三加三的结果。',
      '解析',
      '2. 六',
    ]);
    final rows = task.parsedData!;
    expect(rows.map((row) => row['q_num']), ['1', '2']);
    expect(rows.map((row) => row['content']), ['求甲数。', '计算三加三的结果。']);
    expect(rows.map((row) => row['standard_answer']), ['二', '']);
    expect(rows.last['raw_explanation'], '六');
  });
  test(
      'DOCX Review restores the source prompt immediately after a counted example',
      () async {
    final task = await _reviewSyntheticDocx(manager, const [
      '1. 求甲数。',
      '答案',
      '1. 二',
      '下面三行是学生的错误作答：',
      '上文条件如下：',
      '参考答案',
      '1. 正确答案：B',
      '第2题 计算三加三的结果。',
      '解析',
      '2. 六',
    ]);
    final rows = task.parsedData!;
    expect(rows.map((row) => row['q_num']), ['1', '2']);
    expect(rows.map((row) => row['content']), ['求甲数。', '计算三加三的结果。']);
    expect(rows.map((row) => row['standard_answer']), ['二', '']);
    expect(rows.last['raw_explanation'], '六');
    expect(rows.first['explanation'], contains('1. 正确答案：B'));
  });
  test('DOCX Review keeps a numbered source stem about a wrong answer',
      () async {
    final task = await _reviewSyntheticDocx(manager, const [
      '1. 求甲数。',
      '答案',
      '1. 二',
      '2. 学生的错误作答如下：',
      'A. 甲',
      'B. 乙',
      '解析',
      '1. 二',
      '2. A',
    ]);
    final rows = task.parsedData!;
    // Review sorts the choice item ahead of the subjective item.
    expect(rows.map((row) => row['q_num']), ['2', '1']);
    expect(rows.first['content'], '学生的错误作答如下：');
    expect(rows.first['options'], ['A. 甲', 'B. 乙']);
    expect(rows.map((row) => row['standard_answer']), ['', '二']);
    expect(rows.first['raw_explanation'], 'A');
  });
  for (final (name, key, expected) in [
    (
      'two explicit answers before option commentary',
      [
        '1. B',
        '2. A',
        '解析',
        '1. 本题逐项辨析如下。',
        'A. 甲不符合条件。',
        'B. 乙符合条件。',
      ],
      ['B', 'A']
    ),
    ('a partial key after an unnumbered option', ['B', '2. A'], ['', 'A']),
  ]) {
    test('DOCX Review retains $name', () async {
      final task = await _reviewSyntheticDocx(
          manager, [...twoChoiceQuestions, '参考答案', ...key]);
      final rows = task.parsedData!;
      expect(rows.map((row) => row['q_num']), ['1', '2']);
      expect(rows.map((row) => row['content']), ['第一题。', '第二题。']);
      expect(rows.map((row) => row['options']), [
        ['A. 甲', 'B. 乙'],
        ['A. 丙', 'B. 丁']
      ]);
      expect(rows.map((row) => row['standard_answer']), expected);
    });
  }

  test('DOCX Review retains successive space-separated answers after a note',
      () async {
    final task = await _reviewSyntheticDocx(manager, const [
      '1. 甲的颜色。',
      '2. 乙的颜色。',
      '3. 丙的颜色。',
      '参考答案',
      '1 红色 解析：样品为红色。',
      '2 蓝色',
      '3 白色',
    ]);
    final rows = task.parsedData!;
    expect(rows.map((row) => row['q_num']), ['1', '2', '3']);
    expect(rows.map((row) => row['standard_answer']), ['红色', '蓝色', '白色']);
  });

  test('DOCX Review prefers objective keys and rejects unsafe subjective text',
      () async {
    final task = await _reviewSyntheticDocx(manager, [
      '1. 判断甲。',
      '2. 判断乙。',
      '3. 简答甲。',
      '4. 简答乙。',
      '5. 简答丙。',
      '6. 简答丁。',
      '答案',
      '1: 短文本',
      '1: 正确',
      '2: 错误',
      '2: 短文本',
      '3: ${'字' * 80}',
      '4: ${'字' * 81}',
      '5: 因为条件成立所以可知。',
      '6: 答案：',
      '不应从无编号的下一行取值',
    ]);
    expect(task.parsedData!.map((row) => row['standard_answer']),
        ['√', '×', '字' * 80, '', '', '']);
  });

  test('DOCX Review retains a single row for a repeated source number',
      () async {
    final task = await _reviewSyntheticDocx(manager, const [
      '1. 示例',
      '1. 保留的较长题干。',
      '2. 第二题。',
      '参考答案',
      '1. 甲',
      '2. 乙',
    ]);
    final rows = task.parsedData!;
    expect(rows.map((row) => row['q_num']), ['1', '2']);
    expect(rows.map((row) => row['content']), ['保留的较长题干。', '第二题。']);
    expect(rows.map((row) => row['standard_answer']), ['甲', '乙']);
  });

  test('legacy Review deduplicates true repeats with or without a number',
      () async {
    const numbered = {'q_num': '1', 'content': 'Synthetic stem', 'type': 3};
    const unnumbered = {'content': 'Synthetic stem', 'type': 3};
    final handle = await ImportTaskCoordinator(taskManager: manager).dispatch(
      sourceDescription: 'sample.txt',
      mode: ImportParseMode.text,
      parse: (_) async => const ImportParseResult(
        questions: [numbered, unnumbered, numbered, unnumbered],
      ),
    );
    final task = await _waitForTask(manager, handle.taskId,
        (task) => task.status == TaskStatus.pendingReview);
    expect(task.parsedData!.map((row) => row['q_num']), ['1', null]);
  });

  test('completion callback selects a user single task and never a batch item',
      () async {
    var nextId = 0;
    var readyCount = 0;
    final allReady = Completer<void>();
    final singleReady = <String>[];
    const result = ImportParseResult(questions: <Map<String, dynamic>>[
      <String, dynamic>{
        'q_num': '1',
        'type': 0,
        'content': 'Synthetic question',
        'options': <String>['A', 'B'],
        'standard_answer': 'A',
        'explanation': '',
      },
    ]);
    final coordinator = ImportTaskCoordinator(
      taskManager: manager,
      readiness: Future<void>.value(),
      taskIdFactory: () => 'completion-${nextId++}',
      onReadyForReview: (_) {
        readyCount++;
        if (readyCount == 3) allReady.complete();
      },
      onSingleReadyForReview: (taskId) async {
        singleReady.add(taskId);
        // Auto-open declined, so every task keeps its notification.
        return false;
      },
    );
    final single = await coordinator.dispatch(
      sourceDescription: 'single.pdf',
      mode: ImportParseMode.ocr,
      allowAutoOpenReview: true,
      parse: (_) async => result,
    );
    await coordinator.dispatchIndependentBatch(items: <ImportTaskBatchItem>[
      for (var i = 0; i < 2; i++)
        ImportTaskBatchItem(
          sourceDescription: 'batch-$i.pdf',
          mode: ImportParseMode.ocr,
          parse: (_) async => result,
        ),
    ]);
    await allReady.future;
    expect(singleReady, <String>[single.taskId]);
  });

  test('a successful auto-open suppresses the transfer center notification',
      () async {
    var nextId = 0;
    final singleReady = <String>[];
    final notified = <String>[];
    final opened = Completer<void>();
    const result = ImportParseResult(questions: <Map<String, dynamic>>[
      <String, dynamic>{
        'q_num': '1',
        'type': 0,
        'content': 'Synthetic question',
        'options': <String>['A', 'B'],
        'standard_answer': 'A',
        'explanation': '',
      },
    ]);
    final coordinator = ImportTaskCoordinator(
      taskManager: manager,
      readiness: Future<void>.value(),
      taskIdFactory: () => 'auto-open-${nextId++}',
      onReadyForReview: notified.add,
      onSingleReadyForReview: (taskId) async {
        singleReady.add(taskId);
        if (!opened.isCompleted) opened.complete();
        return true;
      },
    );
    final single = await coordinator.dispatch(
      sourceDescription: 'single.pdf',
      mode: ImportParseMode.ocr,
      allowAutoOpenReview: true,
      parse: (_) async => result,
    );
    await _waitForTask(
      manager,
      single.taskId,
      (task) => task.status == TaskStatus.pendingReview,
    );
    await opened.future;
    // The notification step runs right after the auto-open callback returns.
    await Future<void>.delayed(const Duration(milliseconds: 20));

    expect(singleReady, <String>[single.taskId]);
    expect(notified, isEmpty);
  });

  test('a failed auto-open still sends the transfer center notification',
      () async {
    var nextId = 0;
    final singleReady = <String>[];
    final notified = <String>[];
    const result = ImportParseResult(questions: <Map<String, dynamic>>[
      <String, dynamic>{
        'q_num': '1',
        'type': 0,
        'content': 'Synthetic question',
        'options': <String>['A', 'B'],
        'standard_answer': 'A',
        'explanation': '',
      },
    ]);
    final coordinator = ImportTaskCoordinator(
      taskManager: manager,
      readiness: Future<void>.value(),
      taskIdFactory: () => 'auto-open-failed-${nextId++}',
      onReadyForReview: notified.add,
      onSingleReadyForReview: (taskId) async {
        singleReady.add(taskId);
        throw StateError('synthetic auto-open failure');
      },
    );
    final single = await coordinator.dispatch(
      sourceDescription: 'single.pdf',
      mode: ImportParseMode.ocr,
      allowAutoOpenReview: true,
      parse: (_) async => result,
    );
    // Throws if the task never reaches review admission, so reaching the
    // assertions below already proves the task survived the failed auto-open.
    await _waitForTask(
      manager,
      single.taskId,
      (task) => task.status == TaskStatus.pendingReview,
    );
    await Future<void>.delayed(const Duration(milliseconds: 20));

    expect(singleReady, <String>[single.taskId]);
    expect(notified, <String>['single.pdf']);
  });

  test(
      'document import provenance survives parse-completion diagnostics replacement',
      () async {
    // Regression guard for the metadata whitelist. The marker is written when
    // the task is created, but TaskManager replaces diagnostics when the parse
    // completes; if the marker is not in the preserved-metadata whitelist it is
    // silently dropped and Review stops recognising a document import.
    final coordinator = ImportTaskCoordinator(
      taskManager: manager,
      readiness: Future<void>.value(),
      taskIdFactory: () => 'task-document-entry',
      traceIdFactory: () => 'trace-document-entry',
    );

    final handle = await coordinator.dispatch(
      sourceDescription: 'fixture.pdf',
      mode: ImportParseMode.ocr,
      explanationRetentionMode: newDocumentImportExplanationRetentionMode,
      documentImportEntry: true,
      parse: (taskId) => Future<ImportParseResult>.value(
        ImportParseResult(
          questions: const <Map<String, dynamic>>[
            <String, dynamic>{
              'q_num': '1',
              'type': 0,
              'content': 'Synthetic question',
              'options': <String>['A', 'B'],
              'standard_answer': 'A',
              'explanation': 'Synthetic explanation',
            },
          ],
          explanationRetentionMode: newDocumentImportExplanationRetentionMode,
        ),
      ),
    );
    final task = await _waitForTask(
      manager,
      handle.taskId,
      (candidate) => candidate.status == TaskStatus.pendingReview,
    );
    final restored = ImportTask.fromMap(task.toMap());

    expect(
      task.diagnostics?[documentImportEntryMarkerKey],
      documentImportEntryMarkerValue,
      reason: 'the marker must survive parse completion',
    );
    expect(
      restored.diagnostics?[documentImportEntryMarkerKey],
      documentImportEntryMarkerValue,
      reason: 'the marker must survive a durable round trip',
    );
    expect(isDocumentImportEntryDiagnostics(task.diagnostics), isTrue);
  });

  test('typed document RD0 settles before review notification, with fallback',
      () async {
    for (final failMaterialization in <bool>[false, true]) {
      final notified = Completer<void>();
      final localManager = TaskManager.forTesting(
        saveTask: (_) async {},
        saveReviewDraftCas: ({
          required taskId,
          required expectedAttempt,
          required expectedRevision,
          required questions,
          required explanationRetentionMode,
        }) async {
          expect(expectedRevision, 0);
          if (failMaterialization) {
            throw StateError('synthetic persistence failure');
          }
          return const ReviewDraftCasResult(
            ReviewDraftCasStatus.saved,
            durableRevision: 1,
          );
        },
      );
      final coordinator = ImportTaskCoordinator(
        taskManager: localManager,
        readiness: localManager.ready,
        taskIdFactory: () => failMaterialization
            ? 'rd0-coordinator-fallback'
            : 'rd0-coordinator-success',
        traceIdFactory: () => 'rd0-coordinator-trace',
        onReadyForReview: (_) {
          final task = localManager.tasks.single;
          expect(task.status, TaskStatus.pendingReview);
          expect(task.parsedData, hasLength(1));
          expect(
            localManager.reviewDraftRevision(task.id),
            failMaterialization ? 0 : 1,
          );
          notified.complete();
        },
      );
      final handle = await coordinator.dispatch(
        sourceDescription: 'synthetic.pdf',
        mode: ImportParseMode.ocr,
        documentImportEntry: true,
        parse: (_) async => ImportParseResult.withStorageMetadata(
          questions: const <Map<String, dynamic>>[
            <String, dynamic>{
              'q_num': 1,
              'type': 0,
              'content': 'Synthetic question',
              'options': <String>['A'],
              'standard_answer': 'A',
            },
          ],
          storageRoute: ImportStorageRoute.typedV2,
          storageReason: 'typed_candidate_ready',
        ),
      );
      await notified.future;
      expect(localManager.tasks.single.id, handle.taskId);
      expect(localManager.tasks.single.errorMsg, isNull);
    }
  });

  test('frozen document target survives RD0 and a durable task round trip',
      () async {
    final notified = Completer<void>();
    final localManager = TaskManager.forTesting(
      saveTask: (_) async {},
      saveReviewDraftCas: ({
        required taskId,
        required expectedAttempt,
        required expectedRevision,
        required questions,
        required explanationRetentionMode,
      }) async {
        expect(expectedRevision, 0);
        return const ReviewDraftCasResult(ReviewDraftCasStatus.saved,
            durableRevision: 1);
      },
    );
    final coordinator = ImportTaskCoordinator(
      taskManager: localManager,
      readiness: localManager.ready,
      onReadyForReview: (_) => notified.complete(),
    );
    final handle = await coordinator.dispatch(
      sourceDescription: 'synthetic.pdf',
      mode: ImportParseMode.ocr,
      documentImportEntry: true,
      bankName: '考研数学一',
      folderName: '数学',
      targetKind: ImportTargetKind.existing,
      parse: (_) async => ImportParseResult.withStorageMetadata(
        questions: const [
          {'type': 3, 'content': 'Synthetic question', 'standard_answer': 'A'}
        ],
        storageRoute: ImportStorageRoute.typedV2,
        storageReason: 'typed_candidate_ready',
      ),
    );
    await notified.future;
    final task = localManager.tasks.single;
    expect(task.id, handle.taskId);
    expect(localManager.reviewDraftRevision(task.id), 1);
    expect(task.bankName, '考研数学一');
    expect(task.folderName, '数学');
    final reloaded = ImportTask.fromMap(task.toMap());
    expect((reloaded.bankName, reloaded.folderName), ('考研数学一', '数学'));
    expect(reloaded.diagnostics?[importTargetKindMarkerKey], 'existing');
  });

  test('batch snapshots one target into every task before parsing', () async {
    final parsing = Completer<ImportParseResult>();
    final coordinator = ImportTaskCoordinator(
      taskManager: manager,
      readiness: Future<void>.value(),
    );
    final batch = await coordinator.dispatchIndependentBatch(items: [
      for (final year in [2019, 2020, 2021])
        ImportTaskBatchItem(
          sourceDescription: '$year.pdf',
          mode: ImportParseMode.text,
          documentImportEntry: true,
          bankName: '考研数学一',
          folderName: '数学',
          targetKind: ImportTargetKind.existing,
          parse: (_) => parsing.future,
        ),
    ]);
    expect(batch.tasks, hasLength(3));
    expect(
        manager.tasks.map((task) => (task.bankName, task.folderName)).toSet(),
        {('考研数学一', '数学')});
    parsing.complete(const ImportParseResult(questions: [
      {'type': 3, 'content': 'Synthetic question', 'standard_answer': 'A'}
    ]));
    for (final handle in batch.tasks) {
      await _waitForTask(manager, handle.taskId,
          (task) => task.status == TaskStatus.pendingReview);
    }
  });

  test('a photo capture dispatch carries no document import provenance',
      () async {
    final coordinator = ImportTaskCoordinator(
      taskManager: manager,
      readiness: Future<void>.value(),
      taskIdFactory: () => 'task-photo-entry',
      traceIdFactory: () => 'trace-photo-entry',
    );

    final handle = await coordinator.dispatch(
      sourceDescription: '图片识别',
      mode: ImportParseMode.ocr,
      explanationRetentionMode: ExplanationRetentionMode.subjectiveOnly,
      parse: (taskId) => Future<ImportParseResult>.value(
        ImportParseResult(
          questions: const <Map<String, dynamic>>[
            <String, dynamic>{
              'q_num': '1',
              'type': 0,
              'content': 'Synthetic question',
              'options': <String>['A', 'B'],
              'standard_answer': 'A',
            },
          ],
          explanationRetentionMode: ExplanationRetentionMode.subjectiveOnly,
        ),
      ),
    );
    final task = await _waitForTask(
      manager,
      handle.taskId,
      (candidate) => candidate.status == TaskStatus.pendingReview,
    );

    // Photo capture records retention diagnostics but is not a document
    // import, so Review must keep its retention controls.
    expect(
      task.diagnostics?[TaskManager.keyReviewExplanationRetentionMode],
      ExplanationRetentionMode.subjectiveOnly.name,
    );
    expect(
        task.diagnostics?.containsKey(documentImportEntryMarkerKey), isFalse);
    expect(isDocumentImportEntryDiagnostics(task.diagnostics), isFalse);
  });

  test('a retried document import keeps its entry provenance', () async {
    // Regression guard for the retry path. `restartAttempt` rebuilds the
    // attempt diagnostics from scratch, so the marker has to be copied back
    // explicitly: dropping it demotes a retried document import to a
    // compatibility task and Review offers the retention controls this entry
    // deliberately removed.
    var traceIndex = 0;
    var attemptIndex = 0;
    final coordinator = ImportTaskCoordinator(
      taskManager: manager,
      readiness: Future<void>.value(),
      parser: (request) async => const ImportParseResult(
        questions: <Map<String, dynamic>>[
          <String, dynamic>{
            'q_num': '1',
            'type': 0,
            'content': 'Synthetic question',
            'options': <String>['A', 'B'],
            'standard_answer': 'A',
          },
        ],
        explanationRetentionMode: newDocumentImportExplanationRetentionMode,
      ),
      taskIdFactory: () => 'retry-document-entry',
      traceIdFactory: () => 'retry-document-trace-${traceIndex++}',
      attemptTokenFactory: () => 'retry-document-attempt-${attemptIndex++}',
    );

    // An empty parse is the production failure shape that leaves the task
    // retryable from the task center.
    final failedHandle = await coordinator.dispatch(
      sourceDescription: 'fixture.pdf',
      mode: ImportParseMode.ocr,
      explanationRetentionMode: newDocumentImportExplanationRetentionMode,
      documentImportEntry: true,
      parse: (_) async => const ImportParseResult(
        questions: <Map<String, dynamic>>[],
      ),
    );
    final failed = await _waitForTask(
      manager,
      failedHandle.taskId,
      (task) => task.attemptState == ImportAttemptState.failed,
    );
    expect(
      failed.diagnostics?[documentImportEntryMarkerKey],
      documentImportEntryMarkerValue,
      reason: 'the failed attempt is still a document import',
    );

    final retryHandle = await coordinator.retryOcrRequest(
      taskId: failedHandle.taskId,
      filePaths: const <String>['fixture.pdf'],
      fileNames: const <String>['fixture.pdf'],
    );
    final retried = await _waitForTask(
      manager,
      failedHandle.taskId,
      (task) => task.status == TaskStatus.pendingReview,
    );

    expect(retryHandle.attemptNumber, 2);
    expect(
      retried.diagnostics?[documentImportEntryMarkerKey],
      documentImportEntryMarkerValue,
      reason: 'the retry must not demote a document import',
    );
    expect(isDocumentImportEntryDiagnostics(retried.diagnostics), isTrue);
  });

  test('a retried photo capture never gains document entry provenance',
      () async {
    var traceIndex = 0;
    var attemptIndex = 0;
    final coordinator = ImportTaskCoordinator(
      taskManager: manager,
      readiness: Future<void>.value(),
      parser: (request) async => const ImportParseResult(
        questions: <Map<String, dynamic>>[
          <String, dynamic>{
            'q_num': '1',
            'type': 0,
            'content': 'Synthetic photo question',
            'options': <String>['A', 'B'],
            'standard_answer': 'A',
          },
        ],
        explanationRetentionMode: ExplanationRetentionMode.subjectiveOnly,
      ),
      taskIdFactory: () => 'retry-photo-entry',
      traceIdFactory: () => 'retry-photo-trace-${traceIndex++}',
      attemptTokenFactory: () => 'retry-photo-attempt-${attemptIndex++}',
    );

    final failedHandle = await coordinator.dispatch(
      sourceDescription: '图片识别',
      mode: ImportParseMode.ocr,
      explanationRetentionMode: ExplanationRetentionMode.subjectiveOnly,
      parse: (_) async => const ImportParseResult(
        questions: <Map<String, dynamic>>[],
      ),
    );
    await _waitForTask(
      manager,
      failedHandle.taskId,
      (task) => task.attemptState == ImportAttemptState.failed,
    );

    await coordinator.retryOcrRequest(
      taskId: failedHandle.taskId,
      filePaths: const <String>['fixture.png'],
      fileNames: const <String>['fixture.png'],
    );
    final retried = await _waitForTask(
      manager,
      failedHandle.taskId,
      (task) => task.status == TaskStatus.pendingReview,
    );

    // Photo capture records its own retention policy but is not a document
    // import, so the retry must not invent provenance and Review keeps the
    // controls that can rewrite that policy.
    expect(
      retried.diagnostics?.containsKey(documentImportEntryMarkerKey),
      isFalse,
      reason: 'a retry must not invent document entry provenance',
    );
    expect(isDocumentImportEntryDiagnostics(retried.diagnostics), isFalse);
    expect(
      retried.diagnostics?[TaskManager.keyReviewExplanationRetentionMode],
      ExplanationRetentionMode.subjectiveOnly.name,
    );
  });

  test('persists and restores the request explanation retention mode',
      () async {
    final coordinator = ImportTaskCoordinator(
      taskManager: manager,
      readiness: Future<void>.value(),
      parser: (request) async {
        expect(
          request.explanationRetentionMode,
          ExplanationRetentionMode.allQuestionTypes,
        );
        return ImportParseResult(
          questions: const <Map<String, dynamic>>[
            <String, dynamic>{
              'q_num': '1',
              'type': 0,
              'content': 'Synthetic question',
              'options': <String>['A', 'B'],
              'standard_answer': 'A',
              'explanation': 'Synthetic explanation',
            },
          ],
          explanationRetentionMode: request.explanationRetentionMode,
        );
      },
      taskIdFactory: () => 'task-retention',
      traceIdFactory: () => 'trace-retention',
    );

    final handle = await coordinator.dispatchRequest(
      sourceDescription: 'fixture.pdf',
      filePaths: const <String>['fixture.pdf'],
      fileNames: const <String>['fixture.pdf'],
      mode: ImportParseMode.ocr,
      maxConcurrency: 1,
      explanationRetentionMode: ExplanationRetentionMode.allQuestionTypes,
    );
    final task = await _waitForTask(
      manager,
      handle.taskId,
      (candidate) => candidate.status == TaskStatus.pendingReview,
    );
    final restored = ImportTask.fromMap(task.toMap());

    expect(
      task.explanationRetentionMode,
      ExplanationRetentionMode.allQuestionTypes,
    );
    expect(
      task.parseExplanationRetentionMode,
      ExplanationRetentionMode.allQuestionTypes,
    );
    expect(
      task.reviewExplanationRetentionMode,
      ExplanationRetentionMode.allQuestionTypes,
    );
    expect(
      task.diagnostics?[TaskManager.keyParseExplanationRetentionMode],
      ExplanationRetentionMode.allQuestionTypes.name,
    );
    expect(
      task.diagnostics?[TaskManager.keyReviewExplanationRetentionMode],
      ExplanationRetentionMode.allQuestionTypes.name,
    );
    expect(
      task.diagnostics?[TaskManager.keyExplanationRetentionMode],
      ExplanationRetentionMode.allQuestionTypes.name,
    );
    expect(
      restored.explanationRetentionMode,
      ExplanationRetentionMode.allQuestionTypes,
    );
  });

  test(
      'independent OCR batch creates all tasks first and starts parses concurrently',
      () async {
    var taskIndex = 0;
    var traceIndex = 0;
    var activeParses = 0;
    var maxActiveParses = 0;
    var allTasksVisibleAtFirstStart = false;
    final starts = <int>[];
    final allStarted = Completer<void>();
    final releaseFirst = Completer<void>();
    final coordinator = ImportTaskCoordinator(
      taskManager: manager,
      readiness: Future<void>.value(),
      taskIdFactory: () => 'batch-task-${taskIndex++}',
      traceIdFactory: () => 'batch-trace-${traceIndex++}',
      batchIdFactory: () => 'batch-fixture',
      ocrMaxConcurrencyResolver: () async => 4,
    );

    Future<ImportParseResult> parseItem(int index, String taskId) async {
      starts.add(index);
      if (starts.length == 4) {
        allStarted.complete();
      }
      activeParses++;
      maxActiveParses =
          activeParses > maxActiveParses ? activeParses : maxActiveParses;
      if (index == 0) {
        allTasksVisibleAtFirstStart = manager.tasks.length == 4;
      }
      try {
        if (index == 0) {
          await releaseFirst.future;
        }
        if (index == 1) {
          throw StateError('synthetic batch failure');
        }
        return ImportParseResult(
          questions: <Map<String, dynamic>>[
            <String, dynamic>{
              'q_num': '${index + 1}',
              'type': 0,
              'content': 'Synthetic question ${index + 1}',
              'options': const <String>['A', 'B'],
              'standard_answer': 'A',
              'explanation': '',
            },
          ],
        );
      } finally {
        activeParses--;
      }
    }

    final batch = await coordinator.dispatchIndependentBatch(
      items: List<ImportTaskBatchItem>.generate(
        4,
        (index) => ImportTaskBatchItem(
          sourceDescription: index < 2 ? 'same.pdf' : 'file-$index.pdf',
          mode: ImportParseMode.ocr,
          parse: (taskId) => parseItem(index, taskId),
        ),
      ),
    );

    expect(batch.batchId, 'batch-fixture');
    expect(batch.tasks.map((handle) => handle.taskId), <String>[
      'batch-task-0',
      'batch-task-1',
      'batch-task-2',
      'batch-task-3',
    ]);
    expect(manager.tasks.map((task) => task.id), <String>[
      'batch-task-0',
      'batch-task-1',
      'batch-task-2',
      'batch-task-3',
    ]);
    expect(
      manager.tasks.map((task) => task.selectionIndex),
      <int?>[0, 1, 2, 3],
    );
    expect(
      manager.tasks.map((task) => task.batchId).toSet(),
      <String?>{'batch-fixture'},
    );
    expect(
      batch.tasks.map((handle) => handle.traceId).toSet(),
      hasLength(4),
    );

    await allStarted.future;
    releaseFirst.complete();
    for (final handle in batch.tasks) {
      await _waitForTask(
        manager,
        handle.taskId,
        (task) => task.status != TaskStatus.processing,
      );
    }

    expect(allTasksVisibleAtFirstStart, isTrue);
    expect(starts, <int>[0, 1, 2, 3]);
    expect(maxActiveParses, greaterThan(1));
    expect(
      manager.tasks.map((task) => task.status),
      <TaskStatus>[
        TaskStatus.pendingReview,
        TaskStatus.error,
        TaskStatus.pendingReview,
        TaskStatus.pendingReview,
      ],
    );
    expect(
      manager.tasks.map((task) => task.selectionIndex),
      <int?>[0, 1, 2, 3],
    );
    expect(
      manager.tasks.map((task) => task.batchId).toSet(),
      <String?>{'batch-fixture'},
    );
  });

  for (final budget in <int>[1, 3, 10]) {
    test('an independent OCR batch keeps at most $budget parses in flight',
        () async {
      var taskIndex = 0;
      var traceIndex = 0;
      var activeParses = 0;
      var peakParses = 0;
      final starts = <int>[];
      final release = Completer<void>();
      final coordinator = ImportTaskCoordinator(
        taskManager: manager,
        readiness: Future<void>.value(),
        taskIdFactory: () => 'bounded-task-${taskIndex++}',
        traceIdFactory: () => 'bounded-trace-${traceIndex++}',
        batchIdFactory: () => 'bounded-batch',
        ocrMaxConcurrencyResolver: () async => budget,
      );

      Future<ImportParseResult> parseItem(int index) async {
        starts.add(index);
        activeParses++;
        peakParses = activeParses > peakParses ? activeParses : peakParses;
        try {
          await release.future;
          return ImportParseResult(
            questions: <Map<String, dynamic>>[
              <String, dynamic>{
                'q_num': '${index + 1}',
                'type': 0,
                'content': 'Synthetic question ${index + 1}',
                'options': const <String>['A', 'B'],
                'standard_answer': 'A',
                'explanation': '',
              },
            ],
          );
        } finally {
          activeParses--;
        }
      }

      // Six independent PDF tasks, one ImportTask each: exactly the document
      // import shape the OCR task concurrency budget bounds.
      final batch = await coordinator.dispatchIndependentBatch(
        items: List<ImportTaskBatchItem>.generate(
          6,
          (index) => ImportTaskBatchItem(
            sourceDescription: 'doc$index.pdf',
            mode: ImportParseMode.ocr,
            parse: (_) => parseItem(index),
          ),
        ),
      );

      final expectedInFlight = budget < 6 ? budget : 6;
      for (var attempt = 0;
          attempt < 100 && starts.length < expectedInFlight;
          attempt++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }

      expect(
        starts,
        List<int>.generate(expectedInFlight, (index) => index),
        reason: 'tasks must enter the parser in batch order',
      );
      expect(peakParses, expectedInFlight);
      expect(
        manager.tasks.map((task) => task.status),
        List<TaskStatus>.filled(6, TaskStatus.processing),
        reason: 'every task is visible before the batch drains',
      );

      release.complete();
      for (final handle in batch.tasks) {
        await _waitForTask(
          manager,
          handle.taskId,
          (task) => task.status == TaskStatus.pendingReview,
        );
      }

      expect(starts, List<int>.generate(6, (index) => index));
      expect(peakParses, expectedInFlight);
      expect(manager.tasks, hasLength(6));
    });
  }

  test('two OCR batches share one provider slot at budget one', () async {
    var nextTask = 0;
    var nextTrace = 0;
    var parserEntries = 0;
    var providerEntries = 0;
    var activeProvider = 0;
    var peakProvider = 0;
    final bothParsersEntered = Completer<void>();
    final releaseProvider = Completer<void>();
    final scheduler = OcrRequestScheduler(maxConcurrentRequests: 1);
    final coordinator = ImportTaskCoordinator(
      taskManager: manager,
      readiness: Future<void>.value(),
      requestScheduler: scheduler,
      taskIdFactory: () => 'cross-batch-task-${nextTask++}',
      traceIdFactory: () => 'cross-batch-trace-${nextTrace++}',
      batchIdFactory: () => 'cross-batch',
      ocrMaxConcurrencyResolver: () async => 1,
    );

    Future<ImportParseResult> parse(String taskId) async {
      parserEntries++;
      if (parserEntries == 2) bothParsersEntered.complete();
      return scheduler.run(
        taskId: taskId,
        attemptToken: ImportAttemptContext.current?.attemptToken,
        operation: () async {
          providerEntries++;
          activeProvider++;
          peakProvider =
              activeProvider > peakProvider ? activeProvider : peakProvider;
          try {
            await releaseProvider.future;
            return ImportParseResult(questions: <Map<String, dynamic>>[
              <String, dynamic>{
                'q_num': '1',
                'type': 0,
                'content': 'Synthetic question',
                'options': const <String>['A', 'B'],
                'standard_answer': 'A',
                'explanation': '',
              },
            ]);
          } finally {
            activeProvider--;
          }
        },
      );
    }

    Future<ImportTaskBatchHandle> startBatch() =>
        coordinator.dispatchIndependentBatch(
          items: List<ImportTaskBatchItem>.generate(
            2,
            (index) => ImportTaskBatchItem(
              sourceDescription: 'synthetic-$index.pdf',
              mode: ImportParseMode.ocr,
              parse: parse,
            ),
          ),
        );

    final first = await startBatch();
    final second = await startBatch();
    await bothParsersEntered.future;
    expect(first.batchId, isNot(second.batchId));
    expect(providerEntries, 1);
    expect(peakProvider, 1);

    releaseProvider.complete();
    for (final handle in <ImportTaskHandle>[...first.tasks, ...second.tasks]) {
      await _waitForTask(
        manager,
        handle.taskId,
        (task) => task.status == TaskStatus.pendingReview,
      );
    }
    expect(providerEntries, 4);
    expect(peakProvider, 1);
  });

  test('a queued OCR task can be cancelled before it ever reaches the parser',
      () async {
    var taskIndex = 0;
    var traceIndex = 0;
    var attemptIndex = 0;
    final starts = <int>[];
    final firstStarted = Completer<void>();
    final releaseFirst = Completer<void>();
    final coordinator = ImportTaskCoordinator(
      taskManager: manager,
      readiness: Future<void>.value(),
      taskIdFactory: () => 'queued-task-${taskIndex++}',
      traceIdFactory: () => 'queued-trace-${traceIndex++}',
      attemptTokenFactory: () => 'queued-attempt-${attemptIndex++}',
      batchIdFactory: () => 'queued-batch',
      ocrMaxConcurrencyResolver: () async => 1,
    );

    Future<ImportParseResult> parseItem(int index) async {
      starts.add(index);
      if (index == 0) {
        firstStarted.complete();
        await releaseFirst.future;
      }
      return ImportParseResult(
        questions: <Map<String, dynamic>>[
          <String, dynamic>{
            'q_num': '${index + 1}',
            'type': 0,
            'content': 'Synthetic question ${index + 1}',
            'options': const <String>['A', 'B'],
            'standard_answer': 'A',
            'explanation': '',
          },
        ],
      );
    }

    final batch = await coordinator.dispatchIndependentBatch(
      items: List<ImportTaskBatchItem>.generate(
        3,
        (index) => ImportTaskBatchItem(
          sourceDescription: 'doc$index.pdf',
          mode: ImportParseMode.ocr,
          parse: (_) => parseItem(index),
        ),
      ),
    );

    await firstStarted.future;
    expect(starts, <int>[0]);

    expect(
      await coordinator.cancelOcrTask(batch.tasks[1].taskId),
      ImportAttemptWriteStatus.applied,
    );

    releaseFirst.complete();
    for (final handle in batch.tasks) {
      await _waitForTask(
        manager,
        handle.taskId,
        (task) => task.status != TaskStatus.processing,
      );
    }

    expect(
      starts,
      <int>[0, 2],
      reason: 'a task cancelled while queued must never call the parser',
    );
    expect(
      manager.tasks.map((task) => task.attemptState),
      <ImportAttemptState>[
        ImportAttemptState.readyForReview,
        ImportAttemptState.cancelled,
        ImportAttemptState.readyForReview,
      ],
    );
  });

  test('stale cancelled attempt callback cannot overwrite a successful retry',
      () async {
    var traceIndex = 0;
    var attemptIndex = 0;
    final firstStarted = Completer<void>();
    final releaseFirst = Completer<void>();
    final coordinator = ImportTaskCoordinator(
      taskManager: manager,
      readiness: Future<void>.value(),
      taskIdFactory: () => 'retry-same-task',
      traceIdFactory: () => 'retry-trace-${traceIndex++}',
      attemptTokenFactory: () => 'retry-attempt-${attemptIndex++}',
    );

    final firstHandle = await coordinator.dispatch(
      sourceDescription: 'same.pdf',
      mode: ImportParseMode.ocr,
      parse: (_) async {
        firstStarted.complete();
        await releaseFirst.future;
        return const ImportParseResult(
          questions: <Map<String, dynamic>>[
            <String, dynamic>{
              'q_num': '1',
              'content': 'Synthetic first attempt',
              'standard_answer': 'A',
            },
          ],
        );
      },
    );
    await firstStarted.future;
    expect(
      await coordinator.cancelOcrTask(firstHandle.taskId),
      ImportAttemptWriteStatus.applied,
    );
    releaseFirst.complete();
    await _waitForTask(
      manager,
      firstHandle.taskId,
      (task) => task.attemptState == ImportAttemptState.cancelled,
    );

    final secondHandle = await coordinator.retryOcrTask(
      taskId: firstHandle.taskId,
      sourceDescription: 'same.pdf',
      parse: (_) async => const ImportParseResult(
        questions: <Map<String, dynamic>>[
          <String, dynamic>{
            'q_num': '2',
            'content': 'Synthetic second attempt',
            'standard_answer': 'B',
          },
        ],
      ),
    );
    final retried = await _waitForTask(
      manager,
      firstHandle.taskId,
      (task) => task.status == TaskStatus.pendingReview,
    );

    expect(secondHandle.taskId, firstHandle.taskId);
    expect(secondHandle.attemptNumber, 2);
    expect(secondHandle.traceId, isNot(firstHandle.traceId));
    expect(secondHandle.attemptToken, isNot(firstHandle.attemptToken));
    expect(retried.attemptState, ImportAttemptState.readyForReview);
    expect(retried.parsedData?.single['q_num'], '2');

    expect(
      await manager.requireAttemptReview(
        firstHandle.attempt,
        'stale old result',
        const <Map<String, dynamic>>[
          <String, dynamic>{'q_num': '1'},
        ],
        '',
        '',
      ),
      ImportAttemptWriteStatus.stale,
    );

    final afterOldReturn = manager.tasks.single;
    expect(afterOldReturn.attemptNumber, 2);
    expect(afterOldReturn.traceId, secondHandle.traceId);
    expect(afterOldReturn.attemptToken, secondHandle.attemptToken);
    expect(afterOldReturn.status, TaskStatus.pendingReview);
    expect(afterOldReturn.parsedData?.single['q_num'], '2');
  });

  test('queued cancellation persistence failure has no scheduler side effect',
      () async {
    const attempt = ImportAttemptRef(
      taskId: 'coordinator-queued-cancel-failure',
      attemptNumber: 1,
      attemptToken: 'coordinator-queued-token',
      traceId: 'coordinator-queued-trace',
    );
    final taskManager = TaskManager.forTesting(
      saveTask: (_) async {
        throw StateError('synthetic cancellation persistence failure');
      },
    );
    addTearDown(taskManager.dispose);
    taskManager.tasks.add(
      ImportTask(
        id: attempt.taskId,
        title: 'Synthetic queued cancellation',
        status: TaskStatus.processing,
        diagnostics: <String, dynamic>{
          TaskManager.keyParseMode: ImportParseMode.ocr.name,
          TaskManager.keyTraceId: attempt.traceId,
          TaskManager.keyAttemptNumber: attempt.attemptNumber,
          TaskManager.keyAttemptToken: attempt.attemptToken,
          TaskManager.keyAttemptState: ImportAttemptState.queued.name,
        },
      ),
    );
    final scheduler = _RecordingOcrRequestScheduler();
    final coordinator = ImportTaskCoordinator(
      taskManager: taskManager,
      readiness: taskManager.ready,
      requestScheduler: scheduler,
    );

    expect(
      await coordinator.cancelOcrTask(attempt.taskId),
      ImportAttemptWriteStatus.persistenceFailed,
    );
    final current = taskManager.tasks.single;
    expect(scheduler.cancellations, isEmpty);
    expect(current.attemptState, ImportAttemptState.queued);
    expect(current.attemptNumber, attempt.attemptNumber);
    expect(current.attemptToken, attempt.attemptToken);
    expect(current.traceId, attempt.traceId);
  });

  test('running cancellation persistence failure has no scheduler side effect',
      () async {
    const attempt = ImportAttemptRef(
      taskId: 'coordinator-running-cancel-failure',
      attemptNumber: 1,
      attemptToken: 'coordinator-running-token',
      traceId: 'coordinator-running-trace',
    );
    final taskManager = TaskManager.forTesting(
      saveTask: (_) async {
        throw StateError('synthetic cancellation persistence failure');
      },
    );
    addTearDown(taskManager.dispose);
    taskManager.tasks.add(
      ImportTask(
        id: attempt.taskId,
        title: 'Synthetic running cancellation',
        status: TaskStatus.processing,
        diagnostics: <String, dynamic>{
          TaskManager.keyParseMode: ImportParseMode.ocr.name,
          TaskManager.keyTraceId: attempt.traceId,
          TaskManager.keyAttemptNumber: attempt.attemptNumber,
          TaskManager.keyAttemptToken: attempt.attemptToken,
          TaskManager.keyAttemptState: ImportAttemptState.running.name,
        },
      ),
    );
    final scheduler = _RecordingOcrRequestScheduler();
    final coordinator = ImportTaskCoordinator(
      taskManager: taskManager,
      readiness: taskManager.ready,
      requestScheduler: scheduler,
    );

    expect(
      await coordinator.cancelOcrTask(attempt.taskId),
      ImportAttemptWriteStatus.persistenceFailed,
    );
    final current = taskManager.tasks.single;
    expect(scheduler.cancellations, isEmpty);
    expect(current.attemptState, ImportAttemptState.running);
    expect(current.attemptNumber, attempt.attemptNumber);
    expect(current.attemptToken, attempt.attemptToken);
    expect(current.traceId, attempt.traceId);
  });

  test('successful durable cancellation invokes the scheduler exactly once',
      () async {
    const attempt = ImportAttemptRef(
      taskId: 'coordinator-cancel-success',
      attemptNumber: 1,
      attemptToken: 'coordinator-success-token',
      traceId: 'coordinator-success-trace',
    );
    final taskManager = TaskManager.forTesting(
      saveTask: (_) async {},
    );
    addTearDown(taskManager.dispose);
    taskManager.tasks.add(
      ImportTask(
        id: attempt.taskId,
        title: 'Synthetic cancellation success',
        status: TaskStatus.processing,
        diagnostics: <String, dynamic>{
          TaskManager.keyParseMode: ImportParseMode.ocr.name,
          TaskManager.keyTraceId: attempt.traceId,
          TaskManager.keyAttemptNumber: attempt.attemptNumber,
          TaskManager.keyAttemptToken: attempt.attemptToken,
          TaskManager.keyAttemptState: ImportAttemptState.running.name,
        },
      ),
    );
    final scheduler = _RecordingOcrRequestScheduler(
      result: OcrRequestCancellation.running,
    );
    final coordinator = ImportTaskCoordinator(
      taskManager: taskManager,
      readiness: taskManager.ready,
      requestScheduler: scheduler,
    );

    expect(
      await coordinator.cancelOcrTask(attempt.taskId),
      ImportAttemptWriteStatus.applied,
    );
    expect(scheduler.cancellations, <(String, String)>[
      (attempt.taskId, attempt.attemptToken),
    ]);
    expect(
      taskManager.tasks.single.attemptState,
      ImportAttemptState.cancelRequested,
    );
  });

  test(
      'restart normalization failure can settle a missing scheduler request durably',
      () async {
    const attempt = ImportAttemptRef(
      taskId: 'coordinator-restart-cancel',
      attemptNumber: 1,
      attemptToken: 'coordinator-restart-token',
      traceId: 'coordinator-restart-trace',
    );
    var saveCalls = 0;
    final persisted = <Map<String, dynamic>>[];
    final taskManager = TaskManager.forTesting(
      loadTasks: () async => <Map<String, dynamic>>[
        ImportTask(
          id: attempt.taskId,
          title: 'Synthetic restart cancellation',
          status: TaskStatus.processing,
          diagnostics: <String, dynamic>{
            TaskManager.keyParseMode: ImportParseMode.ocr.name,
            TaskManager.keyTraceId: attempt.traceId,
            TaskManager.keyAttemptNumber: attempt.attemptNumber,
            TaskManager.keyAttemptToken: attempt.attemptToken,
            TaskManager.keyAttemptState: ImportAttemptState.running.name,
          },
        ).toMap(),
      ],
      saveTask: (taskMap) async {
        saveCalls++;
        if (saveCalls == 1) {
          throw StateError('synthetic restart normalization failure');
        }
        persisted.add(Map<String, dynamic>.from(taskMap));
      },
    );
    addTearDown(taskManager.dispose);
    await taskManager.ready;

    final retained = taskManager.tasks.single;
    expect(retained.status, TaskStatus.processing);
    expect(retained.attemptState, ImportAttemptState.running);
    expect(
      await taskManager.restartAttempt(
        ImportAttemptRef(
          taskId: attempt.taskId,
          attemptNumber: 2,
          attemptToken: 'coordinator-restart-next-token',
          traceId: 'coordinator-restart-next-trace',
        ),
        parseMode: ImportParseMode.ocr.name,
        explanationRetentionMode: ExplanationRetentionMode.subjectiveOnly,
      ),
      ImportAttemptWriteStatus.invalidState,
    );

    final scheduler = _RecordingOcrRequestScheduler();
    final coordinator = ImportTaskCoordinator(
      taskManager: taskManager,
      readiness: taskManager.ready,
      requestScheduler: scheduler,
    );

    expect(
      await coordinator.cancelOcrTask(attempt.taskId),
      ImportAttemptWriteStatus.applied,
    );
    expect(scheduler.cancellations, <(String, String)>[
      (attempt.taskId, attempt.attemptToken),
    ]);
    final cancelled = taskManager.tasks.single;
    expect(cancelled.status, TaskStatus.error);
    expect(cancelled.attemptState, ImportAttemptState.cancelled);
    expect(
      TaskCenterProjection.presentationFor(cancelled).canRetry,
      isTrue,
    );
    expect(ImportTask.fromMap(persisted.last).attemptState,
        ImportAttemptState.cancelled);
  });

  test(
      'scheduler notFound settlement failure remains cancelRequested and can retry settlement',
      () async {
    const attempt = ImportAttemptRef(
      taskId: 'coordinator-settlement-failure',
      attemptNumber: 1,
      attemptToken: 'coordinator-settlement-token',
      traceId: 'coordinator-settlement-trace',
    );
    var saveCalls = 0;
    final taskManager = TaskManager.forTesting(
      saveTask: (_) async {
        saveCalls++;
        if (saveCalls == 2) {
          throw StateError('synthetic cancellation settlement failure');
        }
      },
    );
    addTearDown(taskManager.dispose);
    taskManager.tasks.add(
      ImportTask(
        id: attempt.taskId,
        title: 'Synthetic settlement failure',
        status: TaskStatus.processing,
        diagnostics: <String, dynamic>{
          TaskManager.keyParseMode: ImportParseMode.ocr.name,
          TaskManager.keyTraceId: attempt.traceId,
          TaskManager.keyAttemptNumber: attempt.attemptNumber,
          TaskManager.keyAttemptToken: attempt.attemptToken,
          TaskManager.keyAttemptState: ImportAttemptState.running.name,
        },
      ),
    );
    final scheduler = _RecordingOcrRequestScheduler();
    final coordinator = ImportTaskCoordinator(
      taskManager: taskManager,
      readiness: taskManager.ready,
      requestScheduler: scheduler,
    );

    expect(
      await coordinator.cancelOcrTask(attempt.taskId),
      ImportAttemptWriteStatus.persistenceFailed,
    );
    final pending = taskManager.tasks.single;
    expect(pending.status, TaskStatus.processing);
    expect(pending.attemptState, ImportAttemptState.cancelRequested);
    expect(TaskCenterProjection.presentationFor(pending).canRetry, isFalse);
    expect(await taskManager.deleteTask(attempt.taskId),
        ImportTaskCleanupStatus.busy);

    expect(
      await coordinator.cancelOcrTask(attempt.taskId),
      ImportAttemptWriteStatus.applied,
    );
    expect(scheduler.cancellations, hasLength(2));
    final cancelled = taskManager.tasks.single;
    expect(cancelled.attemptState, ImportAttemptState.cancelled);
    expect(TaskCenterProjection.presentationFor(cancelled).canRetry, isTrue);
  });

  test('maintenance blocks OCR cancellation before durable task mutation',
      () async {
    final task = ImportTask(
      id: 'cancel-blocked-task',
      title: 'Synthetic OCR task',
      status: TaskStatus.processing,
      diagnostics: <String, dynamic>{
        TaskManager.keyParseMode: ImportParseMode.ocr.name,
        TaskManager.keyAttemptNumber: 1,
        TaskManager.keyAttemptToken: 'cancel-blocked-attempt',
        TaskManager.keyAttemptState: ImportAttemptState.running.name,
        TaskManager.keyTraceId: 'cancel-blocked-trace',
      },
    );
    manager.tasks.add(task);
    final coordinator = ImportTaskCoordinator(
      taskManager: manager,
      readiness: Future<void>.value(),
    );

    await BackupRestoreMutationGate.instance.enterQuiescence();
    await expectLater(
      coordinator.cancelOcrTask(task.id),
      throwsA(isA<BackupException>().having(
        (error) => error.failure,
        'failure',
        BackupFailure.restoreBlocked,
      )),
    );
    expect(task.status, TaskStatus.processing);
    expect(task.attemptState, ImportAttemptState.running);
    BackupRestoreMutationGate.instance.exitQuiescence();
  });

  test('retry request rebuilds OCR parsing from newly selected files',
      () async {
    const sensitiveSelectedPath = r'C:\synthetic-private\replacement.pdf';
    final capturedRequest = Completer<ImportParseRequest>();
    var traceIndex = 0;
    var attemptIndex = 0;
    manager.tasks.add(
      ImportTask(
        id: 'retry-request-task',
        title: 'Synthetic original task',
        status: TaskStatus.error,
        diagnostics: const <String, dynamic>{
          TaskManager.keyTraceId: 'retry-request-old-trace',
          TaskManager.keyParseMode: 'ocr',
          TaskManager.keyExplanationRetentionMode: 'allQuestionTypes',
          TaskManager.keyAttemptNumber: 1,
          TaskManager.keyAttemptToken: 'retry-request-old-attempt',
          TaskManager.keyAttemptState: 'failed',
        },
      ),
    );
    final coordinator = ImportTaskCoordinator(
      taskManager: manager,
      readiness: Future<void>.value(),
      parser: (request) async {
        capturedRequest.complete(request);
        return const ImportParseResult(
          questions: <Map<String, dynamic>>[
            <String, dynamic>{
              'q_num': '1',
              'content': 'Synthetic replacement question',
              'standard_answer': 'A',
            },
          ],
          explanationRetentionMode: ExplanationRetentionMode.allQuestionTypes,
        );
      },
      traceIdFactory: () => 'retry-request-trace-${traceIndex++}',
      attemptTokenFactory: () => 'retry-request-attempt-${attemptIndex++}',
    );

    final handle = await coordinator.retryOcrRequest(
      taskId: 'retry-request-task',
      filePaths: const <String>[sensitiveSelectedPath],
      fileNames: const <String>['replacement.pdf'],
    );
    final request = await capturedRequest.future;

    expect(handle.taskId, 'retry-request-task');
    expect(handle.attemptNumber, 2);
    expect(handle.traceId, isNot('retry-request-old-trace'));
    expect(handle.attemptToken, isNot('retry-request-old-attempt'));
    expect(request.taskId, 'retry-request-task');
    expect(request.mode, ImportParseMode.ocr);
    expect(request.filePaths, const <String>[sensitiveSelectedPath]);
    expect(request.fileNames, const <String>['replacement.pdf']);
    expect(request.maxConcurrency, 1);
    expect(
      request.explanationRetentionMode,
      ExplanationRetentionMode.allQuestionTypes,
    );
    expect(
      jsonEncode(manager.tasks.single.diagnostics),
      isNot(contains(sensitiveSelectedPath)),
    );
  });

  test('retry request rejects invalid selection before changing attempt',
      () async {
    manager.tasks.add(
      ImportTask(
        id: 'retry-invalid-selection',
        title: 'Synthetic invalid retry',
        status: TaskStatus.error,
        diagnostics: const <String, dynamic>{
          TaskManager.keyTraceId: 'retry-invalid-trace',
          TaskManager.keyParseMode: 'ocr',
          TaskManager.keyAttemptNumber: 1,
          TaskManager.keyAttemptToken: 'retry-invalid-attempt',
          TaskManager.keyAttemptState: 'failed',
        },
      ),
    );
    final coordinator = ImportTaskCoordinator(
      taskManager: manager,
      readiness: Future<void>.value(),
      parser: (_) async => fail('parser must not run'),
    );

    await expectLater(
      coordinator.retryOcrRequest(
        taskId: 'retry-invalid-selection',
        filePaths: const <String>['unsupported.txt'],
        fileNames: const <String>['unsupported.txt'],
      ),
      throwsA(isA<ImportTaskRetryRejectedException>()),
    );

    final task = manager.tasks.single;
    expect(task.attemptNumber, 1);
    expect(task.traceId, 'retry-invalid-trace');
    expect(task.attemptToken, 'retry-invalid-attempt');
    expect(task.attemptState, ImportAttemptState.failed);
  });

  test('retry request requires a parser before changing attempt', () async {
    manager.tasks.add(
      ImportTask(
        id: 'retry-missing-parser',
        title: 'Synthetic missing parser',
        status: TaskStatus.error,
        diagnostics: const <String, dynamic>{
          TaskManager.keyTraceId: 'retry-missing-parser-trace',
          TaskManager.keyParseMode: 'ocr',
          TaskManager.keyAttemptNumber: 1,
          TaskManager.keyAttemptToken: 'retry-missing-parser-attempt',
          TaskManager.keyAttemptState: 'failed',
        },
      ),
    );
    final coordinator = ImportTaskCoordinator(
      taskManager: manager,
      readiness: Future<void>.value(),
    );

    await expectLater(
      coordinator.retryOcrRequest(
        taskId: 'retry-missing-parser',
        filePaths: const <String>['replacement.pdf'],
        fileNames: const <String>['replacement.pdf'],
      ),
      throwsA(isA<ImportTaskCoordinatorDependencyException>()),
    );

    expect(manager.tasks.single.attemptNumber, 1);
    expect(manager.tasks.single.attemptState, ImportAttemptState.failed);
  });

  test('retry persistence failure does not start the parser', () async {
    final retryManager = TaskManager.forTesting(
      saveTask: (_) async =>
          throw StateError('synthetic retry persistence failure'),
    );
    retryManager.tasks.add(
      ImportTask(
        id: 'retry-persistence-failure',
        title: 'Synthetic retry persistence failure',
        status: TaskStatus.error,
        diagnostics: <String, dynamic>{
          TaskManager.keyTraceId: 'retry-old-trace',
          TaskManager.keyParseMode: ImportParseMode.ocr.name,
          TaskManager.keyAttemptNumber: 1,
          TaskManager.keyAttemptToken: 'retry-old-token',
          TaskManager.keyAttemptState: ImportAttemptState.failed.name,
        },
      ),
    );
    var parserCalls = 0;
    final coordinator = ImportTaskCoordinator(
      taskManager: retryManager,
      readiness: Future<void>.value(),
    );

    await expectLater(
      coordinator.retryOcrTask(
        taskId: 'retry-persistence-failure',
        sourceDescription: 'synthetic.pdf',
        parse: (_) async {
          parserCalls++;
          return const ImportParseResult(questions: <Map<String, dynamic>>[]);
        },
      ),
      throwsA(isA<ImportTaskRetryRejectedException>()),
    );

    expect(parserCalls, 0);
    final current = retryManager.tasks.single;
    expect(current.status, TaskStatus.error);
    expect(current.attemptState, ImportAttemptState.failed);
    expect(current.attemptNumber, 1);
    expect(current.attemptToken, 'retry-old-token');
    expect(current.traceId, 'retry-old-trace');
  });

  for (final mode in <ImportParseMode>[
    ImportParseMode.vision,
    ImportParseMode.text,
  ]) {
    test('independent ${mode.name} batch keeps the existing serial runner',
        () async {
      var taskIndex = 0;
      var traceIndex = 0;
      final firstStarted = Completer<void>();
      final secondStarted = Completer<void>();
      final releaseFirst = Completer<void>();
      final coordinator = ImportTaskCoordinator(
        taskManager: manager,
        readiness: Future<void>.value(),
        taskIdFactory: () => '${mode.name}-task-${taskIndex++}',
        traceIdFactory: () => '${mode.name}-trace-${traceIndex++}',
        batchIdFactory: () => '${mode.name}-batch',
      );

      Future<ImportParseResult> parseItem(int index) async {
        if (index == 0) {
          firstStarted.complete();
          await releaseFirst.future;
        } else if (index == 1) {
          secondStarted.complete();
        }
        return ImportParseResult(
          questions: <Map<String, dynamic>>[
            <String, dynamic>{
              'q_num': '${index + 1}',
              'type': 0,
              'content': 'Synthetic question ${index + 1}',
              'options': const <String>['A', 'B'],
              'standard_answer': 'A',
              'explanation': '',
            },
          ],
        );
      }

      final batch = await coordinator.dispatchIndependentBatch(
        items: List<ImportTaskBatchItem>.generate(
          3,
          (index) => ImportTaskBatchItem(
            sourceDescription: '${mode.name}-$index.pdf',
            mode: mode,
            parse: (_) => parseItem(index),
          ),
        ),
      );

      await firstStarted.future;
      expect(manager.tasks, hasLength(3));
      expect(secondStarted.isCompleted, isFalse);

      releaseFirst.complete();
      await secondStarted.future;
      for (final handle in batch.tasks) {
        await _waitForTask(
          manager,
          handle.taskId,
          (task) => task.status == TaskStatus.pendingReview,
        );
      }
    });
  }

  test('empty result persists only allowlisted failure diagnostics', () async {
    final coordinator = ImportTaskCoordinator(
      taskManager: manager,
      readiness: Future<void>.value(),
      parser: (request) async => ImportParseResult(
        questions: const [],
        warnings: <String>[_sensitiveFailureText],
        diagnostics: <String, dynamic>{'rawFailure': _sensitiveFailureText},
      ),
      taskIdFactory: () => 'task-empty',
      traceIdFactory: () => 'trace-empty',
    );

    final handle = await coordinator.dispatchRequest(
      sourceDescription: 'fixture.pdf',
      filePaths: const ['fixture.pdf'],
      fileNames: const ['fixture.pdf'],
      mode: ImportParseMode.ocr,
      maxConcurrency: 1,
    );
    final task = await _waitForTask(
      manager,
      handle.taskId,
      (task) => task.status == TaskStatus.error,
    );

    expect(task.parsedData, isNull);
    expect(task.traceId, 'trace-empty');
    expect(task.status, TaskStatus.error);
    expect(task.errorMsg, 'OCR 返回结果格式异常，请稍后重试');
    expect(task.warnings, isEmpty);
    expect(task.diagnostics?['failedStage'], 'import_parse');
    expect(task.diagnostics?['errorType'], 'ProviderResponseFormatFailure');
    expect(task.diagnostics?['status'], 'failed');
    final persisted = jsonEncode(task.toMap());
    for (final fragment in _sensitiveFragments) {
      expect(task.errorMsg, isNot(contains(fragment)));
      expect(jsonEncode(task.diagnostics), isNot(contains(fragment)));
      expect(persisted, isNot(contains(fragment)));
    }
  });

  for (final failure in <_EmptyOcrFailureCase>[
    const _EmptyOcrFailureCase(
      name: 'missing OCR configuration',
      status: 'failed_not_configured',
      expectedType: 'OcrNotConfiguredFailure',
      expectedMessage: '未配置可用的 OCR 引擎，请先完成 OCR 配置',
    ),
    const _EmptyOcrFailureCase(
      name: 'empty OCR blocks',
      status: 'failed_empty_ocr_blocks',
      expectedType: 'OcrEmptyBlocksFailure',
      expectedMessage: 'OCR 未识别到有效文字，请检查文档清晰度后重试',
    ),
    const _EmptyOcrFailureCase(
      name: 'no question regions',
      status: 'failed_no_question_regions',
      expectedType: 'OcrNoQuestionRegionsFailure',
      expectedMessage: 'OCR 已返回内容，但未识别到有效题目区域',
    ),
    const _EmptyOcrFailureCase(
      name: 'no assembled questions',
      status: 'failed_no_assembled_questions',
      expectedType: 'OcrNoAssembledQuestionsFailure',
      expectedMessage: 'OCR 已返回文字，但未能组装出有效题目',
    ),
    const _EmptyOcrFailureCase(
      name: 'provider authentication failure',
      status: 'failed_request',
      ocrErrorType: 'ZhipuOcrAuthenticationException',
      expectedType: 'ProviderRequestFailure',
      expectedMessage: 'OCR 服务请求失败，请检查网络或服务配置',
    ),
    const _EmptyOcrFailureCase(
      name: 'provider response format failure',
      status: 'failed_request',
      ocrErrorType: 'ZhipuOcrResponseFormatException',
      expectedType: 'ProviderResponseFormatFailure',
      expectedMessage: 'OCR 返回结果格式异常，请稍后重试',
    ),
    const _EmptyOcrFailureCase(
      name: 'internal OCR runtime failure',
      status: 'failed_request',
      ocrErrorType: 'StateError',
      expectedType: 'UnknownImportFailure',
      expectedMessage: '导入过程中发生异常，请根据 Trace ID 查看诊断',
    ),
  ]) {
    test(
        'empty OCR ${failure.name} preserves only allowlisted cause diagnostics',
        () async {
      final coordinator = ImportTaskCoordinator(
        taskManager: manager,
        readiness: Future<void>.value(),
        parser: (request) async => ImportParseResult(
          questions: const <Map<String, dynamic>>[],
          warnings: <String>[_sensitiveFailureText],
          diagnostics: <String, dynamic>{
            'ocr_import_file_0': <String, dynamic>{
              'status': failure.status,
              if (failure.ocrErrorType != null)
                'errorType': failure.ocrErrorType,
              'rawResponse': _sensitiveFailureText,
            },
            'unrelated': <String, dynamic>{
              'status': 'failed_sensitive',
              'errorType': _sensitiveFailureText,
            },
          },
        ),
        taskIdFactory: () => 'task-empty-${failure.name.replaceAll(' ', '-')}',
        traceIdFactory: () => 'trace-empty-ocr',
      );

      final handle = await coordinator.dispatchRequest(
        sourceDescription: r'C:\private\fixture.pdf',
        filePaths: const <String>['fixture.pdf'],
        fileNames: const <String>['fixture.pdf'],
        mode: ImportParseMode.ocr,
        maxConcurrency: 1,
      );
      final task = await _waitForTask(
        manager,
        handle.taskId,
        (task) => task.status == TaskStatus.error,
      );
      await AppLogger.flush();

      expect(task.errorMsg, failure.expectedMessage);
      expect(task.diagnostics?['status'], failure.status);
      expect(task.diagnostics?['errorType'], failure.expectedType);
      if (failure.ocrErrorType == null) {
        expect(task.diagnostics, isNot(contains('ocrErrorType')));
      } else {
        expect(
          task.diagnostics?['ocrErrorType'],
          failure.ocrErrorType,
        );
      }

      final persisted = jsonEncode(task.toMap());
      final logs = jsonEncode(
        logSink.records.map((record) => record.toJson()).toList(),
      );
      for (final fragment in _sensitiveFragments) {
        expect(task.errorMsg, isNot(contains(fragment)));
        expect(persisted, isNot(contains(fragment)));
        expect(logs, isNot(contains(fragment)));
      }
    });
  }

  test('empty OCR result keeps bounded regionizer counters on the failure',
      () async {
    final coordinator = ImportTaskCoordinator(
      taskManager: manager,
      readiness: Future<void>.value(),
      parser: (request) async => ImportParseResult(
        questions: const <Map<String, dynamic>>[],
        warnings: <String>[_sensitiveFailureText],
        diagnostics: <String, dynamic>{
          'ocr_import_file_0': <String, dynamic>{
            'status': 'failed_no_question_regions',
            'document': <String, dynamic>{
              'sourceName': _sensitiveFailureText,
              'pageCount': 1,
              'blockCount': 1,
              'hasMarkdown': true,
              'usage': <String, dynamic>{'total_tokens': 12},
              'pages': <Object?>[_sensitiveFailureText],
            },
            'unsupportedStructureSummary': <String, dynamic>{
              'imageBlockCount': 1,
              'tableBlockCount': 0,
            },
            'regionizer': <String, dynamic>{
              'sourceName': _sensitiveFailureText,
              'unitCount': 1,
              'regionCount': 0,
              'sectionHeadingCount': 0,
              'blockStartCandidateCount': 0,
              'internalLineCandidateCount': 0,
              'parenthesizedArabicCandidateCount': 0,
              'rightParenthesisCandidateCount': 1,
              'rightParenthesisAcceptedCount': 0,
              'rightParenthesisRejectedCount': 1,
              'sequenceRejectedCount': 0,
              'referenceSectionDetected': false,
              'ignoredBlockIds': <String>[_sensitiveFailureText],
              'rejectedQuestionStarts': <String>[
                _sensitiveFailureText,
                _sensitiveFailureText,
              ],
              'markerProbeTrace': <Object?>[_sensitiveFailureText],
            },
          },
        },
      ),
      taskIdFactory: () => 'task-bounded-counters',
      traceIdFactory: () => 'trace-bounded-counters',
    );

    final handle = await coordinator.dispatchRequest(
      sourceDescription: r'C:\private\fixture.pdf',
      filePaths: const <String>['fixture.pdf'],
      fileNames: const <String>['fixture.pdf'],
      mode: ImportParseMode.ocr,
      maxConcurrency: 1,
    );
    final task = await _waitForTask(
      manager,
      handle.taskId,
      (task) => task.status == TaskStatus.error,
    );
    await AppLogger.flush();

    expect(task.errorMsg, 'OCR 已返回内容，但未识别到有效题目区域');
    expect(task.diagnostics?['status'], 'failed_no_question_regions');
    expect(task.diagnostics?['errorType'], 'OcrNoQuestionRegionsFailure');

    final bounded = task.diagnostics?['ocrRegionizer'] as Map<String, dynamic>?;
    expect(bounded, isNotNull);
    expect(bounded!['pageCount'], 1);
    expect(bounded['blockCount'], 1);
    expect(bounded['imageBlockCount'], 1);
    expect(bounded['tableBlockCount'], 0);
    expect(bounded['unitCount'], 1);
    expect(bounded['regionCount'], 0);
    expect(bounded['sectionHeadingCount'], 0);
    expect(bounded['blockStartCandidateCount'], 0);
    expect(bounded['internalLineCandidateCount'], 0);
    expect(bounded['parenthesizedArabicCandidateCount'], 0);
    expect(bounded['rightParenthesisCandidateCount'], 1);
    expect(bounded['rightParenthesisRejectedCount'], 1);
    expect(bounded['referenceSectionDetected'], isFalse);
    expect(bounded['rejectedQuestionStartCount'], 2);
    expect(bounded.containsKey('ignoredBlockIds'), isFalse);
    expect(bounded.containsKey('sourceName'), isFalse);

    final persisted = jsonEncode(task.toMap());
    final logs = jsonEncode(
      logSink.records.map((record) => record.toJson()).toList(),
    );
    for (final fragment in _sensitiveFragments) {
      expect(persisted, isNot(contains(fragment)));
      expect(logs, isNot(contains(fragment)));
    }
  });

  test('bounded OCR traces are capped and keep only whitelisted fields',
      () async {
    final coordinator = ImportTaskCoordinator(
      taskManager: manager,
      readiness: Future<void>.value(),
      parser: (request) async => ImportParseResult(
        questions: const <Map<String, dynamic>>[],
        warnings: const <String>[],
        diagnostics: <String, dynamic>{
          'ocr_import_file_0': <String, dynamic>{
            'status': 'failed_no_question_regions',
            'regionizer': <String, dynamic>{
              'unitCount': 25,
              'regionCount': 0,
              'markerProbeTrace': <Map<String, dynamic>>[
                for (var index = 0; index < 25; index++)
                  <String, dynamic>{
                    'markerShape': 'digit_prefix_unrecognized',
                    'followerClass': 'stem_keyword',
                    'probeReason': 'block_start_not_candidate',
                    'startsAtBlockStart': true,
                    'startsAtLineBoundary': true,
                    'parsedNumber': index + 1,
                    'text': _sensitiveFailureText,
                    'blockId': 'block_$index',
                    'remainingText': _sensitiveFailureText,
                  },
              ],
              'questionCandidateTrace': <Map<String, dynamic>>[
                for (var index = 0; index < 25; index++)
                  <String, dynamic>{
                    'number': index + 1,
                    'markerKind': 'right_parenthesized_arabic',
                    'decision': 'rejected',
                    'reason': 'missing_section_context',
                    'previousAcceptedNumber': index,
                    'sectionIndex': 0,
                    'blockOrder': index,
                    'text': _sensitiveFailureText,
                  },
              ],
            },
          },
        },
      ),
      taskIdFactory: () => 'task-bounded-traces',
      traceIdFactory: () => 'trace-bounded-traces',
    );

    final handle = await coordinator.dispatchRequest(
      sourceDescription: r'C:\private\fixture.pdf',
      filePaths: const <String>['fixture.pdf'],
      fileNames: const <String>['fixture.pdf'],
      mode: ImportParseMode.ocr,
      maxConcurrency: 1,
    );
    final task = await _waitForTask(
      manager,
      handle.taskId,
      (task) => task.status == TaskStatus.error,
    );

    final bounded = task.diagnostics?['ocrRegionizer'] as Map<String, dynamic>?;
    expect(bounded, isNotNull);

    const probeKeys = <String>{
      'markerShape',
      'followerClass',
      'probeReason',
      'startsAtBlockStart',
      'startsAtLineBoundary',
      'parsedNumber',
    };
    final probes = bounded!['markerProbeTrace'] as List;
    expect(probes, hasLength(20));
    expect(bounded['markerProbeTraceTruncated'], isTrue);
    for (final probe in probes) {
      expect(
        (probe as Map).keys.where((key) => !probeKeys.contains(key)),
        isEmpty,
      );
    }
    expect((probes.first as Map)['parsedNumber'], 1);
    expect((probes.last as Map)['parsedNumber'], 20);

    const candidateKeys = <String>{
      'number',
      'markerKind',
      'decision',
      'reason',
      'previousAcceptedNumber',
      'sectionIndex',
    };
    final candidates = bounded['questionCandidateTrace'] as List;
    expect(candidates, hasLength(20));
    expect(bounded['questionCandidateTraceTruncated'], isTrue);
    for (final candidate in candidates) {
      expect(
        (candidate as Map).keys.where((key) => !candidateKeys.contains(key)),
        isEmpty,
      );
    }
    expect((candidates.first as Map)['reason'], 'missing_section_context');
    expect((candidates.last as Map)['number'], 20);

    final persisted = jsonEncode(task.toMap());
    for (final fragment in _sensitiveFragments) {
      expect(persisted, isNot(contains(fragment)));
    }
    expect(persisted, isNot(contains('blockId')));
    expect(persisted, isNot(contains('remainingText')));
    expect(persisted, isNot(contains('blockOrder')));
  });

  test('bounded OCR failure diagnostics never persist content or names',
      () async {
    final coordinator = ImportTaskCoordinator(
      taskManager: manager,
      readiness: Future<void>.value(),
      parser: (request) async => ImportParseResult(
        questions: const <Map<String, dynamic>>[],
        warnings: const <String>[],
        diagnostics: <String, dynamic>{
          'ocr_import_file_0': <String, dynamic>{
            'status': 'failed_no_question_regions',
            'document': <String, dynamic>{
              'sourceName': r'C:\private\fixture.pdf',
              'pageCount': 2,
              'blockCount': 3,
              'hasMarkdown': true,
              'markdown': 'OCR-SENSITIVE-CONTENT',
              'usage': <String, dynamic>{},
              'pages': <Object?>[
                <String, dynamic>{'blockCount': 3, 'text': 'PRIVATE'},
              ],
            },
            'regionizer': <String, dynamic>{
              'sourceName': r'C:\private\fixture.pdf',
              'unitCount': 3,
              'regionCount': 0,
              'sectionHeadingCount': 0,
              'rejectedQuestionStarts': <String>['block_0001'],
              'markerProbeTrace': <Map<String, dynamic>>[
                <String, dynamic>{
                  'markerShape': 'digit_prefix_unrecognized',
                  'followerClass': 'stem_keyword',
                  'probeReason': 'block_start_not_candidate',
                  'startsAtBlockStart': true,
                  'startsAtLineBoundary': true,
                  'parsedNumber': 4,
                  'text': 'OCR-SENSITIVE-CONTENT',
                  'blockId': 'block_0001',
                },
              ],
            },
            'rawResponses': <Object?>[
              <String, dynamic>{'rawResponse': 'PRIVATE'},
            ],
            'rawResponse': 'Authorization: Bearer fixture-token',
          },
        },
      ),
      taskIdFactory: () => 'task-privacy-gate',
      traceIdFactory: () => 'trace-privacy-gate',
    );

    final handle = await coordinator.dispatchRequest(
      sourceDescription: r'C:\private\fixture.pdf',
      filePaths: const <String>['fixture.pdf'],
      fileNames: const <String>['fixture.pdf'],
      mode: ImportParseMode.ocr,
      maxConcurrency: 1,
    );
    final task = await _waitForTask(
      manager,
      handle.taskId,
      (task) => task.status == TaskStatus.error,
    );
    await AppLogger.flush();

    final bounded = task.diagnostics?['ocrRegionizer'] as Map<String, dynamic>?;
    expect(bounded, isNotNull);
    expect(bounded!['pageCount'], 2);
    expect(bounded['blockCount'], 3);
    expect(bounded['unitCount'], 3);
    expect(bounded['regionCount'], 0);
    expect(bounded['rejectedQuestionStartCount'], 1);
    final probes = bounded['markerProbeTrace'] as List;
    expect(probes, hasLength(1));
    expect((probes.single as Map)['markerShape'], 'digit_prefix_unrecognized');
    expect((probes.single as Map)['parsedNumber'], 4);

    final persisted = jsonEncode(task.toMap());
    final logs = jsonEncode(
      logSink.records.map((record) => record.toJson()).toList(),
    );
    for (final fragment in _sensitiveFragments) {
      expect(task.errorMsg, isNot(contains(fragment)));
      expect(persisted, isNot(contains(fragment)));
      expect(logs, isNot(contains(fragment)));
    }
    expect(persisted, isNot(contains('sourceName')));
    expect(persisted, isNot(contains('rawResponses')));
    expect(persisted, isNot(contains('blockId')));
    expect(persisted, isNot(contains('markdown')));
    expect(persisted, isNot(contains('"text"')));
    expect(persisted, isNot(contains(r'C:\private')));
  });

  test('default parser span keeps failure details out of logs and task data',
      () async {
    final pipeline = ImportPipelineService.forTesting(
      textParser: (rawText, {required taskId, required isMarkdown}) async =>
          const <Map<String, dynamic>>[],
      visionParser: (imagePaths) async => const <Map<String, dynamic>>[],
      ocrParser: (
              {required filePath,
              required sourceName,
              required format,
              required ExplanationRetentionMode
                  explanationRetentionMode}) async =>
          throw StateError(_sensitiveFailureText),
    );
    final coordinator = ImportTaskCoordinator(
      taskManager: manager,
      readiness: Future<void>.value(),
      parser: pipeline.parseFiles,
      taskIdFactory: () => 'task-default-parser',
      traceIdFactory: () => 'trace-default-parser',
    );

    final handle = await coordinator.dispatchRequest(
      sourceDescription: r'C:\private\fixture.pdf',
      filePaths: const <String>['fixture.pdf'],
      fileNames: const <String>['fixture.pdf'],
      mode: ImportParseMode.ocr,
      maxConcurrency: 1,
    );
    final task = await _waitForTask(
      manager,
      handle.taskId,
      (task) => task.status == TaskStatus.error,
    );
    await AppLogger.flush();

    expect(task.traceId, 'trace-default-parser');
    expect(task.diagnostics?['failedStage'], 'import_parse');
    expect(task.diagnostics?['errorType'], 'UnknownImportFailure');
    final logs = jsonEncode(
      logSink.records.map((record) => record.toJson()).toList(),
    );
    for (final fragment in _sensitiveFragments) {
      expect(logs, isNot(contains(fragment)));
      expect(task.errorMsg, isNot(contains(fragment)));
      expect(jsonEncode(task.diagnostics), isNot(contains(fragment)));
    }
  });

  test(
      'final failure clears partial OCR batch data without touching same-name task',
      () async {
    final untouchedTask = ImportTask(
      id: 'task-same-filename',
      title: '文档解析任务: fixture.pdf',
      status: TaskStatus.pendingReview,
      parsedData: const <Map<String, dynamic>>[
        <String, dynamic>{'content': 'other-task-content'},
      ],
      pendingChunks: const <String>['other-task-chunk'],
      failedChunks: const <String>['other-task-failure'],
    );
    manager.addTask(untouchedTask);
    final coordinator = ImportTaskCoordinator(
      taskManager: manager,
      readiness: Future<void>.value(),
      parser: (request) async {
        manager.appendPendingChunks(
          request.taskId,
          'vision',
          <String>[_sensitiveFailureText, 'second-batch'],
        );
        manager.markChunkSuccess(
          request.taskId,
          _sensitiveFailureText,
          <Map<String, dynamic>>[
            <String, dynamic>{
              'q_num': '1',
              'content': _sensitiveFailureText,
              'options': <String>['A', 'B'],
              'standard_answer': 'A',
              'explanation': _sensitiveFailureText,
            },
          ],
        );
        manager.markChunkFailed(request.taskId, 'second-batch');
        throw StateError(_sensitiveFailureText);
      },
      taskIdFactory: () => 'task-partial-batch',
      traceIdFactory: () => 'trace-partial-batch',
    );

    final handle = await coordinator.dispatchRequest(
      sourceDescription: 'fixture.pdf',
      filePaths: const <String>['fixture.pdf'],
      fileNames: const <String>['fixture.pdf'],
      mode: ImportParseMode.ocr,
      maxConcurrency: 1,
    );
    final task = await _waitForTask(
      manager,
      handle.taskId,
      (task) => task.status == TaskStatus.error,
    );

    expect(task.parsedData, isNull);
    expect(task.pendingChunks, isNull);
    expect(task.failedChunks, isNull);
    expect(task.traceId, 'trace-partial-batch');
    expect(task.diagnostics?['failedStage'], 'import_parse');
    expect(task.diagnostics?['errorType'], 'UnknownImportFailure');
    final persisted = jsonEncode(task.toMap());
    for (final fragment in _sensitiveFragments) {
      expect(persisted, isNot(contains(fragment)));
    }

    expect(untouchedTask.status, TaskStatus.pendingReview);
    expect(untouchedTask.parsedData, hasLength(1));
    expect(untouchedTask.pendingChunks, <String>['other-task-chunk']);
    expect(untouchedTask.failedChunks, <String>['other-task-failure']);
  });

  for (final failure in <_FailureCase>[
    _FailureCase(
      name: 'format exception',
      error: FormatException(_sensitiveFailureText),
      expectedType: 'ProviderResponseFormatFailure',
      expectedMessage: 'OCR 返回结果格式异常，请稍后重试',
    ),
    _FailureCase(
      name: 'file system exception',
      error: FileSystemException(_sensitiveFailureText),
      expectedType: 'FileReadFailure',
      expectedMessage: '无法读取导入文件，请检查文件是否仍然存在',
    ),
    _FailureCase(
      name: 'timeout exception',
      error: TimeoutException(_sensitiveFailureText),
      expectedType: 'ProviderRequestFailure',
      expectedMessage: 'OCR 服务请求失败，请检查网络或服务配置',
    ),
    _FailureCase(
      name: 'unknown state error',
      error: StateError(_sensitiveFailureText),
      expectedType: 'UnknownImportFailure',
      expectedMessage: '导入过程中发生异常，请根据 Trace ID 查看诊断',
    ),
    const _FailureCase(
      name: 'cancelled task',
      error: ImportTaskCancelledException(),
      expectedType: 'TaskCancelled',
      expectedMessage: '导入任务已取消',
    ),
  ]) {
    test('${failure.name} is classified without persisting its message',
        () async {
      final coordinator = ImportTaskCoordinator(
        taskManager: manager,
        readiness: Future<void>.value(),
        parser: (request) async => throw failure.error,
        taskIdFactory: () => 'task-${failure.name.replaceAll(' ', '-')}',
        traceIdFactory: () => 'trace-failure',
      );

      final handle = await coordinator.dispatchRequest(
        sourceDescription: r'C:\private\fixture.pdf',
        filePaths: const ['fixture.pdf'],
        fileNames: const ['fixture.pdf'],
        mode: ImportParseMode.ocr,
        maxConcurrency: 1,
      );
      final task = await _waitForTask(
        manager,
        handle.taskId,
        (task) => task.status == TaskStatus.error,
      );
      await AppLogger.flush();

      expect(task.status, TaskStatus.error);
      expect(task.errorMsg, failure.expectedMessage);
      expect(task.traceId, 'trace-failure');
      expect(task.parseMode, 'ocr');
      expect(task.diagnostics?['failedStage'], 'import_parse');
      expect(task.diagnostics?['errorType'], failure.expectedType);
      expect(task.diagnostics?['status'], 'failed');

      final diagnostics = jsonEncode(task.diagnostics);
      final persisted = jsonEncode(task.toMap());
      final logs = jsonEncode(
        logSink.records.map((record) => record.toJson()).toList(),
      );
      for (final fragment in _sensitiveFragments) {
        expect(task.errorMsg, isNot(contains(fragment)));
        expect(diagnostics, isNot(contains(fragment)));
        expect(persisted, isNot(contains(fragment)));
        expect(logs, isNot(contains(fragment)));
      }
    });
  }

  test(
      'route and reason enter task diagnostics only, never the user-visible '
      '_import_diagnostics, and survive reload', () async {
    final coordinator = ImportTaskCoordinator(
      taskManager: manager,
      readiness: Future<void>.value(),
      parser: (request) async => ImportParseResult.withStorageMetadata(
        questions: const <Map<String, dynamic>>[
          <String, dynamic>{
            'q_num': '1',
            'type': 0,
            'content': 'Synthetic question',
            'options': <String>['A', 'B'],
            'standard_answer': 'A',
            'explanation': '',
          },
        ],
        warnings: const <String>['synthetic warning'],
        diagnostics: const <String, dynamic>{'safeCount': 1},
        storageRoute: ImportStorageRoute.legacyV1,
        storageReason: 'typed_candidate_shadow_ready',
      ),
      taskIdFactory: () => 'task-storage-metadata',
      traceIdFactory: () => 'trace-storage-metadata',
    );

    final handle = await coordinator.dispatchRequest(
      sourceDescription: 'fixture.pdf',
      filePaths: const <String>['fixture.pdf'],
      fileNames: const <String>['fixture.pdf'],
      mode: ImportParseMode.ocr,
      maxConcurrency: 1,
    );
    final task = await _waitForTask(
      manager,
      handle.taskId,
      (task) => task.status == TaskStatus.pendingReview,
    );

    expect(task.diagnostics?[TaskManager.keyImportStorageRoute], 'legacyV1');
    expect(
      task.diagnostics?[TaskManager.keyImportStorageReason],
      'typed_candidate_shadow_ready',
    );
    final userVisible = task.parsedData!.first['_import_diagnostics'] as List;
    expect(userVisible, isNot(contains('typed_candidate_shadow_ready')));
    expect(userVisible, isNot(contains('_importStorageRoute')));
    expect(userVisible, isNot(contains('_importStorageReason')));
    final restored = ImportTask.fromMap(task.toMap());
    expect(
      restored.diagnostics?[TaskManager.keyImportStorageRoute],
      'legacyV1',
    );
    expect(
      restored.diagnostics?[TaskManager.keyImportStorageReason],
      'typed_candidate_shadow_ready',
    );
    expect(restored.parsedData, hasLength(1));
  });

  test('invalid storage reason is rejected at the strict metadata boundary',
      () {
    expect(
      () => ImportParseResult.withStorageMetadata(
        questions: const <Map<String, dynamic>>[],
        storageReason: 'Not A Reason!',
      ),
      throwsA(isA<TypedReviewSnapshotException>()),
    );
  });

  group('OBS-1 import correlation', () {
    test('initial attempt creates task/correlation/trace with attempt 1',
        () async {
      var traceIndex = 0;
      final coordinator = ImportTaskCoordinator(
        taskManager: manager,
        readiness: Future<void>.value(),
        taskIdFactory: () => 'obs-initial-task',
        traceIdFactory: () => 'obs-trace-${traceIndex++}',
        attemptTokenFactory: () => 'obs-attempt-1',
      );
      final handle = await coordinator.dispatch(
        sourceDescription: 'same.pdf',
        mode: ImportParseMode.ocr,
        parse: (_) async => const ImportParseResult(
          questions: <Map<String, dynamic>>[
            <String, dynamic>{
              'q_num': '1',
              'content': 'Synthetic question',
              'standard_answer': 'A',
            },
          ],
        ),
      );

      final task = await _waitForTask(
        manager,
        handle.taskId,
        (task) => task.status == TaskStatus.pendingReview,
      );

      expect(handle.taskId, 'obs-initial-task');
      expect(handle.attemptNumber, 1);
      expect(handle.correlationId, isNotNull);
      expect(
        handle.correlationId,
        matches(TraceContext.correlationIdPattern),
      );
      expect(handle.parentTraceId, isNull);
      expect(task.correlationId, handle.correlationId);
      expect(task.attemptNumber, 1);
      expect(task.traceId, handle.traceId);

      // The attempt runs inside an importAttempt trace with the correlation.
      final dispatched = logSink.records.where(
        (record) => record.data['stage'] == 'import_dispatch',
      );
      expect(dispatched, isNotEmpty);
      expect(dispatched.first.correlationId, handle.correlationId);
      expect(dispatched.first.traceId, handle.traceId);
      expect(
        dispatched.first.operationKind,
        TraceOperationKind.importAttempt,
      );
      expect(dispatched.first.taskId, handle.taskId);
    });

    test(
        'retry keeps task and correlation, changes trace/token/attempt and '
        'points parent at the previous attempt', () async {
      var traceIndex = 0;
      var attemptIndex = 0;
      final coordinator = ImportTaskCoordinator(
        taskManager: manager,
        readiness: Future<void>.value(),
        taskIdFactory: () => 'obs-retry-task',
        traceIdFactory: () => 'obs-trace-${traceIndex++}',
        attemptTokenFactory: () => 'obs-attempt-${attemptIndex++}',
      );

      final firstHandle = await coordinator.dispatch(
        sourceDescription: 'same.pdf',
        mode: ImportParseMode.ocr,
        parse: (_) async => throw StateError('synthetic first failure'),
      );
      await _waitForTask(
        manager,
        firstHandle.taskId,
        (task) => task.status == TaskStatus.error,
      );

      final secondHandle = await coordinator.retryOcrTask(
        taskId: firstHandle.taskId,
        sourceDescription: 'same.pdf',
        parse: (_) async => const ImportParseResult(
          questions: <Map<String, dynamic>>[
            <String, dynamic>{
              'q_num': '2',
              'content': 'Synthetic retry question',
              'standard_answer': 'B',
            },
          ],
        ),
      );
      final retried = await _waitForTask(
        manager,
        firstHandle.taskId,
        (task) => task.status == TaskStatus.pendingReview,
      );

      expect(secondHandle.taskId, firstHandle.taskId);
      expect(secondHandle.correlationId, firstHandle.correlationId);
      expect(secondHandle.traceId, isNot(firstHandle.traceId));
      expect(secondHandle.attemptToken, isNot(firstHandle.attemptToken));
      expect(secondHandle.attemptNumber, firstHandle.attemptNumber + 1);
      expect(secondHandle.attemptNumber, 2);
      expect(secondHandle.parentTraceId, firstHandle.traceId);

      expect(retried.correlationId, firstHandle.correlationId);
      expect(retried.traceId, secondHandle.traceId);
      expect(retried.attemptNumber, 2);
      expect(retried.attemptToken, secondHandle.attemptToken);
      expect(
        retried.diagnostics?[TaskManager.keyParentTraceId],
        firstHandle.traceId,
      );

      // Correlation metadata survives progress -> failure -> retry -> review.
      expect(firstHandle.correlationId, isNotNull);
      expect(retried.status, TaskStatus.pendingReview);
    });

    test('batch identity stays independent from per-task correlation',
        () async {
      final coordinator = ImportTaskCoordinator(
        taskManager: manager,
        readiness: Future<void>.value(),
        batchIdFactory: () => 'obs-batch',
      );
      final batch = await coordinator.dispatchIndependentBatch(
        items: <ImportTaskBatchItem>[
          ImportTaskBatchItem(
            sourceDescription: 'a.pdf',
            mode: ImportParseMode.ocr,
            parse: (_) async => const ImportParseResult(
              questions: <Map<String, dynamic>>[
                <String, dynamic>{'q_num': '1', 'content': 'A'},
              ],
            ),
          ),
          ImportTaskBatchItem(
            sourceDescription: 'b.pdf',
            mode: ImportParseMode.ocr,
            parse: (_) async => const ImportParseResult(
              questions: <Map<String, dynamic>>[
                <String, dynamic>{'q_num': '1', 'content': 'B'},
              ],
            ),
          ),
        ],
      );
      for (final handle in batch.tasks) {
        await _waitForTask(
          manager,
          handle.taskId,
          (task) => task.status == TaskStatus.pendingReview,
        );
      }

      expect(batch.batchId, 'obs-batch');
      expect(batch.tasks, hasLength(2));
      expect(batch.tasks[0].correlationId, isNotNull);
      expect(batch.tasks[1].correlationId, isNotNull);
      expect(
        batch.tasks[0].correlationId,
        isNot(batch.tasks[1].correlationId),
      );
      for (final handle in batch.tasks) {
        expect(handle.correlationId, isNot(batch.batchId));
        final task = manager.tasks.firstWhere(
          (task) => task.id == handle.taskId,
        );
        expect(task.batchId, 'obs-batch');
        expect(task.correlationId, handle.correlationId);
      }
    });

    test('batch tasks inside an enclosing trace still own fresh correlations',
        () async {
      final coordinator = ImportTaskCoordinator(
        taskManager: manager,
        readiness: Future<void>.value(),
        batchIdFactory: () => 'obs-nested-batch',
      );
      final batch = await TraceContext.run(
        correlationId: 'OBS-AAAA-BBBB',
        traceId: 'trace-enclosing',
        operationKind: TraceOperationKind.agentTurn,
        action: () => coordinator.dispatchIndependentBatch(
          items: <ImportTaskBatchItem>[
            ImportTaskBatchItem(
              sourceDescription: 'a.pdf',
              mode: ImportParseMode.ocr,
              parse: (_) async => const ImportParseResult(
                questions: <Map<String, dynamic>>[
                  <String, dynamic>{'q_num': '1', 'content': 'A'},
                ],
              ),
            ),
            ImportTaskBatchItem(
              sourceDescription: 'b.pdf',
              mode: ImportParseMode.ocr,
              parse: (_) async => const ImportParseResult(
                questions: <Map<String, dynamic>>[
                  <String, dynamic>{'q_num': '1', 'content': 'B'},
                ],
              ),
            ),
          ],
        ),
      );
      for (final handle in batch.tasks) {
        await _waitForTask(
          manager,
          handle.taskId,
          (task) => task.status == TaskStatus.pendingReview,
        );
      }

      expect(batch.batchId, 'obs-nested-batch');
      expect(batch.tasks, hasLength(2));
      final first = batch.tasks[0];
      final second = batch.tasks[1];
      expect(first.correlationId, isNot(second.correlationId));
      expect(first.correlationId, isNot('OBS-AAAA-BBBB'));
      expect(second.correlationId, isNot('OBS-AAAA-BBBB'));
      expect(
        first.correlationId,
        matches(TraceContext.correlationIdPattern),
      );
      // The enclosing trace is the parent of every task in the batch.
      expect(first.parentTraceId, 'trace-enclosing');
      expect(second.parentTraceId, 'trace-enclosing');
      // Persisted metadata matches the handles.
      for (final handle in batch.tasks) {
        final task = manager.tasks.firstWhere(
          (task) => task.id == handle.taskId,
        );
        expect(task.correlationId, handle.correlationId);
        expect(task.parentTraceId, 'trace-enclosing');
        expect(task.batchId, 'obs-nested-batch');
      }
    });

    test(
        'real ImportPipeline executed inside importAttempt correlation never leaks '
        'filename, absolute path, or question content into correlated LogRecords',
        () async {
      const filenameSentinel = 'PRIVATE_FILENAME_SENTINEL.pdf';
      const pathSentinel = r'C:\private\secrets\PRIVATE_FILENAME_SENTINEL.pdf';
      const contentSentinel = 'PRIVATE_QUESTION_STEM_CONTENT_SENTINEL';

      final pipeline = ImportPipelineService.forTesting(
        textParser: (rawText, {required taskId, required isMarkdown}) async =>
            <Map<String, dynamic>>[
          <String, dynamic>{
            'q_num': '1',
            'content': contentSentinel,
            'standard_answer': 'A',
          },
        ],
        visionParser: (imagePaths) async => const <Map<String, dynamic>>[],
        ocrParser: (
            {required filePath,
            required sourceName,
            required format,
            required ExplanationRetentionMode explanationRetentionMode}) async {
          return const OcrImportResult(
            questions: <Map<String, dynamic>>[
              <String, dynamic>{
                'q_num': '1',
                'content': contentSentinel,
                'standard_answer': 'A',
              },
            ],
            warnings: <String>[],
            diagnostics: <String, dynamic>{},
            usedOcr: true,
          );
        },
      );

      final coordinator = ImportTaskCoordinator(
        taskManager: manager,
        readiness: Future<void>.value(),
        parser: pipeline.parseFiles,
        taskIdFactory: () => 'obs-privacy-task',
        traceIdFactory: () => 'obs-privacy-trace',
      );

      final handle = await coordinator.dispatchRequest(
        sourceDescription: filenameSentinel,
        filePaths: const <String>[pathSentinel],
        fileNames: const <String>[filenameSentinel],
        mode: ImportParseMode.ocr,
        maxConcurrency: 1,
      );

      final task = await _waitForTask(
        manager,
        handle.taskId,
        (task) => task.status == TaskStatus.pendingReview,
      );
      await AppLogger.flush();

      expect(handle.correlationId, isNotNull);
      expect(
        handle.correlationId,
        matches(TraceContext.correlationIdPattern),
      );
      expect(task.correlationId, handle.correlationId);

      // Collect all LogRecords associated with this correlationId.
      final correlatedRecords = logSink.records
          .where((record) => record.correlationId == handle.correlationId)
          .toList();

      expect(
        correlatedRecords,
        isNotEmpty,
        reason: 'Correlated LogRecords must be captured',
      );

      // ImportPipeline structural records must exist and be correlated.
      final pipelineStartRecords = correlatedRecords.where(
        (record) => record.message == 'Import file processing started',
      );
      expect(
        pipelineStartRecords,
        isNotEmpty,
        reason: 'Import file processing started log must be recorded',
      );
      final startRecord = pipelineStartRecords.first;
      expect(startRecord.module, 'ImportPipeline');
      expect(startRecord.data['fileIndex'], 0);
      expect(startRecord.data['format'], 'pdf');
      expect(
        startRecord.data.containsKey('sourceName'),
        isFalse,
        reason: 'sourceName must be omitted from structured log data',
      );

      final pipelineSpanRecords = correlatedRecords.where(
        (record) => record.message.startsWith('Import pipeline'),
      );
      expect(
        pipelineSpanRecords,
        isNotEmpty,
        reason: 'Import pipeline span must be recorded',
      );

      // Assert that NO correlated LogRecord contains filename, path, or content sentinels.
      for (final record in correlatedRecords) {
        final recordJson = jsonEncode(record.toJson());
        expect(
          recordJson,
          isNot(contains(filenameSentinel)),
          reason:
              'Log record ${record.message} must not contain filename sentinel',
        );
        expect(
          recordJson,
          isNot(contains('PRIVATE_FILENAME_SENTINEL')),
          reason:
              'Log record ${record.message} must not contain filename token',
        );
        expect(
          recordJson,
          isNot(contains(r'C:\private\secrets')),
          reason:
              'Log record ${record.message} must not contain absolute path sentinel',
        );
        expect(
          recordJson,
          isNot(contains(contentSentinel)),
          reason:
              'Log record ${record.message} must not contain question content sentinel',
        );
      }
    });
  });
}
