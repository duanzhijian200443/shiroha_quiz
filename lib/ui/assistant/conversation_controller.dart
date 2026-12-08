import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../application/agent/agent_config.dart';
import '../../application/agent/agent_config_service.dart';
import '../../application/agent/agent_turn.dart';
import '../../core/observability/diagnostic_summary.dart';
import '../../application/agent/retrieval_egress_grant.dart';
import '../../application/conversations/conversation_repository.dart';
import '../../application/conversations/conversation_service.dart';
import '../../application/modules/module_composition.dart';
import '../../application/safe_write/agent_write_proposal.dart';
import '../../application/safe_write/agent_write_proposal_service.dart';
import '../../application/study_plan/study_plan_command_service.dart';
import '../../application/study_plan/study_plan_draft_service.dart';
import '../../domain/study_plan/active_study_plan.dart';
import '../../domain/study_plan/study_plan_values.dart';
import '../../domain/conversations/conversation.dart';
import '../../domain/conversations/conversation_message.dart';
import 'assistant_artifact_controller.dart';

const String conversationReadSafeError = '暂时无法读取对话，请稍后重试';
const String conversationWriteSafeError = '暂时无法保存对话，请稍后重试';

enum AssistantTurnPhase {
  idle,
  thinking,
  searchingWeb,
  usingLocalTool,
  streaming,
  saving,
  failed,
  cancelled,
}

final class ConversationController extends ChangeNotifier {
  ConversationController(
    this.service, {
    required AgentSettingsService agentSettingsService,
    required AgentTurnStarter startAgentTurn,
    AgentRetrievalTurnStarter? startRetrievalTurn,
    AgentWriteProposalService? proposalService,
    StudyPlanDraftService? studyPlanDraftService,
    StudyPlanCommandService? studyPlanCommandService,
    Iterable<ModuleUiContribution>? artifactContributions,
  })  : _agentSettingsService = agentSettingsService,
        _startAgentTurn = startAgentTurn,
        _startRetrievalTurn = startRetrievalTurn {
    artifacts = AssistantArtifactController(
      proposalService: proposalService,
      studyPlanDraftService: studyPlanDraftService,
      studyPlanCommandService: studyPlanCommandService,
      conversationId: () => activeThread?.conversation.conversationId,
      hasActiveTurn: () => hasActiveTurn,
      isMovingConversation: () => isMovingConversation,
      contributions: artifactContributions,
    )..addListener(_handleArtifactsChanged);
  }

  @override
  void notifyListeners() {
    if (!_disposed) super.notifyListeners();
  }

  void _handleArtifactsChanged() {
    if (!_disposed) notifyListeners();
  }

  final ConversationService service;
  final AgentSettingsService _agentSettingsService;
  final AgentTurnStarter _startAgentTurn;
  final AgentRetrievalTurnStarter? _startRetrievalTurn;

  List<Conversation> recent = const <Conversation>[];
  List<ConversationFileRef> attachableFiles = const <ConversationFileRef>[];
  final Map<String, List<Conversation>> projectConversations =
      <String, List<Conversation>>{};
  final Set<String> loadingProjectIds = <String>{};
  final _draftFiles = <String, ConversationFileRef>{};
  final TextEditingController composer = TextEditingController();
  // Only inactive saved conversations live here. The composer owns the active text.
  final _unsentTextByConversation = <String, String>{};
  final Set<String> _pendingAttachmentWrites = <String>{};
  bool retrievalApprovedForNextTurn = false;

  ConversationThreadSlice? activeThread;
  ConversationScope draftScope = ConversationScope.global();
  bool _loadingRecent = false;
  ({String conversationId, Object token})? _pendingOpen;
  ({
    String conversationId,
    int revision,
    int beforeSequence,
    Object token
  })? _pendingOlderPage;
  bool get isLoading => _loadingRecent || _pendingOpen != null;
  bool isSending = false;
  bool get isLoadingOlder {
    final page = _pendingOlderPage;
    return page != null &&
        page.revision == _threadRevision &&
        page.conversationId == activeThread?.conversation.conversationId &&
        page.beforeSequence == activeThread?.nextBeforeSequence;
  }

  int? _pendingFilePickerSelection;
  bool get isRefreshingAttachableFiles =>
      _pendingFilePickerSelection == _selectionRevision;
  bool isMovingConversation = false;
  String? errorMessage;
  String? statusMessage;

  AssistantTurnPhase turnPhase = AssistantTurnPhase.idle;
  String transientAssistantText = '';

  // Pure text updates have no effect on history, actions or the composer.
  // The first delta still publishes the phase change through this controller.
  final ChangeNotifier _streamingTextChanges = ChangeNotifier();
  Listenable get streamingTextChanges => _streamingTextChanges;
  AgentTurnFailure? turnFailure;
  String? activeToolName;
  late final AssistantArtifactController artifacts;

  String? get proposalId => artifacts.proposalId;
  set proposalId(String? value) => artifacts.proposalId = value;
  AgentWriteProposalOutcome? get proposalOutcome => artifacts.proposalOutcome;
  set proposalOutcome(AgentWriteProposalOutcome? value) =>
      artifacts.proposalOutcome = value;
  Map<String, Object?> get proposalPreview => artifacts.proposalPreview;
  set proposalPreview(Map<String, Object?> value) =>
      artifacts.proposalPreview = value;
  bool get proposalActionPending => artifacts.proposalActionPending;
  set proposalActionPending(bool value) =>
      artifacts.proposalActionPending = value;
  String? get proposalActionMessage => artifacts.proposalActionMessage;
  set proposalActionMessage(String? value) =>
      artifacts.proposalActionMessage = value;
  String? get studyPlanDraftId => artifacts.studyPlanDraftId;
  set studyPlanDraftId(String? value) => artifacts.studyPlanDraftId = value;
  StudyPlanDraftOutcome? get studyPlanOutcome => artifacts.studyPlanOutcome;
  set studyPlanOutcome(StudyPlanDraftOutcome? value) =>
      artifacts.studyPlanOutcome = value;
  Map<String, Object?> get studyPlanPreview => artifacts.studyPlanPreview;
  set studyPlanPreview(Map<String, Object?> value) =>
      artifacts.studyPlanPreview = value;
  bool get studyPlanActionPending => artifacts.studyPlanActionPending;
  set studyPlanActionPending(bool value) =>
      artifacts.studyPlanActionPending = value;
  String? get studyPlanActionMessage => artifacts.studyPlanActionMessage;
  set studyPlanActionMessage(String? value) =>
      artifacts.studyPlanActionMessage = value;
  ActiveStudyPlan? get pendingReplacementActivePlan =>
      artifacts.pendingReplacementActivePlan;
  set pendingReplacementActivePlan(ActiveStudyPlan? value) =>
      artifacts.pendingReplacementActivePlan = value;
  bool get showReplacementConfirmation => artifacts.showReplacementConfirmation;
  set showReplacementConfirmation(bool value) =>
      artifacts.showReplacementConfirmation = value;

  AgentTurnSession? _activeSession;
  StreamSubscription<AgentTurnEvent>? _turnEvents;
  String? _retryConversationId;
  String? _retryUserMessageId;
  String? _activeDiagnosticId;
  int _turnEpoch = 0;
  int _threadRevision = 0;
  int _selectionRevision = 0;
  int _recentRevision = 0;
  final _projectListRequests = <String, Object>{};
  bool _disposed = false;

  /// Identifies a visit to a conversation or draft. Saving its first message
  /// and updating its history both keep the same selection.
  int get selectionRevision => _selectionRevision;

  /// OBS-1 safe diagnostic snapshot of the last failed turn; null otherwise.
  /// Never contains message content, tool payloads, RAG passages, provider
  /// bodies, paths or stacks.
  DiagnosticSummary? turnDiagnostic;

  String? get turnDiagnosticId => turnDiagnostic?.diagnosticId;

  String? get diagnosticCopyText => turnDiagnostic == null
      ? null
      : DiagnosticSummaryFormatter.format(turnDiagnostic!);

  ConversationScope get currentScope =>
      activeThread?.conversation.scope ?? draftScope;

  bool get isDraft => activeThread == null;
  bool get hasActiveTurn => _activeSession != null;
  bool get isUpdatingAttachments => _pendingAttachmentWrites
      .contains(activeThread?.conversation.conversationId);
  bool get canChangeConversation =>
      !_disposed && !isSending && !hasActiveTurn && !isMovingConversation;
  bool get canRetry =>
      !isSending &&
      !hasActiveTurn &&
      !isUpdatingAttachments &&
      !currentScope.isUnavailableLearningSpace &&
      _retryConversationId != null &&
      _retryUserMessageId != null &&
      activeThread?.conversation.conversationId == _retryConversationId;

  bool get needsAgentSettings =>
      turnFailure == AgentTurnFailure.agentUnconfigured ||
      turnFailure == AgentTurnFailure.profileUnavailable;

  bool get hasProposalCard => artifacts.hasProposalCard;
  bool get canApproveProposal => artifacts.canApproveProposal;
  bool get canRejectProposal => artifacts.canRejectProposal;
  bool get hasStudyPlanCard => artifacts.hasStudyPlanCard;
  bool get canAdoptStudyPlan => artifacts.canAdoptStudyPlan;
  bool get canRejectStudyPlan => artifacts.canRejectStudyPlan;
  String? get studyPlanStatusText => artifacts.studyPlanStatusText;
  String? get proposalStatusText => artifacts.proposalStatusText;

  String? get turnStatusMessage => switch (turnPhase) {
        AssistantTurnPhase.idle => statusMessage,
        AssistantTurnPhase.thinking => 'Shiroha 正在思考…',
        AssistantTurnPhase.searchingWeb => '正在搜索网页…',
        AssistantTurnPhase.usingLocalTool => _toolStatus(activeToolName),
        AssistantTurnPhase.streaming => 'Shiroha 正在回复…',
        AssistantTurnPhase.saving => '正在保存回复…',
        AssistantTurnPhase.failed =>
          turnFailure == null ? '生成失败，请重试' : _agentFailureMessage(turnFailure!),
        AssistantTurnPhase.cancelled => '已停止生成',
      };

  List<ConversationFileRef> get selectedFiles =>
      activeThread?.files ?? _draftFiles.values.toList(growable: false);

  Future<void> load() async {
    if (_disposed) return;
    _loadingRecent = true;
    errorMessage = null;
    final read = _readRecent(_reportListReadError);
    notifyListeners();
    await read;
  }

  Future<bool> refreshAttachableFiles({VoidCallback? onReadError}) async {
    if (_disposed || isRefreshingAttachableFiles) return false;
    final selection = _selectionRevision;
    _pendingFilePickerSelection = selection;
    notifyListeners();
    try {
      final files = await service.listAttachableFiles();
      if (_disposed || selection != _selectionRevision) return false;
      attachableFiles = files;
      // The picker exposes one page. Only refresh metadata for existing selections.
      for (final file in files) {
        if (_draftFiles.containsKey(file.fileId)) {
          _draftFiles[file.fileId] = file;
        }
      }
      return true;
    } catch (_) {
      if (!_disposed && selection == _selectionRevision) onReadError?.call();
      return false;
    } finally {
      if (_pendingFilePickerSelection == selection) {
        _pendingFilePickerSelection = null;
        notifyListeners();
      }
    }
  }

  void _rememberUnsentText() {
    final id = activeThread?.conversation.conversationId;
    if (id != null && composer.text.isNotEmpty) {
      _unsentTextByConversation[id] = composer.text;
    }
  }

  bool startNew({ConversationScope? scope}) {
    if (!canChangeConversation) {
      if (isSending || hasActiveTurn) {
        errorMessage = '请先停止当前生成';
        notifyListeners();
      }
      return false;
    }
    _pendingOpen = null;
    _pendingOlderPage = null;
    _selectionRevision++;
    _rememberUnsentText();
    activeThread = null;
    _threadRevision++;
    draftScope = scope ?? ConversationScope.global();
    _draftFiles.clear();
    retrievalApprovedForNextTurn = false;
    _clearTurnPresentation(clearRetry: true);
    errorMessage = null;
    statusMessage = null;
    composer.clear();
    notifyListeners();
    return true;
  }

  void selectDraftScope(ConversationScope scope) {
    if (!isDraft || !canChangeConversation) return;
    draftScope = scope;
    errorMessage = null;
    notifyListeners();
  }

  Future<bool> moveActiveConversation(ConversationScope targetScope) async {
    final active = activeThread;
    if (active == null) {
      return false;
    }
    if (hasActiveTurn || isSending) {
      errorMessage = '请先停止当前生成';
      notifyListeners();
      return false;
    }
    if (isUpdatingAttachments) {
      errorMessage = '请等待当前对话的附件更新完成';
      notifyListeners();
      return false;
    }
    if (proposalActionPending ||
        studyPlanActionPending ||
        isMovingConversation) {
      return false;
    }
    if (targetScope.isUnavailableLearningSpace) {
      errorMessage = '目标学习空间不可用';
      notifyListeners();
      return false;
    }

    final targetConversationId = active.conversation.conversationId;
    final oldScope = active.conversation.scope;
    if (oldScope == targetScope) {
      return true;
    }

    isMovingConversation = true;
    errorMessage = null;
    notifyListeners();

    final MoveConversationResult result;
    try {
      result = await service.moveConversation(
        conversationId: targetConversationId,
        targetScope: targetScope,
      );
    } on ConversationException catch (e) {
      isMovingConversation = false;
      errorMessage = switch (e.failure) {
        ConversationFailure.projectNotFound => '目标学习空间已不存在，请刷新后重试',
        ConversationFailure.conversationNotFound => '该对话已不存在',
        ConversationFailure.scopeUnavailable => '目标学习空间不可用',
        ConversationFailure.temporarilyUnavailable => '暂时无法移动对话，请稍后重试',
        _ => conversationWriteSafeError,
      };
      notifyListeners();
      return false;
    } catch (_) {
      isMovingConversation = false;
      errorMessage = conversationWriteSafeError;
      notifyListeners();
      return false;
    }

    if (!result.moved) {
      isMovingConversation = false;
      notifyListeners();
      return true;
    }

    if (activeThread?.conversation.conversationId == targetConversationId) {
      activeThread = ConversationThreadSlice(
        conversation: result.conversation,
        messages: activeThread!.messages,
        files: activeThread!.files,
        hasMoreBefore: activeThread!.hasMoreBefore,
        nextBeforeSequence: activeThread!.nextBeforeSequence,
      );
      _threadRevision++;
    }

    _retryConversationId = null;
    _retryUserMessageId = null;
    retrievalApprovedForNextTurn = false;

    // Phase B — best-effort projection refresh
    try {
      await _refreshLists(projectIds: {
        oldScope.projectId,
        result.conversation.scope.projectId,
      });
    } finally {
      isMovingConversation = false;
      notifyListeners();
    }

    return true;
  }

  Future<bool> openConversation(
    String conversationId, {
    bool Function()? canOpen,
  }) async {
    // A later selection supersedes its predecessor even when admission fails.
    _pendingOpen = null;
    if (!canChangeConversation) {
      errorMessage = isMovingConversation ? '请等待对话移动完成' : '请先停止当前生成';
      notifyListeners();
      return false;
    }
    if (_pendingAttachmentWrites.contains(conversationId)) {
      errorMessage = '请等待当前对话的附件更新完成';
      notifyListeners();
      return false;
    }
    final request = (conversationId: conversationId, token: Object());
    bool canPublish() =>
        _pendingOpen == request &&
        canChangeConversation &&
        (canOpen?.call() ?? true);
    _pendingOpen = request;
    _pendingOlderPage = null;
    errorMessage = null;
    notifyListeners();
    try {
      final loaded = await service.loadConversation(
        conversationId: conversationId,
      );
      if (!canPublish()) return false;
      final switching =
          activeThread?.conversation.conversationId != conversationId;
      if (switching) _rememberUnsentText();
      _selectionRevision++;
      activeThread = loaded;
      _threadRevision++;
      _draftFiles.clear();
      retrievalApprovedForNextTurn = false;
      _clearTurnPresentation(clearRetry: true);
      artifacts.restoreConversation(conversationId);
      statusMessage = null;
      if (switching) {
        final text = _unsentTextByConversation.remove(conversationId) ?? '';
        composer.value = TextEditingValue(
          text: text,
          selection: TextSelection.collapsed(offset: text.length),
        );
      }
      return true;
    } on ConversationException catch (error) {
      if (canPublish()) errorMessage = _safeReadError(error.failure);
      return false;
    } catch (_) {
      if (canPublish()) errorMessage = conversationReadSafeError;
      return false;
    } finally {
      if (_pendingOpen == request) {
        _pendingOpen = null;
        notifyListeners();
      }
    }
  }

  Future<bool> send(String content) async {
    if (_disposed) return false;
    if (isSending || hasActiveTurn) {
      errorMessage = _agentFailureMessage(AgentTurnFailure.alreadyRunning);
      notifyListeners();
      return false;
    }
    if (isMovingConversation) {
      errorMessage = '请等待对话移动完成';
      notifyListeners();
      return false;
    }
    _pendingOpen = null;
    if (isUpdatingAttachments) {
      errorMessage = '请等待当前对话的附件更新完成';
      notifyListeners();
      return false;
    }
    final selectedId = activeThread?.conversation.conversationId;
    final selection = _selectionRevision;
    final scope = currentScope;
    if (scope.isUnavailableLearningSpace) {
      errorMessage = _safeWriteError(ConversationFailure.scopeUnavailable);
      notifyListeners();
      return false;
    }
    final fileIds =
        selectedFiles.map((file) => file.fileId).toList(growable: false);
    final approvedFileIds =
        retrievalApprovedForNextTurn ? fileIds : const <String>[];
    // A later edit can have the same text as the message being saved.
    var submittedTextIsCurrent = composer.text == content;
    void trackComposerEdit() {
      if (composer.text != content) submittedTextIsCurrent = false;
    }

    composer.addListener(trackComposerEdit);
    isSending = true;
    errorMessage = null;
    statusMessage = null;
    turnFailure = null;
    notifyListeners();

    late final Conversation saved;
    late final ConversationScope savedViewScope;
    late final bool scopeChanged;
    try {
      final configurationFailure = await _loadConfigurationFailure();
      if (!_isCurrentTarget(selectedId, scope)) return false;
      if (configurationFailure != null) {
        _showTurnFailure(configurationFailure);
        return false;
      }
      retrievalApprovedForNextTurn = false;
      late final ConversationMessage target;
      if (selectedId == null) {
        final created = await service.startWithUserMessage(
          scope: scope,
          content: content,
          fileIds: fileIds,
        );
        if (!_isCurrentTarget(selectedId, scope)) return false;
        activeThread = created;
        saved = created.conversation;
        target = created.messages.last;
        _draftFiles.clear();
      } else {
        final appended = await service.appendUserMessage(
          conversationId: selectedId,
          content: content,
        );
        if (!_isCurrentTarget(selectedId, scope)) return false;
        final active = activeThread!;
        saved = appended.conversation;
        target = appended.message;
        activeThread = ConversationThreadSlice(
          conversation: appended.conversation,
          messages: <ConversationMessage>[...active.messages, target],
          files: active.files,
          hasMoreBefore: active.hasMoreBefore,
          nextBeforeSequence: active.nextBeforeSequence,
        );
      }
      _threadRevision++;
      if (submittedTextIsCurrent) composer.clear();
      // Clearing the input can synchronously invalidate this scope.
      if (_disposed ||
          activeThread?.conversation.conversationId != saved.conversationId) {
        return false;
      }
      savedViewScope = currentScope;
      scopeChanged = saved.scope != scope || savedViewScope != scope;
      if (scopeChanged) {
        _clearTurnPresentation(clearRetry: true);
        errorMessage = '消息已保存，对话范围已变更，请确认后再继续';
      } else {
        _retryConversationId = saved.conversationId;
        _retryUserMessageId = target.messageId;
        try {
          _beginTurn(
            conversationId: saved.conversationId,
            userMessageId: target.messageId,
            scope: saved.scope,
            approvedFileIds: approvedFileIds,
          );
        } catch (_) {
          _showTurnFailure(AgentTurnFailure.internalError);
        }
      }
    } on ConversationException catch (error) {
      if (_isCurrentTarget(selectedId, scope)) {
        errorMessage = selectedId == null &&
                error.failure == ConversationFailure.fileNotFound
            ? '所选文件已不存在，请移除已删除的附件后重试'
            : _safeWriteError(error.failure);
      }
      return false;
    } catch (_) {
      if (_isCurrentTarget(selectedId, scope)) {
        errorMessage = conversationWriteSafeError;
      }
      return false;
    } finally {
      composer.removeListener(trackComposerEdit);
      if (!hasActiveTurn) {
        isSending = false;
        notifyListeners();
      }
    }
    await _refreshLists(
      projectIds: [saved.scope.projectId],
      onError: (_) {
        if (selection == _selectionRevision &&
            !scopeChanged &&
            _isCurrentTarget(saved.conversationId, scope)) {
          errorMessage = conversationReadSafeError;
        }
      },
    );
    notifyListeners();
    return selection == _selectionRevision &&
        _isCurrentTarget(saved.conversationId, savedViewScope);
  }

  bool _isCurrentTarget(String? id, ConversationScope scope) =>
      !_disposed &&
      activeThread?.conversation.conversationId == id &&
      currentScope == scope;

  Future<bool> retryLastTurn() async {
    if (isMovingConversation) {
      return false;
    }
    final conversationId = _retryConversationId;
    final userMessageId = _retryUserMessageId;
    if (!canRetry || conversationId == null || userMessageId == null) {
      return false;
    }
    _pendingOpen = null;
    final scope = currentScope;
    isSending = true;
    errorMessage = null;
    statusMessage = null;
    transientAssistantText = '';
    turnFailure = null;
    notifyListeners();
    final configurationFailure = await _loadConfigurationFailure();
    if (!_isCurrentTarget(conversationId, scope)) {
      isSending = false;
      notifyListeners();
      return false;
    }
    if (configurationFailure != null) {
      isSending = false;
      _showTurnFailure(configurationFailure);
      notifyListeners();
      return false;
    }
    try {
      _beginTurn(
          conversationId: conversationId,
          userMessageId: userMessageId,
          scope: scope);
      return true;
    } catch (_) {
      isSending = false;
      _showTurnFailure(AgentTurnFailure.internalError);
      notifyListeners();
      return false;
    }
  }

  void cancelActiveTurn() {
    final session = _activeSession;
    if (session == null) return;
    session.cancel();
    statusMessage = '正在停止生成…';
    notifyListeners();
  }

  void _beginTurn({
    required String conversationId,
    required String userMessageId,
    required ConversationScope scope,
    List<String> approvedFileIds = const <String>[],
  }) {
    final epoch = ++_turnEpoch;
    transientAssistantText = '';
    activeToolName = null;
    artifacts.restoreConversation(conversationId);
    turnFailure = null;
    turnPhase = AssistantTurnPhase.thinking;
    final retrievalStarter = _startRetrievalTurn;
    final session = approvedFileIds.isNotEmpty && retrievalStarter != null
        ? retrievalStarter(
            conversationId: conversationId,
            userMessageId: userMessageId,
            approval: RetrievalEgressApproval(approvedFileIds),
          )
        : _startAgentTurn(
            conversationId: conversationId,
            userMessageId: userMessageId,
          );
    // OBS-1: the diagnostic id is stable from turn creation onward; the
    // Presentation never invents its own id.
    _activeDiagnosticId = session.diagnosticId;
    _activeSession = session;
    _turnEvents = session.events.listen(
      (event) => _projectTurnEvent(
          event, session, epoch, conversationId, userMessageId),
      onError: (_) {},
    );
    unawaited(_awaitTurnResult(session, epoch, scope));
    notifyListeners();
  }

  void _projectTurnEvent(
    AgentTurnEvent event,
    AgentTurnSession session,
    int epoch,
    String conversationId,
    String userMessageId,
  ) {
    if (_activeSession != session || _turnEpoch != epoch || _disposed) return;
    switch (event) {
      case AgentTurnTextDelta(:final text):
        final wasStreaming = turnPhase == AssistantTurnPhase.streaming;
        final hadText = transientAssistantText.isNotEmpty;
        transientAssistantText += text;
        turnPhase = AssistantTurnPhase.streaming;
        if (wasStreaming && hadText) {
          _streamingTextChanges.notifyListeners();
          return;
        }
      case AgentTurnWebSearchEvent(:final isSearching):
        turnPhase = isSearching
            ? AssistantTurnPhase.searchingWeb
            : transientAssistantText.isEmpty
                ? AssistantTurnPhase.thinking
                : AssistantTurnPhase.streaming;
      case AgentTurnToolCall(:final name):
        activeToolName = name;
        turnPhase = AssistantTurnPhase.usingLocalTool;
      case AgentTurnProposalStaged() || AgentTurnStudyPlanDraftStaged():
        artifacts.projectTurnArtifact(event,
            conversationId: conversationId, userMessageId: userMessageId);
      case AgentTurnCompleted() || AgentTurnFailedEvent():
        return;
    }
    notifyListeners();
  }

  Future<void> _awaitTurnResult(
      AgentTurnSession session, int epoch, ConversationScope scope) async {
    AgentTurnResult result;
    try {
      result = await session.result;
    } catch (_) {
      result = const AgentTurnFailed(AgentTurnFailure.internalError);
    }
    if (_activeSession != session || _turnEpoch != epoch) return;
    await _turnEvents?.cancel();
    if (_activeSession != session || _turnEpoch != epoch) return;
    _turnEvents = null;
    _activeSession = null;
    isSending = false;

    switch (result) {
      case AgentTurnSuccess(:final assistantMessage) ||
            AgentTurnAlreadyCompleted(:final assistantMessage):
        turnPhase = AssistantTurnPhase.saving;
        notifyListeners();
        if (_disposed) return;
        _showPersistedAssistant(assistantMessage);
        transientAssistantText = '';
        activeToolName = null;
        turnFailure = null;
        turnPhase = AssistantTurnPhase.idle;
        statusMessage = null;
        await _refreshLists(
            projectIds: [scope.projectId],
            onError: (_) {
              if (_turnEpoch == epoch &&
                  _isCurrentTarget(assistantMessage.conversationId, scope)) {
                errorMessage = conversationReadSafeError;
              }
            });
      case AgentTurnFailed(:final failure, :final summary):
        _showTurnFailure(failure, summary: summary);
    }
    if (!_disposed) notifyListeners();
  }

  void _showPersistedAssistant(ConversationMessage message) {
    final active = activeThread;
    if (active == null ||
        active.conversation.conversationId != message.conversationId ||
        active.messages.any(
          (candidate) => candidate.messageId == message.messageId,
        )) {
      return;
    }
    final messages = <ConversationMessage>[...active.messages, message]
      ..sort((left, right) => left.sequence.compareTo(right.sequence));
    activeThread = ConversationThreadSlice(
      conversation: active.conversation,
      messages: messages,
      files: active.files,
      hasMoreBefore: active.hasMoreBefore,
      nextBeforeSequence: active.nextBeforeSequence,
    );
    _threadRevision++;
  }

  void _showTurnFailure(AgentTurnFailure failure,
      {DiagnosticSummary? summary}) {
    turnFailure = failure;
    turnPhase = failure == AgentTurnFailure.cancelled
        ? AssistantTurnPhase.cancelled
        : AssistantTurnPhase.failed;
    errorMessage = _agentFailureMessage(failure);
    statusMessage = failure == AgentTurnFailure.cancelled ? '已停止生成' : null;
    final diagnosticId = _activeDiagnosticId;
    final candidate = summary ??
        (diagnosticId == null
            ? null
            : DiagnosticSummary(
                diagnosticId: diagnosticId,
                operation: 'agent_turn',
                failure: failure.name,
              ));
    // OBS-1: only a strictly valid correlation id may surface the diagnostic
    // number and the copy affordance.
    turnDiagnostic = candidate != null &&
            DiagnosticSummaryFormatter.isValidDiagnosticId(
              candidate.diagnosticId,
            )
        ? candidate
        : null;
  }

  Future<AgentTurnFailure?> _loadConfigurationFailure() async {
    try {
      await _agentSettingsService.validatePrimaryProfile();
      return null;
    } on AgentConfigException catch (error) {
      return switch (error.failure) {
        AgentConfigFailure.unconfigured ||
        AgentConfigFailure.corruptStoredConfig =>
          AgentTurnFailure.agentUnconfigured,
        AgentConfigFailure.profileNotFound ||
        AgentConfigFailure.profileIncomplete =>
          AgentTurnFailure.profileUnavailable,
        AgentConfigFailure.temporarilyUnavailable =>
          AgentTurnFailure.temporarilyUnavailable,
        AgentConfigFailure.invalidInput => AgentTurnFailure.internalError,
      };
    } catch (_) {
      return AgentTurnFailure.temporarilyUnavailable;
    }
  }

  Future<void> loadOlderMessages() async {
    final active = activeThread;
    final before = active?.nextBeforeSequence;
    if (_disposed ||
        _pendingOpen != null ||
        isLoadingOlder ||
        active == null ||
        !active.hasMoreBefore ||
        before == null) {
      return;
    }
    final request = (
      conversationId: active.conversation.conversationId,
      revision: _threadRevision,
      beforeSequence: before,
      token: Object(),
    );
    _pendingOlderPage = request;
    errorMessage = null;
    notifyListeners();

    ConversationThreadSlice? older;
    String? readError;
    try {
      older = await service.loadConversation(
        conversationId: request.conversationId,
        beforeSequence: before,
      );
    } on ConversationException catch (error) {
      readError = _safeReadError(error.failure);
    } catch (_) {
      readError = conversationReadSafeError;
    }

    // A failed switch can leave a newer request on this exact same cursor.
    if (_pendingOlderPage != request) return;
    final current = activeThread;
    final ownsCurrentPage = isLoadingOlder;
    _pendingOlderPage = null;
    if (!ownsCurrentPage || current == null) return;
    if (older != null) {
      activeThread = ConversationThreadSlice(
        conversation: older.conversation,
        messages: <ConversationMessage>[...older.messages, ...current.messages],
        files: older.files,
        hasMoreBefore: older.hasMoreBefore,
        nextBeforeSequence: older.nextBeforeSequence,
      );
      _threadRevision++;
    } else {
      errorMessage = readError;
    }
    notifyListeners();
  }

  Future<bool> toggleFile(String fileId) async {
    if (!canChangeConversation || isUpdatingAttachments) return false;
    if (isDraft) {
      if (_draftFiles.remove(fileId) == null) {
        final file =
            attachableFiles.where((file) => file.fileId == fileId).firstOrNull;
        if (file == null) return false;
        _draftFiles[fileId] = file;
      }
      retrievalApprovedForNextTurn = false;
      errorMessage = null;
      notifyListeners();
      return true;
    }
    retrievalApprovedForNextTurn = false;
    final selected = activeThread!;
    final conversationId = selected.conversation.conversationId;
    final scope = selected.conversation.scope;
    final exists = selected.files.any((file) => file.fileId == fileId);
    if (_pendingOpen?.conversationId == conversationId) _pendingOpen = null;
    _pendingAttachmentWrites.add(conversationId);
    notifyListeners();
    try {
      final Conversation conversation;
      ConversationFileRef? attachedFile;
      if (exists) {
        final result = await service.detachFile(
          conversationId: conversationId,
          fileId: fileId,
        );
        conversation = result.conversation;
      } else {
        final result = await service.attachFile(
          conversationId: conversationId,
          fileId: fileId,
        );
        conversation = result.conversation;
        attachedFile = result.file;
      }
      final active = activeThread;
      if (_disposed ||
          active == null ||
          active.conversation.conversationId != conversationId) {
        return true;
      }
      if (active.conversation.scope == scope && conversation.scope != scope) {
        _retryConversationId = null;
        _retryUserMessageId = null;
        retrievalApprovedForNextTurn = false;
      }
      activeThread = ConversationThreadSlice(
        // Project deletion can orphan the thread while this file write settles.
        conversation: active.conversation.scope == scope
            ? conversation
            : active.conversation,
        messages: active.messages,
        files: <ConversationFileRef>[
          ...active.files.where((file) => file.fileId != fileId),
          if (attachedFile != null) attachedFile,
        ],
        hasMoreBefore: active.hasMoreBefore,
        nextBeforeSequence: active.nextBeforeSequence,
      );
      _threadRevision++;
      errorMessage = null;
      return await _refreshLists(onError: (error) {
        if (_isCurrentTarget(conversationId, scope)) {
          errorMessage = error is ConversationException
              ? _safeWriteError(error.failure)
              : conversationWriteSafeError;
        }
      });
    } on ConversationException catch (error) {
      if (_isCurrentTarget(conversationId, scope)) {
        errorMessage = _safeWriteError(error.failure);
      }
      return false;
    } catch (_) {
      if (_isCurrentTarget(conversationId, scope)) {
        errorMessage = conversationWriteSafeError;
      }
      return false;
    } finally {
      _pendingAttachmentWrites.remove(conversationId);
      notifyListeners();
    }
  }

  void setRetrievalApproval(bool approved) {
    if (!canChangeConversation || isUpdatingAttachments) return;
    retrievalApprovedForNextTurn = approved && selectedFiles.isNotEmpty;
    notifyListeners();
  }

  Future<void> approveProposal() => artifacts.approveProposal();
  void rejectProposal() => artifacts.rejectProposal();
  Future<void> initiateAdoptStudyPlan() => artifacts.initiateAdoptStudyPlan();
  Future<void> confirmReplacement() => artifacts.confirmReplacement();
  void cancelReplacement() => artifacts.cancelReplacement();
  void rejectStudyPlan() => artifacts.rejectStudyPlan();

  Future<bool> deleteConversation(String conversationId) async {
    if (_disposed) return false;
    if (hasActiveTurn || isSending) {
      errorMessage = '请先停止当前生成';
      notifyListeners();
      return false;
    }
    if (isMovingConversation) {
      errorMessage = '请等待对话移动完成';
      notifyListeners();
      return false;
    }

    try {
      await service.deleteConversation(conversationId);
    } on ConversationException catch (error) {
      errorMessage = _safeWriteError(error.failure);
      notifyListeners();
      return false;
    } catch (_) {
      errorMessage = conversationWriteSafeError;
      notifyListeners();
      return false;
    }

    if (_disposed) return true;
    if (_pendingOpen?.conversationId == conversationId) _pendingOpen = null;
    _unsentTextByConversation.remove(conversationId);
    artifacts.forgetConversation(conversationId);
    if (_retryConversationId == conversationId) {
      _retryConversationId = null;
      _retryUserMessageId = null;
    }
    if (activeThread?.conversation.conversationId == conversationId) {
      _selectionRevision++;
      artifacts.clearPresentation();
      activeThread = null;
      _threadRevision++;
      draftScope = ConversationScope.global();
      _draftFiles.clear();
      retrievalApprovedForNextTurn = false;
      composer.clear();
    }

    await _refreshLists();
    notifyListeners();
    return true;
  }

  Future<bool> deleteActiveConversation() async {
    final active = activeThread;
    if (active == null) return false;
    return deleteConversation(active.conversation.conversationId);
  }

  Future<void> loadProjectConversations(String projectId) async {
    if (_disposed || !loadingProjectIds.add(projectId)) return;
    final read = _readProject(projectId, _reportListReadError);
    notifyListeners();
    await read;
    notifyListeners();
  }

  Future<void> refreshAfterProjectDeleted(String projectId) async {
    if (_disposed) return;
    _projectListRequests.remove(projectId);
    loadingProjectIds.remove(projectId);
    projectConversations.remove(projectId);
    final active = activeThread;
    try {
      await Future.wait([
        if (active != null && active.conversation.scope.projectId == projectId)
          _refreshOrphanedThread(active),
        _refreshLists(),
      ]);
    } catch (_) {
      errorMessage = conversationReadSafeError;
    }
    notifyListeners();
  }

  Future<void> _refreshOrphanedThread(ConversationThreadSlice active) async {
    final conversation = active.conversation;
    final conversationId = conversation.conversationId;
    final orphan = ConversationScope.unavailableLearningSpace();
    if (_pendingOpen?.conversationId == conversationId) _pendingOpen = null;
    _retryConversationId = null;
    _retryUserMessageId = null;
    retrievalApprovedForNextTurn = false;
    activeThread = ConversationThreadSlice(
      conversation: conversation.withScope(
          scope: orphan, updatedAt: conversation.updatedAt),
      messages: active.messages,
      files: active.files,
      hasMoreBefore: active.hasMoreBefore,
      nextBeforeSequence: active.nextBeforeSequence,
    );
    final revision = ++_threadRevision;
    notifyListeners();
    // A confirmed deletion invalidates the old scope even if this read fails.
    try {
      final stored =
          await service.loadConversation(conversationId: conversationId);
      if (_threadRevision == revision &&
          _isCurrentTarget(conversationId, orphan)) {
        activeThread = stored;
        _threadRevision++;
      }
    } catch (_) {
      if (_threadRevision == revision &&
          _isCurrentTarget(conversationId, orphan)) {
        errorMessage = conversationReadSafeError;
      }
    }
  }

  Future<bool> _refreshLists({
    Iterable<String?>? projectIds,
    void Function(Object)? onError,
  }) async {
    if (_disposed) return false;
    var succeeded = true;
    void report(Object error) {
      succeeded = false;
      (onError ?? _reportListReadError)(error);
    }

    // A first expansion in flight also needs a post-mutation snapshot.
    final candidates =
        projectIds ?? {...projectConversations.keys, ...loadingProjectIds};
    final recentRead = _readRecent(report);
    Future<void>? lastProjectRead;
    for (final id in candidates) {
      if (id != null &&
          (projectConversations.containsKey(id) ||
              loadingProjectIds.contains(id))) {
        // Claim each target now, but keep multi-space refreshes serial.
        lastProjectRead = _readProject(id, report, after: lastProjectRead);
      }
    }
    await Future.wait(
        [recentRead, if (lastProjectRead != null) lastProjectRead]);
    return succeeded;
  }

  void _reportListReadError(Object _) {
    errorMessage = conversationReadSafeError;
  }

  Future<void> _readRecent(void Function(Object) onError) async {
    final revision = ++_recentRevision;
    try {
      final updated = await service.listRecentConversations();
      if (!_disposed && revision == _recentRevision) recent = updated;
    } catch (error) {
      if (!_disposed && revision == _recentRevision) onError(error);
    } finally {
      if (!_disposed && revision == _recentRevision && _loadingRecent) {
        _loadingRecent = false;
        notifyListeners();
      }
    }
  }

  Future<void> _readProject(String projectId, void Function(Object) onError,
      {Future<void>? after}) async {
    final request = Object();
    _projectListRequests[projectId] = request;
    try {
      if (after != null) {
        await after;
        if (_projectListRequests[projectId] != request) return;
      }
      final updated =
          await service.listConversationsForProject(projectId: projectId);
      if (_projectListRequests[projectId] == request) {
        projectConversations[projectId] = updated;
      }
    } catch (error) {
      if (_projectListRequests[projectId] == request) onError(error);
    } finally {
      if (_projectListRequests[projectId] == request) {
        _projectListRequests.remove(projectId);
        loadingProjectIds.remove(projectId);
      }
    }
  }

  void _clearTurnPresentation({required bool clearRetry}) {
    transientAssistantText = '';
    activeToolName = null;
    artifacts.clearPresentation();
    turnFailure = null;
    turnDiagnostic = null;
    _activeDiagnosticId = null;
    turnPhase = AssistantTurnPhase.idle;
    if (clearRetry) {
      _retryConversationId = null;
      _retryUserMessageId = null;
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _selectionRevision++;
    _loadingRecent = false;
    _pendingFilePickerSelection = null;
    _projectListRequests.clear();
    loadingProjectIds.clear();
    _pendingOpen = null;
    _pendingOlderPage = null;
    _unsentTextByConversation.clear();
    composer.dispose();
    artifacts.removeListener(_handleArtifactsChanged);
    artifacts.dispose();
    _streamingTextChanges.dispose();
    _turnEpoch++;
    _activeSession?.cancel();
    _activeSession = null;
    unawaited(_turnEvents?.cancel());
    _turnEvents = null;
    super.dispose();
  }

  String _safeReadError(ConversationFailure failure) {
    return switch (failure) {
      ConversationFailure.conversationNotFound => '对话已不存在',
      ConversationFailure.scopeUnavailable => '原学习空间已删除',
      _ => conversationReadSafeError,
    };
  }

  String _safeWriteError(ConversationFailure failure) {
    return switch (failure) {
      ConversationFailure.invalidInput => '消息内容不能为空',
      ConversationFailure.conversationNotFound => '对话已不存在',
      ConversationFailure.projectNotFound => '学习空间已不存在，请重新选择范围',
      ConversationFailure.fileNotFound => '文件已不存在，请刷新后重试',
      ConversationFailure.scopeUnavailable => '原学习空间已删除，请新建对话',
      _ => conversationWriteSafeError,
    };
  }
}

String _agentFailureMessage(AgentTurnFailure failure) {
  return switch (failure) {
    AgentTurnFailure.invalidTarget => '无法确认要回复的消息，请重新打开对话',
    AgentTurnFailure.alreadyRunning => 'Shiroha 正在回复当前对话',
    AgentTurnFailure.conversationUnavailable => '对话已删除，回复未保存',
    AgentTurnFailure.scopeUnavailable => '学习空间已删除，无法保存回复',
    AgentTurnFailure.agentUnconfigured => '请先在“我的”中配置 Shiroha Agent',
    AgentTurnFailure.profileUnavailable => 'Shiroha Agent 的主模型配置不可用',
    AgentTurnFailure.unsupportedModel ||
    AgentTurnFailure.unsupportedCapability =>
      '当前模型暂不支持 Shiroha Agent',
    AgentTurnFailure.authentication => 'API 认证失败，请检查模型配置',
    AgentTurnFailure.rateLimited => '请求过于频繁，请稍后重试',
    AgentTurnFailure.temporarilyUnavailable => '服务暂时不可用，请稍后重试',
    AgentTurnFailure.timeout => '生成超时，请重试',
    AgentTurnFailure.cancelled => '已停止生成',
    AgentTurnFailure.toolLimitExceeded => '学习工具调用达到限制，请简化问题后重试',
    AgentTurnFailure.historyLimitExceeded => '当前消息过长，无法生成回复',
    AgentTurnFailure.providerMalformed => '模型返回异常，请重试',
    AgentTurnFailure.persistenceFailed => '保存回复失败，请重试',
    AgentTurnFailure.internalError => '生成失败，请稍后重试',
  };
}

String _toolStatus(String? toolName) {
  return switch (toolName) {
    'search_questions' => '正在搜索题目…',
    'get_study_overview' || 'get_due_review_summary' => '正在读取学习概览…',
    'list_question_banks' => '正在读取题库…',
    'get_question_detail' => '正在读取题目详情…',
    'get_weak_questions' => '正在查询薄弱题目…',
    _ => '正在查询学习数据…',
  };
}
