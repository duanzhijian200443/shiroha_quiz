part of 'agent_runtime_test.dart';

enum _RetrievalHistoryCase {
  authorized,
  detachedAfterPruning,
  laterUserMessage,
  providerChanged,
  sameProfileCredentialChanged,
  checkFailed,
  cancelledDuringCheck,
  deadlineDuringCheck,
  historyTimerFirst,
  historyTimerAfterSend,
  authorityTimeout,
  noPassages,
  deniedBeforeFirstSend,
  projectRemovalDuringProfile,
  attachmentRemovalDuringProfile,
  newUserDuringProfile,
  profileSwitchDuringProfile,
  unrelatedCommitDuringProfile,
  missingAdmission,
}

void _retrievalContinuationTests() {
  test('file history observes a commit on another SQLite connection', () async {
    final store = await _historyStore(fileBacked: true);
    final db = await DatabaseHelper.instance.database;
    await db.execute('CREATE TABLE witness_fixture (allowed INTEGER NOT NULL)');
    await db.insert('witness_fixture', {'allowed': 1});
    final peer = await databaseFactory.openDatabase(db.path,
        options: OpenDatabaseOptions(singleInstance: false));
    addTearDown(peer.close);
    var validations = 0;
    var sends = 0;
    final admitted = await store.admitFileHistory(() async {
      final rows = await db.query('witness_fixture');
      if (++validations == 1) {
        await peer.update('witness_fixture', {'allowed': 0});
      }
      return rows.single['allowed'] == 1;
    }, () {
      sends++;
      return true;
    });
    expect(admitted, isFalse);
    expect(validations, 2);
    expect(sends, 0);
  });

  test('file history refuses a replaced connection and bounds repeated changes',
      () async {
    final store = await _historyStore();
    final helper = DatabaseHelper.instance;
    var validations = 0;
    var sends = 0;
    bool admit() {
      sends++;
      return true;
    }

    expect(
        await store.admitFileHistory(() async {
          validations++;
          await helper.saveSetting('witness_fixture', '$validations');
          return true;
        }, admit),
        isFalse);
    expect(validations, 2);
    expect(
        await store.admitFileHistory(() async {
          await helper.close();
          await helper.database;
          return true;
        }, admit),
        isFalse);
    expect(sends, 0);
  });

  test('file history releases the SQLite transaction before the HTTP response',
      () async {
    final store = await _historyStore();
    final request = AgentProviderRequest(
        systemPrompt: 'fixture',
        messages: [
          AgentProviderMessage(
              role: AgentProviderMessageRole.user, content: 'fixture')
        ],
        temperature: 1,
        reasoningEffort: AgentReasoningEffort.high,
        admitFileHistory: (send) =>
            store.admitFileHistory(() async => true, () {
              send();
              return true;
            }));
    await request
        .startTransport(
            () => DatabaseHelper.instance.saveSetting('witness_fixture', 'ok'))
        .timeout(const Duration(seconds: 5));
    expect(await DatabaseHelper.instance.getSetting('witness_fixture'), 'ok');
  });

  for (final scenario in _RetrievalHistoryCase.values) {
    test('same-provider retrieval at the HTTP boundary: ${scenario.name}',
        () async {
      const passage = 'synthetic approved passage';
      final sentRetrieval = <List<String>>[];
      final store = await _historyStore();
      final projects = ProjectService(
          repository: SqliteProjectRepository(),
          projectIdFactory: () => 'project-a');
      await projects.createProject(displayName: 'fixture');
      await LibraryFileRepository().save(LibraryFile(
          fileId: 'file-1',
          displayName: 'fixture',
          mimeType: 'text/plain',
          sizeBytes: 1,
          sha256: 'a' * 64,
          storageKey: 'library/file-1',
          createdAt: DateTime.utc(2026)));
      await projects.attachFile(projectId: 'project-a', fileId: 'file-1');
      final grantChecked = Completer<void>();
      final finishCheck = Completer<void>();
      late Future<bool> lateAdmission;
      var inHistoryGate = false;
      final afterSend = scenario == _RetrievalHistoryCase.historyTimerAfterSend;
      Future<bool> hold(bool allowed) async {
        expect(allowed, isTrue);
        grantChecked.complete();
        await finishCheck.future;
        return allowed;
      }

      Future<bool> holdHistoryCheck(
          Future<bool> Function() validate, bool Function() admit) {
        inHistoryGate = true;
        return lateAdmission = afterSend
            ? store.admitFileHistory(validate, admit).then(hold)
            : store.admitFileHistory(() async => hold(await validate()), admit);
      }

      final harness = _Harness(
        wireRetrieval: true,
        configOverride: store,
        conversationOverride: scenario == _RetrievalHistoryCase.checkFailed
            ? null
            : SqliteConversationRepository(),
        admitFileHistory: switch (scenario) {
          _RetrievalHistoryCase.missingAdmission => null,
          _RetrievalHistoryCase.historyTimerFirst ||
          _RetrievalHistoryCase.historyTimerAfterSend =>
            holdHistoryCheck,
          _RetrievalHistoryCase.authorityTimeout => (_, __) =>
              Future.error(TimeoutException('fixture')),
          _ => store.admitFileHistory,
        },
        fallbackProfileId: 'profile-b',
        limits: AgentRuntimeLimits(
            turnTimeout: scenario == _RetrievalHistoryCase.deadlineDuringCheck
                ? const Duration(seconds: 1)
                : const Duration(seconds: 120),
            maxHistoryMessages:
                scenario == _RetrievalHistoryCase.detachedAfterPruning
                    ? 2
                    : 40),
        primaryProviderFactory: (config) => DeepSeekResponsesProvider(
            profile: config.profile,
            clientFactory: () => MockClient((request) async {
                  final input = jsonDecode(request.body)['input'] as List;
                  sentRetrieval.add([
                    for (final item in input.whereType<Map>())
                      if (item['type'] == 'function_call_output' &&
                          item['call_id'] == 'retrieve')
                        item['output'] as String,
                  ]);
                  final events = switch (sentRetrieval.length) {
                    1 => _toolEvent(
                            'retrieve',
                            AgentRetrievalToolCatalog.toolName,
                            '{"query":"function","file_ids":["file-1"]}') +
                        (scenario == _RetrievalHistoryCase.deniedBeforeFirstSend
                            ? _toolEvent(
                                'same-batch', 'get_study_overview', '{}')
                            : ''),
                    2 => _toolEvent('study', 'list_question_banks', '{}'),
                    _ =>
                      _sseEvent('response.output_text.delta', {'delta': 'OK'}),
                  };
                  return http.Response(
                      events +
                          _sseEvent('response.completed', {
                            'response': {
                              'id': 'response-${sentRetrieval.length}'
                            }
                          }),
                      200);
                })),
      );
      await store.writeAgentConfig(harness.configStore.encoded!);
      harness.retrievalScope.projectFiles = projects.listProjectFileIds;
      final (cid, mid) = await harness.seedUser('fixture',
          scope: ConversationScope.learningSpace('project-a'),
          fileIds: const ['file-1']);
      if (scenario != _RetrievalHistoryCase.noPassages) {
        harness.retrievalIndex.hits = [_runtimeHit(passage)];
      }
      harness.retrievalIndex.buildEffect = RetrievalBuildEffect.derivedCache;
      var commitsDuringProfile = 0;
      Future<void> switchProfile() =>
          store.writeAgentConfig(AgentConfigCodec().encode(AgentConfig(
              mainProfileId: 'profile-b',
              providerKind: AgentProviderKind.deepSeekResponses)));
      harness.dispatcher.onDispatch = (_) async {
        switch (scenario) {
          case _RetrievalHistoryCase.detachedAfterPruning:
          case _RetrievalHistoryCase.noPassages:
          case _RetrievalHistoryCase.deniedBeforeFirstSend:
            await harness.conversationService
                .detachFile(conversationId: cid, fileId: 'file-1');
          case _RetrievalHistoryCase.laterUserMessage:
            await harness.appendUser(cid, 'next request');
          case _RetrievalHistoryCase.providerChanged:
            await switchProfile();
          case _RetrievalHistoryCase.sameProfileCredentialChanged:
            final original = harness.profileResolver.profile!;
            harness.profileResolver.profile = AgentProviderProfile(
                profileId: original.profileId,
                baseUrl: original.baseUrl,
                modelName: original.modelName,
                apiKey: 'synthetic replacement');
          case _RetrievalHistoryCase.checkFailed:
            harness.repository.loadFailure =
                ConversationFailure.temporarilyUnavailable;
          case _RetrievalHistoryCase.cancelledDuringCheck:
          case _RetrievalHistoryCase.deadlineDuringCheck:
            harness.retrievalScope.stallOnCall =
                harness.retrievalScope.calls + 1;
          case _RetrievalHistoryCase.authorized:
          case _RetrievalHistoryCase.missingAdmission:
          case _RetrievalHistoryCase.historyTimerFirst:
          case _RetrievalHistoryCase.historyTimerAfterSend:
          case _RetrievalHistoryCase.authorityTimeout:
            break;
          default:
            // The production source lookup has settled. Commit a real SQLite
            // mutation while the asynchronous recipient lookup is pending.
            harness.profileResolver.beforeMainRead = () async {
              harness.profileResolver.beforeMainRead = null;
              switch (scenario) {
                case _RetrievalHistoryCase.projectRemovalDuringProfile:
                  await projects.detachFile(
                      projectId: 'project-a', fileId: 'file-1');
                case _RetrievalHistoryCase.attachmentRemovalDuringProfile:
                  await harness.conversationService
                      .detachFile(conversationId: cid, fileId: 'file-1');
                case _RetrievalHistoryCase.newUserDuringProfile:
                  await harness.appendUser(cid, 'next fixture');
                case _RetrievalHistoryCase.profileSwitchDuringProfile:
                  await switchProfile();
                case _RetrievalHistoryCase.unrelatedCommitDuringProfile:
                  await projects.renameProject(
                      projectId: 'project-a', displayName: 'new label');
                default:
                  fail('unexpected fixture');
              }
              commitsDuringProfile++;
            };
        }
      };

      AgentTurnSession start() => harness.runtime.startTurnWithRetrieval(
          conversationId: cid,
          userMessageId: mid,
          approval: RetrievalEgressApproval(const ['file-1']));
      final timerFirst = scenario == _RetrievalHistoryCase.historyTimerFirst;
      final controlTimer = timerFirst || afterSend;
      late void Function() fireHistoryDeadline;
      final session = controlTimer
          ? runZoned(start,
              zoneSpecification: controlFirstTimerWhere(
                  (duration) =>
                      inHistoryGate && duration > const Duration(seconds: 1),
                  (fire) => fireHistoryDeadline = fire))
          : start();
      if (controlTimer) {
        await grantChecked.future.timeout(const Duration(seconds: 5));
        // Fire only the file-history deadline. Both the global timer and the
        // turn's Stopwatch still have ample budget.
        fireHistoryDeadline();
      }
      if (scenario == _RetrievalHistoryCase.cancelledDuringCheck) {
        await harness.retrievalScope.stalled.future
            .timeout(const Duration(seconds: 5));
        session.cancel();
      }
      final result = await session.result.timeout(const Duration(seconds: 5));
      if (controlTimer) {
        finishCheck.complete();
        expect(await lateAdmission, afterSend);
      }
      expect(commitsDuringProfile,
          scenario.name.endsWith('DuringProfile') ? 1 : 0);
      expect(harness.retrievalIndex.searchCalls, 1);
      expect(harness.dispatcher.calls, [
        if (scenario == _RetrievalHistoryCase.deniedBeforeFirstSend)
          ('get_study_overview', '{}'),
        ('list_question_banks', '{}')
      ]);
      expect(harness.fallbackProvider.callCount, 0);
      expect(session.transcript!.completedEffects.single.knownEffect,
          CapabilityEffect.derivedCache);
      expect(sentRetrieval.first, isEmpty);
      final firstOutput = sentRetrieval[1].single;
      switch (scenario) {
        case _RetrievalHistoryCase.authorized:
        case _RetrievalHistoryCase.historyTimerAfterSend:
        case _RetrievalHistoryCase.unrelatedCommitDuringProfile:
        case _RetrievalHistoryCase.noPassages:
        case _RetrievalHistoryCase.deniedBeforeFirstSend:
          expect(result, isA<AgentTurnSuccess>());
          expect(sentRetrieval, hasLength(3));
          expect(sentRetrieval.last, [firstOutput]);
          expect(
              firstOutput,
              afterSend ||
                      scenario == _RetrievalHistoryCase.authorized ||
                      scenario ==
                          _RetrievalHistoryCase.unrelatedCommitDuringProfile
                  ? contains(passage)
                  : isNot(contains(passage)));
          if (scenario == _RetrievalHistoryCase.deniedBeforeFirstSend) {
            expect(jsonDecode(firstOutput)['error']['code'], 'access_denied');
          }
        case _RetrievalHistoryCase.cancelledDuringCheck:
        case _RetrievalHistoryCase.deadlineDuringCheck:
        case _RetrievalHistoryCase.historyTimerFirst:
          if (timerFirst) {
            expect(grantChecked.isCompleted, isTrue);
          } else {
            expect(harness.retrievalScope.stalled.isCompleted, isTrue);
          }
          expect(
              _failureOf(result),
              scenario == _RetrievalHistoryCase.cancelledDuringCheck
                  ? AgentTurnFailure.cancelled
                  : AgentTurnFailure.timeout);
          expect(sentRetrieval, hasLength(2));
          expect(session.transcript!.finalAssistant, isNull);
        default:
          expect(_failureOf(result), AgentTurnFailure.scopeUnavailable);
          expect(sentRetrieval, hasLength(2));
          expect(firstOutput, contains(passage));
          expect(
              (await harness.messagesOf(cid))
                  .where((m) => m.role == ConversationMessageRole.assistant),
              isEmpty);
          final retained = session.transcript!.toolGroups
              .where((g) => g.call.callId == 'retrieve');
          if (scenario == _RetrievalHistoryCase.detachedAfterPruning) {
            expect(retained, isEmpty);
          } else {
            expect(retained.single.receipt.failure,
                CapabilityFailure.accessDenied);
            expect(jsonDecode(retained.single.result.output)['error']['code'],
                'access_denied');
          }
      }
    });
  }
}

Future<SqliteAgentConfigStore> _historyStore({bool fileBacked = false}) async {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;
  await DatabaseHelper.resetRuntimeProfileForTesting();
  if (fileBacked) {
    final temp = await Directory.systemTemp.createTemp('agent_release_');
    addTearDown(() => temp.delete(recursive: true));
    DatabaseHelper.configureRuntimeProfile(DatabaseRuntimeProfile.explicitFile,
        databasePath: temp.path);
  } else {
    DatabaseHelper.configureRuntimeProfile(
        DatabaseRuntimeProfile.isolatedSmokeInMemory);
  }
  addTearDown(DatabaseHelper.resetRuntimeProfileForTesting);
  return SqliteAgentConfigStore();
}

String _toolEvent(String id, String name, String args) =>
    _sseEvent('response.output_item.done', {
      'item': {
        'type': 'function_call',
        'id': id,
        'call_id': id,
        'name': name,
        'arguments': args
      }
    });

String _sseEvent(String type, Map<String, Object?> payload) =>
    'event: $type\ndata: ${jsonEncode(payload)}\n\n';
