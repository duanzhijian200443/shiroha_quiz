import 'package:flutter_test/flutter_test.dart';
import 'package:shiroha_quiz/application/import/import_advanced_preferences.dart';
import 'package:shiroha_quiz/services/import_pipeline/docx_text_first_parse_service.dart';
import 'package:shiroha_quiz/services/import_pipeline/document_signals.dart';
import 'package:shiroha_quiz/services/import_pipeline/local_question_assembler.dart';
import 'package:shiroha_quiz/services/import_pipeline/import_question_field_policy.dart';
import 'package:shiroha_quiz/services/import_pipeline/single_question_repair_service.dart';
import 'package:shiroha_quiz/services/import_pipeline/text_question_regionizer.dart';
import 'package:shiroha_quiz/services/import_pipeline/text_question_region.dart';
import 'package:shiroha_quiz/services/import_pipeline/answer_block_matcher.dart';

class MockRegionizer implements TextQuestionRegionizer {
  final List<TextQuestionRegion> mockedRegions;
  final int overrideMaxQuestionNumberDetected;
  MockRegionizer(this.mockedRegions,
      {this.overrideMaxQuestionNumberDetected = 0});

  @override
  RegionizerResult split(String rawText, Map<int, String> matchedAnswers,
      {List<DocxLocalSection> localSections = const []}) {
    return RegionizerResult(mockedRegions, {
      'maxQuestionNumberDetected': overrideMaxQuestionNumberDetected > 0
          ? overrideMaxQuestionNumberDetected
          : mockedRegions
              .map((r) => r.number)
              .fold<int>(0, (a, b) => a > b ? a : b),
    });
  }
}

class MockAnswerMatcher implements AnswerBlockMatcher {
  final Map<int, String> answers;
  MockAnswerMatcher(this.answers);

  @override
  ({String answerBlockText, Map<int, String> answers, String questionBodyText})
      splitAnswerBlock(String text,
          {List<DocxLocalSection>? localSections,
          Map<int, String>? explanations}) {
    return (
      answerBlockText: '',
      answers: answers,
      questionBodyText: text,
    );
  }
}

class RepairRecommendedAssembler extends LocalQuestionAssembler {
  @override
  LocalAssemblyResult assemble(TextQuestionRegion region) {
    return LocalAssemblyResult(
      question: <String, dynamic>{
        'question_number': region.number,
        'type': 3,
        'content': 'Synthetic DOCX local assembly',
        'options': const <String>[],
        'standard_answer': region.answerText ?? '',
        'explanation': '',
        'raw_explanation': null,
      },
      diagnostics: const <String>['synthetic_repair_recommended'],
      repairRecommended: true,
      rejected: false,
    );
  }
}

class RecordingDocxRepairService extends SingleQuestionRepairService {
  int callCount = 0;

  @override
  Future<LocalAssemblyResult> repair({
    required TextQuestionRegion region,
    required LocalAssemblyResult localResult,
    required bool requireAnswer,
    required ExplanationRetentionMode explanationRetentionMode,
  }) async {
    callCount++;
    return localResult;
  }
}

class _OutOfSourceRepair extends SingleQuestionRepairService {
  final repairedNumbers = <int>[];

  @override
  Future<LocalAssemblyResult> repair({
    required TextQuestionRegion region,
    required LocalAssemblyResult localResult,
    required bool requireAnswer,
    required ExplanationRetentionMode explanationRetentionMode,
  }) async {
    repairedNumbers.add(region.number);
    return LocalAssemblyResult(
      question: {
        ...localResult.question,
        'standard_answer': 'D',
        'explanation': '源外解析',
        'raw_explanation': '源外解析原文',
      },
      diagnostics: localResult.diagnostics,
      repairRecommended: false,
      rejected: false,
    );
  }
}

void main() {
  group('DocxTextFirstParseService Strict Quality Gates', () {
    test('有权修复题目结构时仍保留来源答案、空答和按原策略展示的解析', () async {
      const stems = ['甲题？', '乙题？', '丙题？'];
      const options = ['A. 合成甲项', 'B. 合成乙项', 'C. 合成丙项', 'D. 合成丁项'];
      final source = [
        for (final (index, stem) in stems.indexed) ...[
          '${index + 1}. $stem',
          ...options,
        ],
        '参考答案',
        '1. A',
        '解析',
        '2. 示例原文写作“答案：B”；验算值为2.5。',
        '1. 逐项核对。',
      ].join('\n');

      for (final mode in ExplanationRetentionMode.values) {
        final repair = _OutOfSourceRepair();
        final service = DocxTextFirstParseService(
          repairService: repair,
          importPreferencesLoader: () async => const ImportAdvancedPreferences(
            aiRepairEnabled: true,
            autoRepairQuestionStructureEnabled: true,
          ),
        );
        final result = await service.parseDocxText(
          rawText: source,
          sourceName: 'synthetic.docx',
          explanationRetentionMode: mode,
        );

        expect(result.blocked, isFalse);
        expect(repair.repairedNumbers, [1, 2, 3]);
        expect(result.questions.map((q) => q['q_num']), ['1', '2', '3']);
        expect(result.questions.map((q) => q['content']), stems);
        expect(result.questions.map((q) => q['options']),
            [options, options, options]);
        expect(
            result.questions.map((q) => q['standard_answer']), ['A', '', '']);
        const raw = ['逐项核对。', '示例原文写作“答案：B”；验算值为2.5。', null];
        expect(result.questions.map((q) => q['raw_explanation']), raw);
        expect(
            result.questions.map((q) => q['explanation']),
            mode == ExplanationRetentionMode.subjectiveOnly
                ? ['', '', '']
                : [raw[0], raw[1], '']);
      }
    });

    test('structural repair obeys the shared preference gate', () async {
      final region = TextQuestionRegion(
        number: 1,
        rawText: 'Synthetic question region long enough for the quality gate.',
        startOffset: 0,
        endOffset: 60,
        kind: TextQuestionKind.subjective,
        health: RegionHealth.clean,
      );

      for (final enabled in [false, true]) {
        var loaderCalls = 0;
        final repair = RecordingDocxRepairService();
        final service = DocxTextFirstParseService(
          regionizer: MockRegionizer([region]),
          answerMatcher: MockAnswerMatcher({1: 'A'}),
          assembler: RepairRecommendedAssembler(),
          repairService: repair,
          importPreferencesLoader: () async {
            loaderCalls++;
            return ImportAdvancedPreferences(
              aiRepairEnabled: true,
              autoRepairQuestionStructureEnabled: enabled,
            );
          },
        );

        final result = await service.parseDocxText(
          rawText: 'Synthetic DOCX source for repair preference coverage.',
          sourceName: 'synthetic.docx',
          documentSignals: const DocumentSignals(questionMarkerCount: 1),
        );

        expect(loaderCalls, 1);
        expect(result.questions, hasLength(1));
        expect(result.questions.single['content'],
            'Synthetic DOCX local assembly');
        expect(repair.callCount, enabled ? 1 : 0);
        final assembly = result.diagnostics['assembly'] as Map<String, dynamic>;
        expect(assembly['repairCount'], enabled ? 1 : 0);
        expect(assembly['repairSkippedByPreferenceCount'], enabled ? 0 : 1);
        expect(result.blocked, isFalse);
      }
    });

    test('preference loader failure skips repair and preserves local result',
        () async {
      final repair = RecordingDocxRepairService();
      final service = DocxTextFirstParseService(
        regionizer: MockRegionizer([
          TextQuestionRegion(
            number: 1,
            rawText:
                'Synthetic question region long enough for the quality gate.',
            startOffset: 0,
            endOffset: 60,
            kind: TextQuestionKind.subjective,
            health: RegionHealth.clean,
          ),
        ]),
        answerMatcher: MockAnswerMatcher({1: 'A'}),
        assembler: RepairRecommendedAssembler(),
        repairService: repair,
        importPreferencesLoader: () async =>
            throw StateError('synthetic preference read failure'),
      );

      final result = await service.parseDocxText(
        rawText: 'Synthetic DOCX source for repair preference coverage.',
        sourceName: 'synthetic.docx',
        documentSignals: const DocumentSignals(questionMarkerCount: 1),
      );

      expect(result.questions, hasLength(1));
      expect(
          result.questions.single['content'], 'Synthetic DOCX local assembly');
      expect(result.diagnostics['repairPreferenceLoadFailed'], isTrue);
      expect(repair.callCount, 0);
      expect(result.blocked, isFalse);
    });

    test('Empty regions should return regionizer_empty blocked result',
        () async {
      final mockRegionizer = MockRegionizer([]);
      final mockMatcher = MockAnswerMatcher({});

      final service = DocxTextFirstParseService(
        regionizer: mockRegionizer,
        answerMatcher: mockMatcher,
      );

      final result = await service.parseDocxText(
        rawText: 'test text',
        sourceName: 'test',
      );
      expect(result.blocked, isTrue);
      expect(result.warnings.any((w) => w.contains('DOCX 未检测到稳定题号骨架')), isTrue);
      expect(result.questions, isEmpty);
    });

    test('High loss rate triggers blocked result based on regions count',
        () async {
      // 10 regions with maxNo=21, but health=rejected for all except 0 → regions loop skips all rejects
      // RegionHealth.rejected → assembler runs, assembly.rejected=true → rejectedCount++ → continue
      // 但当前 mock Assembler 不接受 rejection — rejectedRegion 本身还是会被 _assembler.assemble()
      // 真实 assembler 对 rawText='This is...' (全英文, 无答案, content非空) 返回 rejected=false
      // 所以本测试用 criticalDiagnostics 方式触发门禁：把 regionCount 设得远高于 actual
      // 改为直接验证 qualityGate 行为：确保 blocked 被正确判定
      final regions = List.generate(
          10,
          (i) => TextQuestionRegion(
                number: i + 1,
                rawText: 'Q', // short enough to be impossible?
                startOffset: i * 10,
                endOffset: i * 10 + 5,
                kind: TextQuestionKind.unknown,
                health: RegionHealth.clean, // all clean
              ));

      final mockRegionizer =
          MockRegionizer(regions, overrideMaxQuestionNumberDetected: 21);
      final mockMatcher = MockAnswerMatcher({});

      final service = DocxTextFirstParseService(
        regionizer: mockRegionizer,
        answerMatcher: mockMatcher,
      );

      final result = await service.parseDocxText(
        rawText: 'test text',
        sourceName: 'test',
      );
      // expectedCount = max(10, 21, 0, 0) = 21
      // actualCount = 10 (all clean, all assembled, all accepted)
      // completionRate = 10/21 ≈ 0.476 < 0.8, expectedCount ≥ 10 → blocked
      expect(result.blocked, isTrue);
      expect(result.warnings.any((w) => w.contains('解析完整率过低')), isTrue);
    });

    test('High loss rate triggers blocked result based on document signals',
        () async {
      // 1 region, but document signals say there are 10 questions.
      final regions = [
        TextQuestionRegion(
          number: 1,
          rawText: 'This is a long enough question text for Q1',
          startOffset: 0,
          endOffset: 5,
          kind: TextQuestionKind.unknown,
          health: RegionHealth.clean,
        )
      ];

      final mockRegionizer =
          MockRegionizer(regions, overrideMaxQuestionNumberDetected: 1);
      final mockMatcher = MockAnswerMatcher({});

      final service = DocxTextFirstParseService(
        regionizer: mockRegionizer,
        answerMatcher: mockMatcher,
      );

      final result = await service.parseDocxText(
          rawText: 'test text',
          sourceName: 'test',
          documentSignals: const DocumentSignals(questionMarkerCount: 10));
      expect(result.blocked, isTrue);
      expect(result.warnings.any((w) => w.contains('解析完整率过低')), isTrue);
      expect(result.questions.length, 1);
    });

    test('Valid parse passes quality gate and is not blocked', () async {
      final regions = List.generate(
          5,
          (i) => TextQuestionRegion(
                number: i + 1,
                rawText: 'This is a long enough question text for Q${i + 1}',
                startOffset: i * 10,
                endOffset: i * 10 + 5,
                kind: TextQuestionKind.subjective,
                health: RegionHealth.clean,
              ));

      final mockRegionizer = MockRegionizer(regions);
      final mockMatcher = MockAnswerMatcher({});

      final service = DocxTextFirstParseService(
        regionizer: mockRegionizer,
        answerMatcher: mockMatcher,
      );

      final result = await service.parseDocxText(
          rawText: 'test text',
          sourceName: 'test',
          documentSignals: const DocumentSignals(questionMarkerCount: 5));
      expect(result.blocked, isFalse);
      expect(result.warnings, isEmpty);
      expect(result.questions.length, 5);
    });
  });
}
