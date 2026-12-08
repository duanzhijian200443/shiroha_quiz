import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../application/conversations/conversation_repository.dart';
import '../../application/questions/question_list_query_port.dart';
import '../../application/u1_workspace/u1_workspace_dtos.dart';
import '../../domain/conversations/conversation.dart';
import '../../domain/conversations/conversation_message.dart';
import '../dependencies/practice_command_dependencies.dart';
import '../theme/app_theme.dart';
import '../theme/shiroha_theme_tokens.dart';
import 'assistant_content_renderer.dart';
import 'assistant_tail_anchor.dart';
import 'assistant_artifact_cards.dart';
import 'conversation_controller.dart';
import 'global_sidebar.dart';
import 'learning_spaces_screen.dart';
import 'workspace_controller.dart';
import 'workspace_pages.dart';
import '../generated_question/generated_proposal_inbox_screen.dart';

@immutable
class AssistantComposerPrefillRequest {
  const AssistantComposerPrefillRequest({
    required this.epoch,
    required this.text,
  });

  final int epoch;
  final String text;
}

class AssistantComposerPrefillScope extends InheritedWidget {
  const AssistantComposerPrefillScope({
    super.key,
    required this.request,
    required this.onConsumed,
    required super.child,
  });

  final AssistantComposerPrefillRequest? request;
  final ValueChanged<int> onConsumed;

  static AssistantComposerPrefillScope? maybeOf(BuildContext context) {
    return context
        .dependOnInheritedWidgetOfExactType<AssistantComposerPrefillScope>();
  }

  @override
  bool updateShouldNotify(AssistantComposerPrefillScope oldWidget) {
    return request?.epoch != oldWidget.request?.epoch;
  }
}

class AssistantGlobalDrawerScope extends InheritedWidget {
  const AssistantGlobalDrawerScope({
    super.key,
    required this.registerDrawer,
    required this.unregisterDrawer,
    required this.openDrawer,
    required super.child,
  });

  final void Function(Object owner, WidgetBuilder drawerBuilder) registerDrawer;
  final ValueChanged<Object> unregisterDrawer;
  final VoidCallback openDrawer;

  static AssistantGlobalDrawerScope? maybeOf(BuildContext context) {
    return context
        .dependOnInheritedWidgetOfExactType<AssistantGlobalDrawerScope>();
  }

  @override
  bool updateShouldNotify(AssistantGlobalDrawerScope oldWidget) => false;
}

/// Shiroha conversation presentation backed by the C0 application boundary.
class AssistantScreen extends StatefulWidget {
  const AssistantScreen({
    super.key,
    required this.spacesController,
    required this.fileController,
    required this.conversationController,
    this.showGlobalMenu = true,
    this.practiceCommands,
    this.questionListQuery,
  });

  @visibleForTesting
  static VoidCallback? debugOnMessageItemCreated;

  final LearningSpacesController spacesController;
  final FileLibraryController fileController;
  final ConversationController conversationController;
  final bool showGlobalMenu;

  /// Forwarded to learning spaces so the data-center practice entry stays
  /// wired; assembled at the composition root.
  final PracticeCommandDependencies? practiceCommands;
  final QuestionListQueryPort? questionListQuery;

  @override
  State<AssistantScreen> createState() => _AssistantScreenState();
}

class _AssistantScreenState extends State<AssistantScreen> {
  static const double _nearBottomThreshold = 120;
  static const String _manageSpacesSelection = '__manage_spaces__';

  TextEditingController get _composerController =>
      widget.conversationController.composer;
  final ScrollController _messageScrollController = ScrollController();
  bool _followLatest = true;
  bool _scrollScheduled = false;
  int _scrollGeneration = 0;
  String? _scrollConversationId;
  int _lastComposerPrefillEpoch = 0;
  int? _drawerHistoryNavigation;
  AssistantGlobalDrawerScope? _globalDrawer;

  @override
  void initState() {
    super.initState();
    _scrollConversationId =
        widget.conversationController.activeThread?.conversation.conversationId;
    widget.conversationController.addListener(_handleConversationChanged);
    widget.conversationController.streamingTextChanges
        .addListener(_handleConversationChanged);
    _scheduleScrollToLatest();
  }

  @override
  void didUpdateWidget(covariant AssistantScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.showGlobalMenu != widget.showGlobalMenu ||
        oldWidget.spacesController != widget.spacesController ||
        oldWidget.fileController != widget.fileController ||
        oldWidget.conversationController != widget.conversationController) {
      _scheduleGlobalDrawerRegistration(_globalDrawer);
    }
    if (oldWidget.conversationController == widget.conversationController) {
      return;
    }
    oldWidget.conversationController.removeListener(
      _handleConversationChanged,
    );
    oldWidget.conversationController.streamingTextChanges
        .removeListener(_handleConversationChanged);
    widget.conversationController.addListener(_handleConversationChanged);
    widget.conversationController.streamingTextChanges
        .addListener(_handleConversationChanged);
    _scrollConversationId =
        widget.conversationController.activeThread?.conversation.conversationId;
    _scrollGeneration++;
    _scrollScheduled = false;
    _followLatest = true;
    _scheduleScrollToLatest();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (ModalRoute.isCurrentOf(context) == false) {
      _drawerHistoryNavigation = null;
    }
    final prefillScope = AssistantComposerPrefillScope.maybeOf(context);
    final globalDrawer = AssistantGlobalDrawerScope.maybeOf(context);
    if (!identical(globalDrawer, _globalDrawer)) {
      _globalDrawer = globalDrawer;
      _scheduleGlobalDrawerRegistration(globalDrawer);
    }
    final request = prefillScope?.request;
    if (request == null || request.epoch <= _lastComposerPrefillEpoch) return;
    _lastComposerPrefillEpoch = request.epoch;
    final onConsumed = prefillScope!.onConsumed;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      onConsumed(request.epoch);
    });
    if (_composerController.text.trim().isNotEmpty) return;
    _composerController
      ..text = request.text
      ..selection = TextSelection.collapsed(offset: request.text.length);
  }

  void _scheduleGlobalDrawerRegistration(
    AssistantGlobalDrawerScope? globalDrawer,
  ) {
    if (globalDrawer == null || !widget.showGlobalMenu) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !identical(_globalDrawer, globalDrawer)) return;
      globalDrawer.registerDrawer(this, _buildGlobalDrawer);
    });
  }

  // MainScreen can rebuild for a new width before this retained child receives
  // showGlobalMenu. A registered builder must remain valid during that frame.
  Widget _buildGlobalDrawer(BuildContext _) => _buildDrawerContent();

  String get _currentSpace {
    final scope = widget.conversationController.currentScope;
    if (scope.kind == ConversationScopeKind.global) return '全部资料';
    final projectId = scope.projectId;
    if (projectId == null) return '原学习空间已删除';
    for (final space in widget.spacesController.spaces) {
      if (space.projectId == projectId) return space.displayName;
    }
    return '学习空间不可用';
  }

  @override
  void dispose() {
    final globalDrawer = _globalDrawer;
    if (globalDrawer != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        globalDrawer.unregisterDrawer(this);
      });
    }
    widget.conversationController.removeListener(_handleConversationChanged);
    widget.conversationController.streamingTextChanges
        .removeListener(_handleConversationChanged);
    _messageScrollController.dispose();
    super.dispose();
  }

  void _handleConversationChanged() {
    final conversationId =
        widget.conversationController.activeThread?.conversation.conversationId;
    if (_scrollConversationId != conversationId) {
      _scrollConversationId = conversationId;
      _scrollGeneration++;
      _scrollScheduled = false;
      _followLatest = true;
    }
    if (_followLatest) _scheduleScrollToLatest();
  }

  bool _handleUserScroll(UserScrollNotification notification) {
    _followLatest = notification.metrics.extentBefore <= _nearBottomThreshold;
    return false;
  }

  void _scheduleScrollToLatest({bool force = false}) {
    if (force) _followLatest = true;
    if (_scrollScheduled) return;
    _scrollScheduled = true;
    final controller = widget.conversationController;
    final conversationId = controller.activeThread?.conversation.conversationId;
    final generation = _scrollGeneration;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || generation != _scrollGeneration) return;
      _scrollScheduled = false;
      if (!mounted ||
          widget.conversationController != controller ||
          controller.activeThread?.conversation.conversationId !=
              conversationId ||
          !_followLatest ||
          !_messageScrollController.hasClients) {
        return;
      }
      final position = _messageScrollController.position;
      if (position.pixels == position.minScrollExtent) return;
      position.jumpTo(position.minScrollExtent);
    });
  }

  void _feedback(String message) {
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message)));
  }

  void _startNewConversation() {
    if (!widget.conversationController.startNew()) return;
    if (widget.showGlobalMenu) Navigator.maybePop(context);
  }

  Future<void> _openConversation(String conversationId) async {
    if (widget.showGlobalMenu) Navigator.pop(context);
    // Closing this drawer ends its previous navigation. The history tap starts
    // a new intent that can still be interrupted by leaving the Assistant.
    final spaces = widget.spacesController;
    final conversations = widget.conversationController;
    final intent = _drawerHistoryNavigation = spaces.beginNavigation();
    final route = ModalRoute.of(context);
    bool canOpen() =>
        mounted &&
        _drawerHistoryNavigation == intent &&
        widget.conversationController == conversations &&
        spaces.ownsNavigation(intent) &&
        route?.isCurrent == true;
    final opened = await conversations.openConversation(
      conversationId,
      canOpen: canOpen,
    );
    if (opened && canOpen()) _scheduleScrollToLatest(force: true);
    if (_drawerHistoryNavigation == intent) _drawerHistoryNavigation = null;
  }

  void _drawerFeedback(String message) {
    Navigator.pop(context);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _feedback(message);
    });
  }

  void _pushFromDrawer(BuildContext drawerContext, Widget page) {
    final scaffold = Scaffold.of(drawerContext);
    if (!scaffold.isDrawerOpen) return;
    final navigator = Navigator.of(drawerContext);
    scaffold.closeDrawer();
    navigator.push(MaterialPageRoute<void>(builder: (_) => page));
  }

  Future<void> _showContextPicker() async {
    final controller = widget.conversationController;
    if (!controller.canChangeConversation || controller.isUpdatingAttachments) {
      return;
    }
    final selection = controller.selectionRevision;
    bool isCurrentSelection() =>
        widget.conversationController == controller &&
        controller.selectionRevision == selection &&
        controller.canChangeConversation;
    final refreshed = await controller.refreshAttachableFiles(onReadError: () {
      if (mounted && isCurrentSelection()) _feedback(conversationReadSafeError);
    });
    if (!mounted || !isCurrentSelection() || !refreshed) return;
    final fileId = await showModalBottomSheet<String>(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      builder: (_) => _FileContextPicker(controller: controller),
    );
    if (!mounted || fileId == null || !isCurrentSelection()) return;
    await controller.toggleFile(fileId);
  }

  Future<void> _showDraftSpacePicker() async {
    final currentProjectId = widget.conversationController.draftScope.projectId;
    final selected = await _pickSpaceScope(
      title: '选择资料范围',
      currentProjectId: currentProjectId,
    );
    if (!mounted || selected == null) return;
    if (selected == _manageSpacesSelection) {
      _openLearningSpaces();
      return;
    }
    widget.conversationController.selectDraftScope(
      selected.isEmpty
          ? ConversationScope.global()
          : ConversationScope.learningSpace(selected),
    );
  }

  Future<void> _showMoveSpacePicker() async {
    final controller = widget.conversationController;
    if (controller.hasActiveTurn || controller.isSending) {
      _feedback('请先停止当前生成');
      return;
    }
    if (controller.isUpdatingAttachments) {
      _feedback('请等待当前对话的附件更新完成');
      return;
    }
    if (controller.proposalActionPending ||
        controller.studyPlanActionPending ||
        controller.isMovingConversation) {
      return;
    }

    final currentScope = controller.currentScope;
    final currentProjectId = currentScope.projectId;
    final isUnavailable = currentScope.isUnavailableLearningSpace;

    final selected = await _pickSpaceScope(
      title: '移动对话',
      subtitle: isUnavailable ? '原学习空间已删除' : null,
      currentProjectId: currentProjectId,
    );

    if (!mounted || selected == null) return;
    if (selected == _manageSpacesSelection) {
      _openLearningSpaces();
      return;
    }

    final targetScope = selected.isEmpty
        ? ConversationScope.global()
        : ConversationScope.learningSpace(selected);

    if (targetScope == currentScope) {
      return;
    }

    final targetName = selected.isEmpty
        ? '全部资料'
        : widget.spacesController.spaces
                .where((s) => s.projectId == selected)
                .map((s) => s.displayName)
                .firstOrNull ??
            '学习空间';

    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        key: const ValueKey<String>('conv-move-confirmation-dialog'),
        title: const Text('移动对话？'),
        content: Text(
          '将此对话移动到「$targetName」。\n\n'
          '历史消息和已附加文件不会改变。\n'
          '之后 Shiroha 的回复和本地检索将使用新的对话范围。',
        ),
        actions: [
          TextButton(
            key: const ValueKey<String>('conv-move-dialog-cancel'),
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('取消'),
          ),
          FilledButton(
            key: const ValueKey<String>('conv-move-dialog-confirm'),
            onPressed: () => Navigator.pop(dialogContext, true),
            child: const Text('移动'),
          ),
        ],
      ),
    );

    if (confirmed != true || !mounted) return;

    final success = await controller.moveActiveConversation(targetScope);
    if (success && mounted) {
      _feedback('已移动到「$targetName」');
    }
  }

  Future<String?> _pickSpaceScope({
    required String title,
    required String? currentProjectId,
    String? subtitle,
  }) {
    return showModalBottomSheet<String>(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      builder: (sheetContext) => _SpaceScopePicker(
        title: title,
        subtitle: subtitle,
        spaces: widget.spacesController.spaces,
        currentProjectId: currentProjectId,
        manageSelection: _manageSpacesSelection,
      ),
    );
  }

  void _openLearningSpaces() {
    widget.spacesController.beginNavigation();
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => LearningSpacesScreen(
          controller: widget.spacesController,
          fileController: widget.fileController,
          onProjectDeleted:
              widget.conversationController.refreshAfterProjectDeleted,
          practiceCommands: widget.practiceCommands,
          questionListQuery: widget.questionListQuery,
        ),
      ),
    );
  }

  Future<void> _showSpacePicker() async {
    if (widget.conversationController.isDraft) {
      await _showDraftSpacePicker();
    } else {
      await _showMoveSpacePicker();
    }
  }

  Future<void> _createSpace() async {
    final intent = widget.spacesController.beginNavigation();
    final input = TextEditingController();
    final name = await showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('新建学习空间'),
        content: TextField(controller: input, autofocus: true),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, input.text.trim()),
            child: const Text('创建'),
          ),
        ],
      ),
    );
    input.dispose();
    if (name == null || name.isEmpty || !mounted) return;
    final created = await widget.spacesController.create(name);
    if (created != null &&
        mounted &&
        widget.spacesController.ownsNavigation(intent) &&
        widget.conversationController.isDraft) {
      widget.conversationController.selectDraftScope(
        ConversationScope.learningSpace(created.projectId),
      );
    }
  }

  Future<void> _openSpaceHome(
      BuildContext drawerContext, String projectId) async {
    final controller = widget.spacesController;
    final intent = controller.beginNavigation();
    final route = ModalRoute.of(drawerContext);
    await controller.openHome(
      projectId,
      navigation: intent,
      canOpen: () =>
          mounted &&
          drawerContext.mounted &&
          widget.showGlobalMenu &&
          route?.isCurrent == true &&
          Scaffold.of(drawerContext).isDrawerOpen,
      open: () => _pushFromDrawer(
        drawerContext,
        LearningSpaceHomeWorkspace(
          controller: controller,
          fileController: widget.fileController,
          projectId: projectId,
          onProjectDeleted:
              widget.conversationController.refreshAfterProjectDeleted,
        ),
      ),
    );
  }

  Future<void> _sendMessage() async {
    final content = _composerController.text;
    if (content.trim().isEmpty) {
      _feedback('先写下你想问 Shiroha 的问题');
      return;
    }
    final controller = widget.conversationController;
    final selection = controller.selectionRevision;
    final saved = await controller.send(content);
    if (mounted &&
        saved &&
        controller == widget.conversationController &&
        controller.selectionRevision == selection) {
      _scheduleScrollToLatest(force: true);
    }
  }

  Drawer? _buildDrawer() {
    if (!widget.showGlobalMenu) return null;
    return _buildDrawerContent();
  }

  Drawer _buildDrawerContent() {
    return Drawer(child: Builder(builder: _buildDrawerSidebar));
  }

  Widget _buildDrawerSidebar(BuildContext drawerContext) {
    return GlobalSidebar(
      controller: widget.spacesController,
      conversationController: widget.conversationController,
      onNewConversation: _startNewConversation,
      onOpenFileLibrary: () => _pushFromDrawer(
        drawerContext,
        FileLibraryWorkspace(controller: widget.fileController),
      ),
      onOpenLearningSpaces: () => _pushFromDrawer(
        drawerContext,
        LearningSpacesScreen(
          controller: widget.spacesController,
          fileController: widget.fileController,
          onProjectDeleted:
              widget.conversationController.refreshAfterProjectDeleted,
          practiceCommands: widget.practiceCommands,
          questionListQuery: widget.questionListQuery,
        ),
      ),
      onOpenMcp: () => _pushFromDrawer(
        drawerContext,
        McpWorkspace(projection: widget.spacesController.mcpProjection),
      ),
      onOpenConversation: _openConversation,
      onOpenSpaceHome: (projectId) => _openSpaceHome(drawerContext, projectId),
      onCreateSpace: _createSpace,
      onFeedback: _drawerFeedback,
      onClose: () => Scaffold.of(drawerContext).closeDrawer(),
    );
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: Listenable.merge(<Listenable>[
        widget.spacesController,
        widget.conversationController,
      ]),
      builder: (context, _) => _buildScaffold(context),
    );
  }

  Widget _buildScaffold(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final tokens = theme.extension<ShirohaThemeTokens>();
    final conversations = widget.conversationController;
    final globalDrawer = AssistantGlobalDrawerScope.maybeOf(context);
    return Scaffold(
      key: const ValueKey<String>('u1-ux0-assistant-shell'),
      backgroundColor: theme.scaffoldBackgroundColor,
      drawer: globalDrawer == null ? _buildDrawer() : null,
      onDrawerChanged: (open) {
        if (!open) widget.spacesController.beginNavigation();
      },
      drawerScrimColor: tokens?.assistantDrawerScrim,
      appBar: AppBar(
        backgroundColor: tokens?.assistantCanvasStart,
        automaticallyImplyLeading: false,
        toolbarHeight: 76,
        leading: widget.showGlobalMenu
            ? Builder(
                builder: (drawerContext) => IconButton(
                  key: const ValueKey<String>('u1-ux0-open-drawer'),
                  tooltip: '打开菜单',
                  icon: const Icon(Icons.menu_rounded),
                  onPressed: () {
                    final drawer = _buildDrawer();
                    if (globalDrawer != null && drawer != null) {
                      globalDrawer.registerDrawer(this, _buildGlobalDrawer);
                      globalDrawer.openDrawer();
                      return;
                    }
                    Scaffold.of(drawerContext).openDrawer();
                  },
                ),
              )
            : null,
        title: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Text(
              'Shiroha',
              style: TextStyle(fontSize: 20, fontWeight: FontWeight.w800),
            ),
            const SizedBox(height: 3),
            InkWell(
              key: const ValueKey<String>('u1-ux0-space-selector'),
              borderRadius: BorderRadius.circular(20),
              onTap:
                  conversations.isDraft && !conversations.canChangeConversation
                      ? null
                      : _showSpacePicker,
              child: Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                decoration: BoxDecoration(
                  color: colors.surfaceContainerHighest,
                  borderRadius: BorderRadius.circular(20),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      _currentSpace,
                      style: theme.textTheme.labelMedium?.copyWith(
                        color: colors.onSurfaceVariant,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const Icon(
                      Icons.keyboard_arrow_down_rounded,
                      size: 17,
                    ),
                  ],
                ),
              ),
            ),
          ],
        ),
        actions: [
          const GeneratedProposalWorkspaceAction(),
          IconButton(
            key: const ValueKey<String>('u1-ux0-new-conversation'),
            tooltip: '新对话',
            onPressed: conversations.canChangeConversation
                ? _startNewConversation
                : null,
            icon: const Icon(Icons.add_rounded),
          ),
          const SizedBox(width: 4),
        ],
      ),
      body: DecoratedBox(
        decoration: BoxDecoration(
          gradient: tokens == null
              ? null
              : LinearGradient(
                  begin: Alignment.topLeft,
                  end: Alignment.bottomRight,
                  colors: [
                    tokens.assistantCanvasStart,
                    tokens.assistantCanvasEnd,
                  ],
                ),
        ),
        child: SafeArea(
          top: false,
          child: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 760),
              child: Column(
                children: [
                  Expanded(child: _buildConversationContent(theme)),
                  _Composer(
                    controller: _composerController,
                    selectedFiles: conversations.selectedFiles,
                    isSending: conversations.isSending ||
                        conversations.isMovingConversation,
                    hasActiveTurn: conversations.hasActiveTurn,
                    updatingAttachments: conversations.isUpdatingAttachments,
                    retrievalApproved:
                        conversations.retrievalApprovedForNextTurn,
                    onRetrievalApprovalChanged:
                        conversations.setRetrievalApproval,
                    onAddContext: _showContextPicker,
                    onRemoveContext: (file) {
                      conversations.toggleFile(file.fileId);
                    },
                    onSend: _sendMessage,
                    onCancel: conversations.cancelActiveTurn,
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildConversationContent(ThemeData theme) {
    final controller = widget.conversationController;
    final active = controller.activeThread;
    final colors = theme.colorScheme;
    final failedDiagnosticId = controller.turnDiagnosticId;
    final diagnosticCopyText = controller.diagnosticCopyText;
    if (controller.isLoading && active == null) {
      return const Center(child: CircularProgressIndicator());
    }
    final messages = active?.messages ?? const <ConversationMessage>[];
    // Keep the newest two persisted messages next to the transient reply so its
    // successful projection is measured together, including replies taller
    // than the viewport. The rest of the history remains lazy.
    final historyCount = messages.length > 2 ? messages.length - 2 : 0;
    final header = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          active?.conversation.title ?? '今天想学什么？',
          textAlign: TextAlign.center,
          style: theme.textTheme.headlineSmall?.copyWith(
            fontWeight: FontWeight.w800,
          ),
        ),
        const SizedBox(height: 8),
        Text(
          active == null ? '从一个问题开始，或试试下面的建议' : '消息历史已保存到本地',
          textAlign: TextAlign.center,
          style: theme.textTheme.bodyMedium?.copyWith(
            color: colors.onSurfaceVariant,
          ),
        ),
        if (controller.currentScope.isUnavailableLearningSpace) ...[
          const SizedBox(height: 16),
          const _StatusCard(
            icon: Icons.warning_amber_rounded,
            message: '原学习空间已删除；历史仍可查看，但不能继续发送消息。',
          ),
        ],
        if (controller.errorMessage case final error?
            when controller.turnPhase != AssistantTurnPhase.failed &&
                controller.turnPhase != AssistantTurnPhase.cancelled) ...[
          const SizedBox(height: 16),
          _StatusCard(icon: Icons.error_outline, message: error),
        ],
        if (active == null) ...[
          const SizedBox(height: 24),
          _PromptCard(
            key: const ValueKey<String>('assistant-starter-wrong-questions'),
            icon: Icons.insights_outlined,
            text: '分析我最近的错题',
            description: '定位薄弱点与高频错题',
            accent: AppTheme.shirohaCyan,
            onTap: () => _composerController.text = '分析我最近的错题',
          ),
          const SizedBox(height: 12),
          _PromptCard(
            key: const ValueKey<String>('assistant-starter-review-plan'),
            icon: Icons.event_note_outlined,
            text: '帮我规划今天的复习',
            description: '基于到期复习安排重点',
            accent: AppTheme.warningAmber,
            onTap: () => _composerController.text = '帮我规划今天的复习',
          ),
        ] else ...[
          if (active.hasMoreBefore) ...[
            const SizedBox(height: 20),
            Center(
              child: TextButton(
                key: const ValueKey<String>('c0-load-older-messages'),
                onPressed: controller.isLoadingOlder
                    ? null
                    : controller.loadOlderMessages,
                child: Text(controller.isLoadingOlder ? '加载中…' : '加载更早消息'),
              ),
            ),
          ],
          const SizedBox(height: 20),
        ],
      ],
    );
    final tail = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (controller.transientAssistantText.isNotEmpty) ...[
          ListenableBuilder(
            listenable: controller.streamingTextChanges,
            builder: (context, _) => _TransientAssistantBubble(
              text: controller.transientAssistantText,
              isUnsaved: controller.turnPhase == AssistantTurnPhase.failed ||
                  controller.turnPhase == AssistantTurnPhase.cancelled,
            ),
          ),
          const SizedBox(height: 12),
        ],
        AssistantArtifactCards(controller: controller.artifacts),
        if (controller.turnStatusMessage case final status?) ...[
          _StatusCard(
            key: const ValueKey<String>('a0-agent-turn-status'),
            icon: _turnStatusIcon(controller.turnPhase),
            message: status,
          ),
          if (controller.turnPhase == AssistantTurnPhase.failed ||
              controller.turnPhase == AssistantTurnPhase.cancelled) ...[
            const SizedBox(height: 10),
            Wrap(
              alignment: WrapAlignment.center,
              spacing: 8,
              runSpacing: 8,
              children: [
                if (controller.canRetry)
                  FilledButton.icon(
                    key: const ValueKey<String>('a0-agent-retry'),
                    onPressed: controller.retryLastTurn,
                    icon: const Icon(Icons.refresh_rounded),
                    label: const Text('重试'),
                  ),
                if (controller.needsAgentSettings)
                  const Chip(
                    key: ValueKey<String>('a0-agent-settings-hint'),
                    avatar: Icon(Icons.settings_outlined, size: 18),
                    label: Text('请前往“我的 → AI 服务 → Shiroha Agent 设置”'),
                  ),
              ],
            ),
          ],
        ],
        if (controller.turnPhase == AssistantTurnPhase.failed &&
            failedDiagnosticId != null) ...[
          const SizedBox(height: 12),
          Text(
            '诊断编号：$failedDiagnosticId',
            key: const ValueKey<String>('a0-agent-diagnostic-id'),
            textAlign: TextAlign.center,
            style: const TextStyle(
              color: Colors.grey,
              fontSize: 12,
              fontFamily: 'monospace',
            ),
          ),
          if (diagnosticCopyText != null) ...[
            const SizedBox(height: 6),
            OutlinedButton.icon(
              key: const ValueKey<String>('a0-agent-copy-diagnostic'),
              onPressed: () => _copyDiagnostic(diagnosticCopyText),
              icon: const Icon(Icons.copy_rounded, size: 16),
              label: const Text('复制诊断信息'),
            ),
          ],
        ],
      ],
    );
    return LayoutBuilder(
      builder: (context, constraints) => Align(
        alignment: Alignment.topCenter,
        child: NotificationListener<UserScrollNotification>(
          onNotification: _handleUserScroll,
          child: CustomScrollView(
            key: const ValueKey<String>('u1-ux0-assistant-content'),
            controller: _messageScrollController,
            reverse: true,
            // Every message has at least 24px bubble padding + 12px spacing.
            // Shrink-wrap keeps short conversations top-aligned, but can only
            // eagerly lay out a viewport-bounded number of history items.
            shrinkWrap: messages.length * 36 <= constraints.maxHeight,
            slivers: [
              SliverPadding(
                padding: const EdgeInsets.fromLTRB(20, 0, 20, 20),
                sliver: AssistantTailAnchor(
                  key: ValueKey(active?.conversation.conversationId),
                  preserveAnchor: () => !_followLatest,
                  tail: tail,
                  recentMessages: [
                    for (var index = historyCount;
                        index < messages.length;
                        index++)
                      _buildMessageItem(messages[index]),
                  ],
                ),
              ),
              SliverPadding(
                padding: const EdgeInsets.symmetric(horizontal: 20),
                sliver: SliverList.builder(
                  itemCount: historyCount,
                  findChildIndexCallback: (key) {
                    if (key is! ValueKey<String>) return null;
                    final index = messages.indexWhere(
                      (message) => message.messageId == key.value,
                    );
                    return index < 0 || index >= historyCount
                        ? null
                        : historyCount - index - 1;
                  },
                  itemBuilder: (context, index) =>
                      _buildMessageItem(messages[historyCount - index - 1]),
                ),
              ),
              SliverPadding(
                padding: const EdgeInsets.fromLTRB(20, 28, 20, 0),
                sliver: SliverToBoxAdapter(child: header),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildMessageItem(ConversationMessage message) {
    assert(() {
      AssistantScreen.debugOnMessageItemCreated?.call();
      return true;
    }());
    return Padding(
      key: ValueKey<String>(message.messageId),
      padding: const EdgeInsets.only(bottom: 12),
      child: _MessageBubble(message: message),
    );
  }

  Future<void> _copyDiagnostic(String text) async {
    await Clipboard.setData(ClipboardData(text: text));
    if (!mounted) return;
    _feedback('诊断信息已复制');
  }
}

class _SpaceScopePicker extends StatefulWidget {
  const _SpaceScopePicker({
    required this.title,
    required this.spaces,
    required this.currentProjectId,
    required this.manageSelection,
    this.subtitle,
  });

  final String title;
  final String? subtitle;
  final List<LearningSpaceSummary> spaces;
  final String? currentProjectId;
  final String manageSelection;

  @override
  State<_SpaceScopePicker> createState() => _SpaceScopePickerState();
}

class _SpaceScopePickerState extends State<_SpaceScopePicker> {
  String _query = '';

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final normalizedQuery = _query.trim().toLowerCase();
    final matches = widget.spaces
        .where(
          (space) =>
              normalizedQuery.isEmpty ||
              space.displayName.toLowerCase().contains(normalizedQuery),
        )
        .toList(growable: false);
    LearningSpaceSummary? current;
    for (final space in matches) {
      if (space.projectId == widget.currentProjectId) {
        current = space;
        break;
      }
    }
    final others = matches
        .where((space) => space.projectId != current?.projectId)
        .toList(growable: false);

    return SafeArea(
      child: FractionallySizedBox(
        heightFactor: 0.82,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                widget.title,
                style: theme.textTheme.titleLarge?.copyWith(
                  fontWeight: FontWeight.w800,
                ),
              ),
              if (widget.subtitle != null) ...[
                const SizedBox(height: 4),
                Text(
                  widget.subtitle!,
                  style: theme.textTheme.bodyMedium?.copyWith(
                    color: colors.onSurfaceVariant,
                  ),
                ),
              ],
              const SizedBox(height: 14),
              TextField(
                key: const ValueKey<String>('assistant-space-search'),
                onChanged: (value) => setState(() => _query = value),
                decoration: InputDecoration(
                  hintText: '搜索学习空间…',
                  prefixIcon: const Icon(Icons.search_rounded),
                  filled: true,
                  fillColor: colors.surfaceContainerHighest,
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(14),
                    borderSide: BorderSide.none,
                  ),
                ),
              ),
              const SizedBox(height: 12),
              Expanded(
                child: ListView(
                  children: [
                    _scopeTile(
                      context,
                      key: const ValueKey<String>('assistant-scope-all'),
                      icon: Icons.public_rounded,
                      title: '全部资料',
                      subtitle: '可检索资料库中的全部资料',
                      selected: widget.currentProjectId == null,
                      value: '',
                    ),
                    if (current != null) ...[
                      const _ScopeSectionLabel('当前学习空间'),
                      _spaceTile(context, current),
                    ],
                    if (others.isNotEmpty) ...[
                      const _ScopeSectionLabel('其他学习空间'),
                      for (final space in others) _spaceTile(context, space),
                    ] else if (current == null && matches.isEmpty) ...[
                      const Padding(
                        padding: EdgeInsets.symmetric(vertical: 20),
                        child: Center(child: Text('没有匹配的学习空间')),
                      ),
                    ],
                  ],
                ),
              ),
              const Divider(),
              ListTile(
                key: const ValueKey<String>('assistant-manage-all-spaces'),
                leading: const Icon(Icons.grid_view_rounded),
                title: const Text('管理全部学习空间'),
                trailing: const Icon(Icons.chevron_right_rounded),
                onTap: () => Navigator.pop(context, widget.manageSelection),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _spaceTile(BuildContext context, LearningSpaceSummary space) {
    return _scopeTile(
      context,
      key: ValueKey<String>('assistant-scope-${space.projectId}'),
      icon: Icons.space_dashboard_outlined,
      title: space.displayName,
      subtitle: '${space.bankCount} 个题库 · ${space.fileCount} 个文件',
      selected: widget.currentProjectId == space.projectId,
      value: space.projectId,
    );
  }

  Widget _scopeTile(
    BuildContext context, {
    required Key key,
    required IconData icon,
    required String title,
    required String subtitle,
    required bool selected,
    required String value,
  }) {
    final colors = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: ListTile(
        key: key,
        selected: selected,
        selectedColor: colors.primary,
        selectedTileColor: colors.primary.withValues(alpha: 0.08),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(14),
          side: BorderSide(
            color: selected ? colors.primary : colors.outlineVariant,
          ),
        ),
        leading: Icon(icon),
        title: Text(title, style: const TextStyle(fontWeight: FontWeight.w700)),
        subtitle: Text(subtitle),
        trailing: Icon(
          selected
              ? Icons.check_circle_rounded
              : Icons.radio_button_unchecked_rounded,
        ),
        onTap: () => Navigator.pop(context, value),
      ),
    );
  }
}

class _ScopeSectionLabel extends StatelessWidget {
  const _ScopeSectionLabel(this.text);

  final String text;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.fromLTRB(4, 10, 4, 8),
        child: Text(
          text,
          style: Theme.of(context).textTheme.labelLarge?.copyWith(
                color: Theme.of(context).colorScheme.onSurfaceVariant,
                fontWeight: FontWeight.w700,
              ),
        ),
      );
}

class _PromptCard extends StatelessWidget {
  const _PromptCard({
    super.key,
    required this.icon,
    required this.text,
    required this.description,
    required this.accent,
    required this.onTap,
  });

  final IconData icon;
  final String text;
  final String description;
  final Color accent;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Material(
      color: colors.surface,
      elevation: 0,
      borderRadius: BorderRadius.circular(18),
      child: ListTile(
        contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(18),
          side: BorderSide(color: colors.outlineVariant),
        ),
        leading: Container(
          width: 44,
          height: 44,
          decoration: BoxDecoration(
            color: accent.withValues(alpha: 0.12),
            borderRadius: BorderRadius.circular(13),
          ),
          child: Icon(icon, color: accent),
        ),
        title: Text(text, style: const TextStyle(fontWeight: FontWeight.w600)),
        subtitle: Text(
          description,
          style: TextStyle(color: colors.onSurfaceVariant),
        ),
        trailing: Icon(
          Icons.chevron_right_rounded,
          color: colors.onSurfaceVariant,
        ),
        onTap: onTap,
      ),
    );
  }
}

class _MessageBubble extends StatelessWidget {
  const _MessageBubble({required this.message});

  final ConversationMessage message;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final isUser = message.role == ConversationMessageRole.user;
    return Align(
      alignment: isUser ? Alignment.centerRight : Alignment.centerLeft,
      child: Container(
        key: ValueKey<String>('c0-message-${message.messageId}'),
        constraints: const BoxConstraints(maxWidth: 600),
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
        decoration: BoxDecoration(
          color: isUser ? colors.primaryContainer : colors.surfaceContainerHigh,
          borderRadius: BorderRadius.circular(18),
        ),
        child: isUser
            ? Text(message.content)
            : AssistantContentRenderer(text: message.content),
      ),
    );
  }
}

class _TransientAssistantBubble extends StatelessWidget {
  const _TransientAssistantBubble({
    required this.text,
    required this.isUnsaved,
  });

  final String text;
  final bool isUnsaved;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Align(
      alignment: Alignment.centerLeft,
      child: Container(
        key: const ValueKey<String>('a0-transient-assistant'),
        constraints: const BoxConstraints(maxWidth: 600),
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
        decoration: BoxDecoration(
          color: colors.surfaceContainerHigh,
          borderRadius: BorderRadius.circular(18),
          border: Border.all(
            color: isUnsaved
                ? colors.error
                : colors.primary.withValues(alpha: 0.25),
          ),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            AssistantContentRenderer(text: text),
            const SizedBox(height: 6),
            Text(
              isUnsaved ? '未保存' : '正在生成',
              style: Theme.of(context).textTheme.labelSmall?.copyWith(
                    color: isUnsaved ? colors.error : colors.primary,
                  ),
            ),
          ],
        ),
      ),
    );
  }
}

class _StatusCard extends StatelessWidget {
  const _StatusCard({
    super.key,
    required this.icon,
    required this.message,
  });

  final IconData icon;
  final String message;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: colors.surfaceContainerLow,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: colors.outlineVariant),
      ),
      child: Row(
        children: [
          Icon(icon, color: colors.primary),
          const SizedBox(width: 10),
          Expanded(child: Text(message)),
        ],
      ),
    );
  }
}

class _Composer extends StatelessWidget {
  const _Composer({
    required this.controller,
    required this.selectedFiles,
    required this.isSending,
    required this.hasActiveTurn,
    required this.updatingAttachments,
    required this.retrievalApproved,
    required this.onRetrievalApprovalChanged,
    required this.onAddContext,
    required this.onRemoveContext,
    required this.onSend,
    required this.onCancel,
  });

  final TextEditingController controller;
  final List<ConversationFileRef> selectedFiles;
  final bool isSending;
  final bool hasActiveTurn;
  final bool updatingAttachments;
  final bool retrievalApproved;
  final ValueChanged<bool> onRetrievalApprovalChanged;
  final VoidCallback onAddContext;
  final ValueChanged<ConversationFileRef> onRemoveContext;
  final VoidCallback onSend;
  final VoidCallback onCancel;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final tokens = Theme.of(context).extension<ShirohaThemeTokens>();
    return SafeArea(
      top: false,
      child: Container(
        margin: const EdgeInsets.fromLTRB(16, 8, 16, 12),
        padding: const EdgeInsets.all(8),
        decoration: BoxDecoration(
          color: colors.surface,
          borderRadius: BorderRadius.circular(22),
          border: Border.all(color: colors.outlineVariant),
          boxShadow: [
            BoxShadow(
              color: colors.shadow.withValues(alpha: 0.06),
              blurRadius: 18,
              offset: const Offset(0, 6),
            ),
          ],
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (selectedFiles.isNotEmpty)
              Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Wrap(
                    spacing: 6,
                    runSpacing: 6,
                    children: [
                      for (final file in selectedFiles)
                        InputChip(
                          key: ValueKey<String>('c0-context-${file.fileId}'),
                          label: Text(file.displayName),
                          avatar:
                              const Icon(Icons.description_outlined, size: 17),
                          onDeleted: isSending || updatingAttachments
                              ? null
                              : () => onRemoveContext(file),
                        ),
                    ],
                  ),
                  const Padding(
                    padding: EdgeInsets.fromLTRB(8, 4, 8, 0),
                    child: Text(
                      '附件默认仅提供元数据；正文读取需要下面的本轮授权。',
                      style: TextStyle(fontSize: 11),
                    ),
                  ),
                ],
              ),
            if (selectedFiles.isNotEmpty)
              CheckboxListTile(
                key: const ValueKey<String>('rag1-turn-content-approval'),
                dense: true,
                contentPadding: const EdgeInsets.symmetric(horizontal: 4),
                value: retrievalApproved,
                onChanged: isSending || updatingAttachments
                    ? null
                    : (value) => onRetrievalApprovalChanged(value ?? false),
                title: const Text('允许 Shiroha 在本轮读取所选文件内容'),
                subtitle: const Text('仅本轮有效；重试、新消息、切换模型或重启后失效'),
              ),
            Row(
              crossAxisAlignment: CrossAxisAlignment.end,
              children: [
                IconButton(
                  key: const ValueKey<String>('u1-ux0-add-context'),
                  tooltip: '添加上下文',
                  onPressed:
                      isSending || updatingAttachments ? null : onAddContext,
                  icon: const Icon(Icons.add_circle_outline_rounded),
                ),
                Expanded(
                  child: TextField(
                    key: const ValueKey<String>('u1-ux0-composer'),
                    controller: controller,
                    enabled: !isSending,
                    minLines: 1,
                    maxLines: 4,
                    decoration: const InputDecoration(
                      hintText: '问问 Shiroha……',
                      border: InputBorder.none,
                    ),
                  ),
                ),
                IconButton.filled(
                  style: IconButton.styleFrom(
                    backgroundColor: tokens?.assistantActionBackground,
                    foregroundColor: tokens?.assistantOnAction,
                    disabledBackgroundColor: tokens?.disabledFill,
                    disabledForegroundColor: tokens?.disabledForeground,
                  ),
                  key: ValueKey<String>(
                    hasActiveTurn ? 'a0-agent-cancel' : 'u1-ux0-send',
                  ),
                  tooltip: hasActiveTurn ? '停止' : '发送',
                  onPressed: hasActiveTurn
                      ? onCancel
                      : isSending || updatingAttachments
                          ? null
                          : onSend,
                  icon: hasActiveTurn
                      ? const Icon(Icons.stop_rounded)
                      : isSending
                          ? const SizedBox.square(
                              dimension: 18,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            )
                          : const Icon(Icons.arrow_upward_rounded),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

IconData _turnStatusIcon(AssistantTurnPhase phase) {
  return switch (phase) {
    AssistantTurnPhase.searchingWeb => Icons.travel_explore_rounded,
    AssistantTurnPhase.usingLocalTool => Icons.manage_search_rounded,
    AssistantTurnPhase.failed => Icons.error_outline_rounded,
    AssistantTurnPhase.cancelled => Icons.stop_circle_outlined,
    _ => Icons.auto_awesome_rounded,
  };
}

class _FileContextPicker extends StatelessWidget {
  const _FileContextPicker({required this.controller});

  final ConversationController controller;

  @override
  Widget build(BuildContext context) {
    final selected =
        controller.selectedFiles.map((file) => file.fileId).toSet();
    return SafeArea(
      child: ListView(
        key: const ValueKey<String>('c0-context-picker'),
        shrinkWrap: true,
        padding: const EdgeInsets.fromLTRB(16, 0, 16, 20),
        children: [
          ListTile(
            title: const Text('添加到本次对话'),
            titleTextStyle: Theme.of(context)
                .textTheme
                .titleLarge
                ?.copyWith(fontWeight: FontWeight.w800),
          ),
          const ListTile(
            leading: Icon(Icons.description_outlined),
            title: Text('文件'),
          ),
          if (controller.attachableFiles.isEmpty)
            const ListTile(title: Text('文件库中暂无文件'))
          else
            for (final file in controller.attachableFiles)
              ListTile(
                key: ValueKey<String>('c0-context-file-${file.fileId}'),
                leading: const Icon(Icons.description_outlined),
                title: Text(file.displayName),
                subtitle: Text(file.mimeType),
                trailing: selected.contains(file.fileId)
                    ? const Icon(Icons.check_rounded)
                    : null,
                onTap: () => Navigator.pop(context, file.fileId),
              ),
          const Divider(),
          const ListTile(
            leading: Icon(Icons.library_books_outlined),
            title: Text('题库'),
            subtitle: Text('题库附件将在稳定题库身份建立后接入'),
            enabled: false,
          ),
        ],
      ),
    );
  }
}
