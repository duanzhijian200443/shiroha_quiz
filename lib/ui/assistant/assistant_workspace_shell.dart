import 'package:flutter/material.dart';

import '../../application/agent/agent_config_service.dart';
import '../../application/agent/agent_turn.dart';
import '../../application/conversations/conversation_service.dart';
import '../../application/modules/module_composition.dart';
import '../../application/questions/question_list_query_port.dart';
import '../../application/safe_write/agent_write_proposal_service.dart';
import '../../application/study_plan/study_plan_command_service.dart';
import '../../application/study_plan/study_plan_draft_service.dart';
import '../../application/u1_workspace/u1_workspace_facade.dart';
import '../dependencies/practice_command_dependencies.dart';
import 'assistant_screen.dart';
import 'conversation_controller.dart';
import 'global_sidebar.dart';
import 'learning_spaces_screen.dart';
import 'workspace_controller.dart';
import 'workspace_pages.dart';

enum _WorkspaceDestination {
  conversation,
  fileLibrary,
  learningSpaces,
  learningSpaceHome,
  mcp,
}

class AssistantWorkspaceShell extends StatefulWidget {
  const AssistantWorkspaceShell({
    super.key,
    required this.facade,
    required this.conversationService,
    required this.agentSettingsService,
    required this.startAgentTurn,
    this.startRetrievalTurn,
    this.proposalService,
    this.artifactContributions,
    this.studyPlanDraftService,
    this.studyPlanCommandService,
    this.practiceCommands,
    this.questionListQuery,
    this.conversationFocusEpoch = 0,
    this.navigationInterruptions,
  });

  final U1WorkspaceFacade facade;
  final ConversationService conversationService;
  final AgentSettingsService agentSettingsService;
  final AgentTurnStarter startAgentTurn;
  final AgentRetrievalTurnStarter? startRetrievalTurn;
  final AgentWriteProposalService? proposalService;
  final List<ModuleUiContribution>? artifactContributions;
  final StudyPlanDraftService? studyPlanDraftService;
  final StudyPlanCommandService? studyPlanCommandService;
  final PracticeCommandDependencies? practiceCommands;
  final QuestionListQueryPort? questionListQuery;
  final int conversationFocusEpoch;
  final Listenable? navigationInterruptions;

  @override
  State<AssistantWorkspaceShell> createState() =>
      _AssistantWorkspaceShellState();
}

class _AssistantWorkspaceShellState extends State<AssistantWorkspaceShell> {
  late final LearningSpacesController _spacesController;
  late final FileLibraryController _fileController;
  late final ConversationController _conversationController;
  _WorkspaceDestination _destination = _WorkspaceDestination.conversation;
  String? _projectId;
  int? _pendingNavigation;

  @override
  void initState() {
    super.initState();
    _conversationController = ConversationController(
      widget.conversationService,
      agentSettingsService: widget.agentSettingsService,
      startAgentTurn: widget.startAgentTurn,
      startRetrievalTurn: widget.startRetrievalTurn,
      proposalService: widget.proposalService,
      artifactContributions: widget.artifactContributions,
      studyPlanDraftService: widget.studyPlanDraftService,
      studyPlanCommandService: widget.studyPlanCommandService,
    )..load();
    _spacesController = LearningSpacesController(
      widget.facade,
      deleteGuard: _learningSpaceDeleteBlockReason,
    );
    _spacesController.addListener(_handleSpacesChanged);
    widget.navigationInterruptions
        ?.addListener(_spacesController.beginNavigation);
    _spacesController.load();
    _fileController = FileLibraryController(widget.facade)..load();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final pending = _pendingNavigation;
    if (ModalRoute.isCurrentOf(context) == false &&
        pending != null &&
        !_spacesController.hasSpaceAction &&
        _spacesController.ownsNavigation(pending)) {
      _spacesController.beginNavigation();
    }
  }

  @override
  void didUpdateWidget(covariant AssistantWorkspaceShell oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.navigationInterruptions != oldWidget.navigationInterruptions) {
      oldWidget.navigationInterruptions
          ?.removeListener(_spacesController.beginNavigation);
      widget.navigationInterruptions
          ?.addListener(_spacesController.beginNavigation);
    }
    if (widget.conversationFocusEpoch <= oldWidget.conversationFocusEpoch) {
      return;
    }
    _spacesController.beginNavigation();
    _projectId = null;
    _destination = _WorkspaceDestination.conversation;
  }

  @override
  void dispose() {
    widget.navigationInterruptions
        ?.removeListener(_spacesController.beginNavigation);
    _spacesController.removeListener(_handleSpacesChanged);
    _spacesController.dispose();
    _fileController.dispose();
    _conversationController.dispose();
    super.dispose();
  }

  String? _learningSpaceDeleteBlockReason(String projectId) {
    final activeProjectId =
        _conversationController.activeThread?.conversation.scope.projectId;
    if (activeProjectId != projectId) return null;
    if (_conversationController.hasActiveTurn ||
        _conversationController.isSending) {
      return '请先停止当前生成';
    }
    if (_conversationController.isMovingConversation) {
      return '请等待对话移动完成';
    }
    return null;
  }

  void _handleSpacesChanged() {
    if (!mounted || _spacesController.isLoadingList) return;
    final projectId = _projectId;
    if (_destination != _WorkspaceDestination.learningSpaceHome ||
        projectId == null ||
        _spacesController.spaces.any((space) => space.projectId == projectId)) {
      return;
    }
    setState(() {
      _projectId = null;
      _destination = _WorkspaceDestination.learningSpaces;
    });
  }

  void _feedback(String message) {
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message)));
  }

  void _goTo(_WorkspaceDestination destination) {
    _spacesController.beginNavigation();
    setState(() => _destination = destination);
  }

  Future<void> _openSpaceHome(String projectId) async {
    final intent = _spacesController.beginNavigation();
    _pendingNavigation = intent;
    final route = ModalRoute.of(context);
    await _spacesController.openHome(
      projectId,
      navigation: intent,
      canOpen: () => mounted && route?.isCurrent == true,
      open: () => setState(() {
        _projectId = projectId;
        _destination = _WorkspaceDestination.learningSpaceHome;
      }),
    );
    if (_pendingNavigation == intent) _pendingNavigation = null;
  }

  Future<void> _openConversation(String conversationId) async {
    final intent = _spacesController.beginNavigation();
    _pendingNavigation = intent;
    final route = ModalRoute.of(context);
    bool canOpen() =>
        mounted &&
        _spacesController.ownsNavigation(intent) &&
        route?.isCurrent == true;
    final opened = await _conversationController.openConversation(
      conversationId,
      canOpen: canOpen,
    );
    if (_pendingNavigation == intent) _pendingNavigation = null;
    if (!opened || !canOpen()) return;
    setState(() => _destination = _WorkspaceDestination.conversation);
  }

  Future<void> _createSpace() async {
    final intent = _spacesController.beginNavigation();
    final route = ModalRoute.of(context);
    final controller = TextEditingController();
    final name = await showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('新建学习空间'),
        content: TextField(
          key: const ValueKey<String>('u1-create-space-name'),
          controller: controller,
          autofocus: true,
          decoration: const InputDecoration(hintText: '学习空间名称'),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, controller.text.trim()),
            child: const Text('创建'),
          ),
        ],
      ),
    );
    controller.dispose();
    if (name == null || name.isEmpty || !mounted) return;
    final created = await _spacesController.create(name);
    if (created != null &&
        mounted &&
        _spacesController.ownsNavigation(intent) &&
        route?.isCurrent == true) {
      await _openSpaceHome(created.projectId);
    }
  }

  Widget _buildWorkspace({required bool compact}) {
    return switch (_destination) {
      _WorkspaceDestination.conversation => Column(
          children: [
            Expanded(
              child: AssistantScreen(
                spacesController: _spacesController,
                fileController: _fileController,
                conversationController: _conversationController,
                showGlobalMenu: compact,
                practiceCommands: widget.practiceCommands,
                questionListQuery: widget.questionListQuery,
              ),
            ),
          ],
        ),
      _WorkspaceDestination.fileLibrary => FileLibraryWorkspace(
          controller: _fileController,
        ),
      _WorkspaceDestination.learningSpaces => LearningSpacesScreen(
          controller: _spacesController,
          fileController: _fileController,
          onOpenProject: _openSpaceHome,
          onCreateProject: _createSpace,
          practiceCommands: widget.practiceCommands,
          questionListQuery: widget.questionListQuery,
        ),
      _WorkspaceDestination.learningSpaceHome => _projectId != null &&
              _spacesController.spaces
                  .any((space) => space.projectId == _projectId)
          ? LearningSpaceHomeWorkspace(
              controller: _spacesController,
              fileController: _fileController,
              projectId: _projectId!,
              onProjectDeleted:
                  _conversationController.refreshAfterProjectDeleted,
              onDeleted: _handleSpacesChanged,
            )
          : LearningSpacesScreen(
              controller: _spacesController,
              fileController: _fileController,
              onOpenProject: _openSpaceHome,
              onCreateProject: _createSpace,
              practiceCommands: widget.practiceCommands,
              questionListQuery: widget.questionListQuery,
            ),
      _WorkspaceDestination.mcp => McpWorkspace(
          projection: _spacesController.mcpProjection,
        ),
    };
  }

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final compact = constraints.maxWidth < 900;
        return Scaffold(
          key: const ValueKey<String>('u1-ux01-workspace-shell'),
          body: Row(
            children: [
              if (!compact)
                SizedBox(
                  width: 300,
                  child: GlobalSidebar(
                    controller: _spacesController,
                    conversationController: _conversationController,
                    onReturnToAssistant:
                        _destination == _WorkspaceDestination.conversation
                            ? null
                            : () => _goTo(_WorkspaceDestination.conversation),
                    onNewConversation: () {
                      if (_conversationController.startNew()) {
                        _goTo(_WorkspaceDestination.conversation);
                      }
                    },
                    onOpenFileLibrary: () =>
                        _goTo(_WorkspaceDestination.fileLibrary),
                    onOpenLearningSpaces: () =>
                        _goTo(_WorkspaceDestination.learningSpaces),
                    onOpenMcp: () => _goTo(_WorkspaceDestination.mcp),
                    onOpenConversation: _openConversation,
                    onOpenSpaceHome: _openSpaceHome,
                    onCreateSpace: _createSpace,
                    onFeedback: _feedback,
                  ),
                ),
              if (!compact) const VerticalDivider(width: 1),
              // Retain the active workspace, composer and scroll state when
              // the global sidebar is removed or restored.
              Expanded(
                key: const ValueKey<String>('u1-active-workspace'),
                child: Column(
                  children: [
                    if (compact &&
                        _destination != _WorkspaceDestination.conversation)
                      SafeArea(
                        bottom: false,
                        child: Align(
                          alignment: Alignment.centerLeft,
                          child: TextButton.icon(
                            key: const ValueKey<String>(
                                'u1-workspace-return-assistant'),
                            onPressed: () =>
                                _goTo(_WorkspaceDestination.conversation),
                            icon: const Icon(Icons.arrow_back),
                            label: const Text('返回助手'),
                          ),
                        ),
                      ),
                    Expanded(
                      key: const ValueKey<String>('u1-workspace-body'),
                      child: AnimatedBuilder(
                        animation: _spacesController,
                        builder: (context, _) =>
                            _buildWorkspace(compact: compact),
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}
