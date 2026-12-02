import 'answer_completion_screen.dart';
import '../dependencies/answer_completion_dependencies_scope.dart';
import 'package:flutter/material.dart';
import 'practice_page.dart';
import 'batch_practice_page.dart';
import '../../application/practice/batch_practice.dart';
import '../../application/practice/practice_origin.dart';
import '../../application/study_activity/study_activity_contracts.dart';
import '../../domain/study_activity/study_activity_values.dart';
import '../study_activity/study_activity_route_binding.dart';
import 'question_list_screen.dart';
import '../../application/questions/question_list_query_port.dart';
import '../../application/questions/question_mutation_command.dart';
import '../../application/questions/question_bank_mutation_command.dart';
import '../dependencies/practice_command_dependencies.dart';
import '../../application/safe_write/typed_answer_command.dart';
import '../home/today_visual_theme.dart';
import '../theme/design_tokens.dart';

class BankDetailScreen extends StatefulWidget {
  final String bankName;
  final QuestionListQueryPort? questionListQuery;
  final QuestionMutationPersistencePort? questionMutationPersistence;
  final TypedAnswerPersistencePort? typedAnswerPersistence;
  final QuestionBankMutationPersistencePort? questionBankMutationPersistence;

  @visibleForTesting
  final QuestionBankMutationCommand? questionBankMutation;

  /// Assembled practice mutation commands, forwarded to the practice page.
  final PracticeCommandDependencies? practiceCommands;

  const BankDetailScreen({
    super.key,
    required this.bankName,
    this.questionListQuery,
    this.questionMutationPersistence,
    this.typedAnswerPersistence,
    this.questionBankMutationPersistence,
    this.questionBankMutation,
    this.practiceCommands,
  });

  @override
  State<BankDetailScreen> createState() => _BankDetailScreenState();
}

class _BankDetailScreenState extends State<BankDetailScreen>
    with WidgetsBindingObserver {
  bool _practiceOpen = false;
  int _queryGeneration = 0;
  List<BatchPracticeSummary> _unfinished = const [];
  bool _summaryFailed = false;

  Future<void> _queryUnfinished() async {
    final generation = ++_queryGeneration;
    final command = widget.practiceCommands?.batch;
    if (command == null) return;
    try {
      final rounds = await command.listUnfinished(widget.bankName);
      if (!mounted || generation != _queryGeneration) return;
      setState(() {
        _unfinished = rounds;
        _summaryFailed = false;
      });
    } catch (_) {
      if (!mounted || generation != _queryGeneration) return;
      setState(() {
        _unfinished = const [];
        _summaryFailed = true;
      });
    }
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _queryUnfinished();
  }

  @override
  void didUpdateWidget(BankDetailScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.bankName != widget.bankName ||
        oldWidget.practiceCommands?.batch != widget.practiceCommands?.batch) {
      _unfinished = const [];
      _summaryFailed = false;
      _queryUnfinished();
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed && !_practiceOpen) {
      _queryUnfinished();
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  QuestionBankMutationCommand get _questionBankMutation =>
      widget.questionBankMutation ??
      QuestionBankMutationCommand(_requireQuestionBankMutationPersistence);

  QuestionBankMutationPersistencePort
      get _requireQuestionBankMutationPersistence {
    final port = widget.questionBankMutationPersistence;
    if (port == null) {
      throw StateError('Question-bank mutation dependency is not configured.');
    }
    return port;
  }

  Future<void> _startPractice(BuildContext context, int? filterType,
      {String? resumeId}) async {
    if (_practiceOpen) return;
    final bank = widget.bankName;
    final commands = widget.practiceCommands;
    _practiceOpen = true;
    try {
      final batchCommand = commands?.batch;
      final origin = PracticeOrigin.bank(bank, filterType);
      if (batchCommand != null &&
          (resumeId != null || commands?.immediate != null)) {
        final session = resumeId == null
            ? await batchCommand.openFormal(origin, bank: bank)
            : await batchCommand.unfinished(origin, id: resumeId);
        if (!context.mounted) return;
        if (session == null) {
          ScaffoldMessenger.of(context)
              .showSnackBar(const SnackBar(content: Text('该轮练习已结束、被替换或清除。')));
          return;
        }
        final result = await Navigator.of(context).push<bool>(MaterialPageRoute(
            builder: (_) => BatchPracticePage(
                bankName: bank,
                filterType: filterType,
                initialSession: session,
                practiceCommands: commands,
                studyActivity: StudyActivityRouteDescriptor(
                    scene: StudyActivityScene.ordinaryPractice,
                    context: StudyActivityContext(bankName: bank)),
                command: batchCommand)));
        if (result == false && context.mounted && widget.bankName == bank) {
          ScaffoldMessenger.of(context)
              .showSnackBar(const SnackBar(content: Text('该轮练习已结束、被替换或清除。')));
        }
      } else {
        await Navigator.of(context).push<void>(MaterialPageRoute(
            builder: (_) => PracticePage(
                  bankImmediatePractice: true,
                  studyActivity: StudyActivityRouteDescriptor(
                      scene: StudyActivityScene.ordinaryPractice,
                      context: StudyActivityContext(bankName: bank)),
                  bankName: bank,
                  filterType: filterType,
                  practiceCommands: commands,
                )));
      }
    } on BatchPracticeEmpty {
      if (context.mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(const SnackBar(content: Text('当前没有可练习的题目')));
      }
    } catch (_) {
      if (context.mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(const SnackBar(content: Text('练习准备暂不可用，请重试')));
      }
    } finally {
      _practiceOpen = false;
      if (mounted) await _queryUnfinished();
    }
  }

  Widget _resumeCard(BuildContext context, BatchPracticeSummary round) {
    final filter = switch (round.filterType) {
      -1 => '全类型',
      0 => '选择题',
      1 => '多选题',
      2 => '填空题',
      3 => '简答题',
      _ => throw StateError('未知练习题型'),
    };
    final reviewing = round.phase == BatchPracticePhase.review;
    final valid = round.total - round.invalid;
    final progress = switch (round.phase) {
      BatchPracticePhase.answering when valid == 0 => '没有有效题目',
      BatchPracticePhase.answering => '已保存作答 ${round.answered} / $valid 题',
      _ when round.pending == 0 => '待处理 0 题，可确认结算',
      _ => '待处理 ${round.pending} 题',
    };
    return _BankDetailActionCard(
        key: ValueKey('bank-resume-${round.id}'),
        icon: reviewing ? Icons.fact_check_outlined : Icons.edit_note,
        title: '$filter · ${reviewing ? '继续审阅' : '继续作答'}',
        subtitle: round.invalid == 0
            ? progress
            : '$progress · 已失效 ${round.invalid} 题',
        onTap: () => _startPractice(
            context, round.filterType == -1 ? null : round.filterType,
            resumeId: round.id));
  }

  void _confirmDelete(BuildContext context) {
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('删除题库'),
        content: Text('将永久删除题库「${widget.bankName}」中的 Questions 及允许级联的题目状态和复习数据；'
            'AnswerAttempt 历史作答记录保留。LibraryFile、ParsedArtifact、Project、'
            'ExamPaper 不会被级联删除；如有 ExamPaper 引用，删除会被阻止。'
            '此操作不可撤销。\n\n建议先导出 B0 备份。'),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx), child: const Text('取消')),
          TextButton(
            onPressed: () async {
              Navigator.pop(ctx);
              try {
                await _questionBankMutation.deleteQuestionBank(widget.bankName);
                if (!context.mounted) return;
                ScaffoldMessenger.of(context)
                    .showSnackBar(const SnackBar(content: Text('题库已删除')));
                Navigator.pop(context);
              } catch (_) {
                if (!context.mounted) return;
                ScaffoldMessenger.of(context).showSnackBar(
                    const SnackBar(content: Text('删除题库失败，请稍后重试')));
              }
            },
            child: const Text('彻底删除',
                style: TextStyle(
                    color: Colors.redAccent, fontWeight: FontWeight.bold)),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) => Theme(
      data: todayVisualTheme(Theme.of(context)),
      child: Builder(builder: _page));

  Widget _page(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final answerCompletion = AnswerCompletionDependenciesScope.maybeOf(context);
    return Scaffold(
        appBar: AppBar(
            leading: const BackButton(),
            backgroundColor: Colors.transparent,
            scrolledUnderElevation: 0,
            actions: [
              PopupMenuButton<String>(
                  key: const ValueKey('bank-detail-menu'),
                  tooltip: '更多操作',
                  icon: const Icon(Icons.more_vert_rounded),
                  onSelected: (_) => _confirmDelete(context),
                  itemBuilder: (_) => [
                        PopupMenuItem(
                            value: 'delete',
                            child: Text('删除题库',
                                style: TextStyle(color: colors.error)))
                      ])
            ]),
        body: Align(
            alignment: Alignment.topCenter,
            child: ConstrainedBox(
                constraints: const BoxConstraints(
                    maxWidth: DesignTokens.contentMaxWidth),
                child: SingleChildScrollView(
                    padding: const EdgeInsets.fromLTRB(16, 0, 16, 32),
                    child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          _BankDetailHeader(bankName: widget.bankName),
                          if (_summaryFailed)
                            TextButton.icon(
                                onPressed: _queryUnfinished,
                                icon: const Icon(Icons.refresh),
                                label: const Text('重新读取未完成练习')),
                          if (_unfinished.isNotEmpty) ...[
                            Text('未完成的集中答题',
                                style: Theme.of(context).textTheme.titleLarge),
                            const SizedBox(height: 12),
                            for (final round in _unfinished)
                              _resumeCard(context, round),
                            const SizedBox(height: DesignTokens.sectionGap),
                          ],
                          const _BankDetailSection(
                              title: '开始练习', subtitle: '智能规划，高效提升'),
                          _BankDetailActionCard(
                              key: const ValueKey('bank-practice-all'),
                              prominent: true,
                              icon: Icons.track_changes_rounded,
                              title: '全类型自适应复习',
                              subtitle: '按全局练习设置开始或继续',
                              onTap: () => _startPractice(context, null)),
                          const SizedBox(height: DesignTokens.sectionGap),
                          const _BankDetailSection(
                              title: '专项练习', subtitle: '针对性突破，夯实每一类题型'),
                          _BankDetailActionCard(
                              key: const ValueKey('bank-practice-choice'),
                              icon: Icons.assignment_outlined,
                              title: '选择题专项',
                              subtitle: '单选多选集中突破',
                              onTap: () => _startPractice(context, 0)),
                          _BankDetailActionCard(
                              key: const ValueKey('bank-practice-fill'),
                              icon: Icons.edit_outlined,
                              title: '填空题专项',
                              subtitle: '精准记忆，不留死角',
                              onTap: () => _startPractice(context, 2)),
                          _BankDetailActionCard(
                              key: const ValueKey('bank-practice-short'),
                              icon: Icons.draw_outlined,
                              title: '简答题专项',
                              subtitle: '主观题深度思考',
                              onTap: () => _startPractice(context, 3)),
                          const SizedBox(height: DesignTokens.sectionGap),
                          const _BankDetailSection(
                              title: '题库管理', subtitle: '管理题库内容，完善你的学习资料'),
                          _BankDetailActionCard(
                              key: const ValueKey('bank-browse'),
                              icon: Icons.menu_book_outlined,
                              title: '浏览题库内容',
                              subtitle: '上帝视角查看所有题目与解析',
                              onTap: () => Navigator.push(
                                  context,
                                  MaterialPageRoute(
                                      builder: (_) => QuestionListScreen(
                                          bankName: widget.bankName,
                                          questionListQuery:
                                              widget.questionListQuery,
                                          questionMutationPersistence: widget
                                              .questionMutationPersistence,
                                          typedAnswerPersistence:
                                              widget.typedAnswerPersistence)))),
                          if (answerCompletion != null)
                            _BankDetailActionCard(
                                key: const ValueKey('bank-answer-completion'),
                                icon: Icons.layers_outlined,
                                title: '补充答案',
                                subtitle: '查看待补答案的题组与未分组题目',
                                onTap: () => Navigator.push(
                                    context,
                                    MaterialPageRoute<void>(
                                        builder: (_) => AnswerCompletionScreen(
                                            bankName: widget.bankName)))),
                        ])))));
  }
}

class _BankDetailHeader extends StatelessWidget {
  const _BankDetailHeader({required this.bankName});
  final String bankName;
  @override
  Widget build(BuildContext context) =>
      LayoutBuilder(builder: (context, constraints) {
        final colors = Theme.of(context).colorScheme;
        final decorate = constraints.maxWidth >= 300 &&
            MediaQuery.textScalerOf(context).scale(14) < 21;
        final artWidth = constraints.maxWidth >= 500 ? 160.0 : 120.0;
        return SizedBox(
            width: double.infinity,
            child: Stack(children: [
              if (decorate)
                Positioned(
                    right: 0,
                    top: 0,
                    child: IgnorePointer(
                        child: ExcludeSemantics(
                            child: Opacity(
                                opacity: .28,
                                child: Image.asset(
                                    'assets/images/today/paper-pencil.png',
                                    width: artWidth,
                                    height: 112,
                                    fit: BoxFit.contain,
                                    cacheWidth: 320))))),
              Padding(
                  padding: EdgeInsets.only(
                      top: 12, bottom: 32, right: decorate ? artWidth - 12 : 0),
                  child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(bankName,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: Theme.of(context)
                                .textTheme
                                .headlineLarge
                                ?.copyWith(fontWeight: FontWeight.w800)),
                        const SizedBox(height: 8),
                        Text('选择适合自己的训练方式',
                            style: Theme.of(context)
                                .textTheme
                                .bodyMedium
                                ?.copyWith(color: colors.onSurfaceVariant)),
                      ])),
            ]));
      });
}

class _BankDetailSection extends StatelessWidget {
  const _BankDetailSection({required this.title, required this.subtitle});
  final String title, subtitle;
  @override
  Widget build(BuildContext context) => Padding(
      padding: const EdgeInsets.only(left: 4, bottom: 14),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Text(title,
            style: Theme.of(context)
                .textTheme
                .titleLarge
                ?.copyWith(fontWeight: FontWeight.w700)),
        const SizedBox(height: 5),
        Text(subtitle,
            style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                color: Theme.of(context).colorScheme.onSurfaceVariant)),
      ]));
}

class _BankDetailActionCard extends StatelessWidget {
  const _BankDetailActionCard(
      {super.key,
      required this.icon,
      required this.title,
      required this.subtitle,
      required this.onTap,
      this.prominent = false});
  final IconData icon;
  final String title, subtitle;
  final VoidCallback onTap;
  final bool prominent;
  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final radius = BorderRadius.circular(DesignTokens.cardRadius + 6);
    return Card(
        elevation: 1,
        surfaceTintColor: Colors.transparent,
        shadowColor: colors.shadow.withValues(alpha: .06),
        margin: const EdgeInsets.only(bottom: 12),
        shape: RoundedRectangleBorder(
            borderRadius: radius,
            side:
                BorderSide(color: colors.outlineVariant.withValues(alpha: .6))),
        child: Semantics(
            button: true,
            child: InkWell(
                onTap: onTap,
                borderRadius: radius,
                child: Padding(
                    padding: EdgeInsets.symmetric(
                        horizontal: 18, vertical: prominent ? 20 : 14),
                    child: Row(children: [
                      Container(
                          width: prominent ? 54 : 44,
                          height: prominent ? 54 : 44,
                          decoration: BoxDecoration(
                              color: colors.surfaceContainerHighest,
                              borderRadius:
                                  BorderRadius.circular(prominent ? 27 : 14)),
                          child: ExcludeSemantics(
                              child: Icon(icon,
                                  size: prominent ? 30 : 26,
                                  color: colors.onSurface))),
                      const SizedBox(width: 16),
                      Expanded(
                          child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                            Text(title,
                                style: Theme.of(context)
                                    .textTheme
                                    .titleMedium
                                    ?.copyWith(fontWeight: FontWeight.w700)),
                            const SizedBox(height: 5),
                            Text(subtitle,
                                style: Theme.of(context)
                                    .textTheme
                                    .bodySmall
                                    ?.copyWith(
                                        color: colors.onSurfaceVariant,
                                        height: 1.5)),
                          ])),
                      const SizedBox(width: 8),
                      Icon(Icons.chevron_right_rounded,
                          color: colors.onSurfaceVariant),
                    ])))));
  }
}
