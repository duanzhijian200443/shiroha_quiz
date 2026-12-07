import 'package:flutter/foundation.dart';

import 'answer_block_matcher.dart';
import 'import_quality_gate.dart';
import '../../application/import/import_advanced_preferences.dart';
import 'import_question_field_policy.dart';
import 'local_question_assembler.dart';
import 'single_question_repair_service.dart';
import 'text_question_region.dart';
import 'text_question_regionizer.dart';
import 'document_signals.dart';

class DocxTextFirstParseResult {
  const DocxTextFirstParseResult({
    required this.questions,
    required this.warnings,
    required this.diagnostics,
    required this.blocked,
  });

  final List<Map<String, dynamic>> questions;
  final List<String> warnings;
  final Map<String, dynamic> diagnostics;
  final bool blocked;
}

class DocxTextFirstParseService {
  const DocxTextFirstParseService({
    AnswerBlockMatcher answerMatcher = const AnswerBlockMatcher(),
    TextQuestionRegionizer regionizer = const TextQuestionRegionizer(),
    LocalQuestionAssembler assembler = const LocalQuestionAssembler(),
    SingleQuestionRepairService repairService =
        const SingleQuestionRepairService(),
    ImportQualityGate qualityGate = const ImportQualityGate(),
    ImportAdvancedPreferencesLoader? importPreferencesLoader,
  })  : _answerMatcher = answerMatcher,
        _regionizer = regionizer,
        _assembler = assembler,
        _repairService = repairService,
        _qualityGate = qualityGate,
        _importPreferencesLoader = importPreferencesLoader;

  final AnswerBlockMatcher _answerMatcher;
  final TextQuestionRegionizer _regionizer;
  final LocalQuestionAssembler _assembler;
  final SingleQuestionRepairService _repairService;
  final ImportQualityGate _qualityGate;
  final ImportAdvancedPreferencesLoader? _importPreferencesLoader;

  Future<DocxTextFirstParseResult> parseDocxText({
    required String rawText,
    required String sourceName,
    String? taskId,
    DocumentSignals? documentSignals,
    ExplanationRetentionMode explanationRetentionMode =
        ExplanationRetentionMode.subjectiveOnly,
  }) async {
    final preferencesLoader = _importPreferencesLoader;
    var importPreferences = ImportAdvancedPreferences.defaults;
    var repairPreferenceLoadFailed = false;
    if (preferencesLoader != null) {
      try {
        importPreferences = await preferencesLoader();
      } catch (_) {
        importPreferences = ImportAdvancedPreferences.defaults.copyWith(
          aiRepairEnabled: false,
        );
        repairPreferenceLoadFailed = true;
      }
    }
    debugPrint('🧱 [DOCX Text-First] 启动确定性结构解析: $sourceName');
    debugPrint('🧱 [DOCX Text-First] rawTextLength=${rawText.length}');

    final diagnostics = <String, dynamic>{
      'sourceName': sourceName,
      'rawTextLength': rawText.length,
      'rawTextLineCount': rawText.split('\n').length,
      'rawTextPreview':
          rawText.length > 8000 ? rawText.substring(0, 8000) : rawText,
      'repairPreferenceLoadFailed': repairPreferenceLoadFailed,
    };

    final localSections = <DocxLocalSection>[];
    final explanations = <int, String>{};
    final answerSplit = _answerMatcher.splitAnswerBlock(rawText,
        localSections: localSections, explanations: explanations);

    final regionResult = _regionizer.split(
        answerSplit.questionBodyText, answerSplit.answers,
        localSections: localSections);

    diagnostics['regionizer'] = regionResult.diagnostics;
    diagnostics['answerCount'] = answerSplit.answers.length;

    final maxQuestionNumberDetected =
        (regionResult.diagnostics['maxQuestionNumberDetected'] as int?) ?? 0;

    debugPrint(
      '🧱 [DOCX Text-First] regions=${regionResult.regions.length}, '
      'answers=${answerSplit.answers.length}, '
      'maxNo=$maxQuestionNumberDetected',
    );

    if (regionResult.regions.isEmpty) {
      final gate = _qualityGate.evaluateDocx(
        ImportQualityGateInput(
          regionCount: 0,
          actualQuestionCount: 0,
          maxQuestionNumberDetected: maxQuestionNumberDetected,
          answerCount: answerSplit.answers.length,
          documentSignals: documentSignals,
          criticalDiagnostics: const [],
        ),
      );

      diagnostics['qualityGate'] = gate.diagnostics;

      return DocxTextFirstParseResult(
        questions: const [],
        warnings: gate.warnings,
        diagnostics: diagnostics,
        blocked: true,
      );
    }

    final questionsByNumber = <int, Map<String, dynamic>>{};
    final criticalDiagnostics = <String>[];
    var repairCount = 0;
    var repairSkippedByPreferenceCount = 0;
    var rejectedCount = 0;

    for (final region in regionResult.regions) {
      final answer = answerSplit.answers[region.number];

      final sourceNotes = [region.localExplanation, explanations[region.number]]
          .whereType<String>()
          .where((text) => text.isNotEmpty)
          .join('\n');
      final enrichedRegion =
          region.copyWith(answerText: answer, localExplanation: sourceNotes);

      var assembly = _assembler.assemble(enrichedRegion);
      final sourceAnswer =
          assembly.question['standard_answer']?.toString() ?? '';
      final sourceExplanation =
          assembly.question['explanation']?.toString() ?? '';
      final rawExplanation = assembly.question['raw_explanation']?.toString();

      if (assembly.rejected) {
        rejectedCount++;
        criticalDiagnostics.add('region_${region.number}_rejected');
        continue;
      }

      if (assembly.repairRecommended) {
        if (importPreferences.effectiveQuestionStructureRepairEnabled) {
          repairCount++;
          assembly = await _repairService.repair(
            region: enrichedRegion,
            localResult: assembly,
            requireAnswer: sourceAnswer.trim().isNotEmpty,
            explanationRetentionMode: explanationRetentionMode,
          );
        } else {
          repairSkippedByPreferenceCount++;
        }
      }

      final questionNumber = _readQuestionNumber(assembly.question);
      if (questionNumber == null) {
        criticalDiagnostics
            .add('region_${region.number}_missing_question_number');
        continue;
      }

      if (questionNumber != region.number) {
        criticalDiagnostics.add('region_${region.number}_number_mismatch');
        continue;
      }

      final existing = questionsByNumber[questionNumber];
      if (existing == null ||
          _contentLength(assembly.question) > _contentLength(existing)) {
        // Review identity and source-number metadata use the legacy q_num key.
        final sourceOwned = <String, dynamic>{
          ...assembly.question,
          'q_num': questionNumber.toString(),
          'standard_answer': sourceAnswer,
          'explanation': sourceExplanation,
          'raw_explanation': rawExplanation,
          docxSectionFieldsV1Key: true,
        }..remove('answer');
        questionsByNumber[questionNumber] = const ImportQuestionFieldPolicy()
            .applyToMap(sourceOwned, mode: explanationRetentionMode);
      }
    }

    final questions = questionsByNumber.values.toList()
      ..sort((a, b) {
        final ai = _readQuestionNumber(a) ?? 0;
        final bi = _readQuestionNumber(b) ?? 0;
        return ai.compareTo(bi);
      });

    final gate = _qualityGate.evaluateDocx(
      ImportQualityGateInput(
        regionCount: regionResult.regions.length,
        actualQuestionCount: questions.length,
        maxQuestionNumberDetected: maxQuestionNumberDetected,
        answerCount: answerSplit.answers.length,
        documentSignals: documentSignals,
        criticalDiagnostics: criticalDiagnostics,
      ),
    );

    diagnostics['assembly'] = {
      'questionCount': questions.length,
      'repairCount': repairCount,
      'repairSkippedByPreferenceCount': repairSkippedByPreferenceCount,
      'rejectedCount': rejectedCount,
      'criticalDiagnostics': criticalDiagnostics,
    };

    diagnostics['qualityGate'] = gate.diagnostics;

    debugPrint(
      '🧱 [DOCX Text-First] assembled=${questions.length}, '
      'repair=$repairCount, rejected=$rejectedCount, '
      'blocked=${gate.blocked}, severity=${gate.severity}',
    );

    return DocxTextFirstParseResult(
      questions: questions,
      warnings: gate.warnings,
      diagnostics: diagnostics,
      blocked: gate.blocked,
    );
  }

  int? _readQuestionNumber(Map<String, dynamic> question) {
    final value = question['question_number'] ?? question['number'];
    if (value is int) return value;
    if (value is num) return value.toInt();
    if (value is String) return int.tryParse(value.trim());
    return null;
  }

  int _contentLength(Map<String, dynamic> question) {
    return question['content']?.toString().trim().length ?? 0;
  }
}
