import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:shiroha_quiz/application/agent/agent_config.dart';
import 'package:shiroha_quiz/application/agent/agent_config_service.dart';
import 'package:shiroha_quiz/application/agent/agent_provider.dart';
import 'package:shiroha_quiz/application/agent/agent_runtime.dart';
import 'package:shiroha_quiz/application/agent/agent_surface.dart';
import 'package:shiroha_quiz/application/agent/agent_turn.dart';
import 'package:shiroha_quiz/application/conversations/conversation_service.dart';
import 'package:shiroha_quiz/core/database/database_helper.dart';
import 'package:shiroha_quiz/data/persistence/engine_credential_store.dart';
import 'package:shiroha_quiz/data/repositories/agent_config_repository.dart';
import 'package:shiroha_quiz/data/repositories/ai_config_repository.dart';
import 'package:shiroha_quiz/data/repositories/ai_config_store.dart';
import 'package:shiroha_quiz/data/repositories/conversation_repository.dart';
import 'package:shiroha_quiz/data/repositories/registry_agent_profile_repository.dart';
import 'package:shiroha_quiz/domain/ai_config/ai_config_contracts.dart';
import 'package:shiroha_quiz/domain/conversations/conversation.dart';
import 'package:shiroha_quiz/domain/conversations/conversation_message.dart';
import 'package:shiroha_quiz/services/agent/deepseek_agent_model_compatibility_adapter.dart';
import 'package:shiroha_quiz/ui/assistant/conversation_controller.dart';
// ignore: depend_on_referenced_packages
import 'package:sqflite_common/sqflite_logger.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void registerConversationPreflightTests() {
  group('Conversation primary model preflight on SQLite', () {
    const compatibility = DeepSeekAgentModelCompatibilityAdapter();
    final reads = <List<Object?>>[];
    late SqliteAiConfigStore store;
    late SqliteAgentConfigStore configs;
    late RegistryAgentProfileRepository profiles;
    late _Credentials credentials;
    late ConversationService conversations;

    Future<void> addProvider(String id, AiProviderKind kind) =>
        store.insertProvider(AiProviderRecord(
          providerId: id,
          kind: kind,
          displayName: id,
          baseUrl: 'https://fixture.invalid',
          state: AiProviderState.ready,
          revision: 0,
          createdAt: 1,
          updatedAt: 1,
        ));

    Future<void> addModel(String ref, String canonical,
            {String provider = 'ds',
            AiModelAvailability availability =
                AiModelAvailability.available}) =>
        store.saveModel(AiModelRecord(
          modelRef: ref,
          providerId: provider,
          canonicalModelId: canonical,
          displayName: ref,
          availability: availability,
          origin: AiModelOrigin.providerCatalog,
          firstSeenAt: 1,
          lastSeenAt: 1,
        ));

    String config(String primary, {String? fallback}) =>
        const AgentConfigCodec().encode(AgentConfig(
          providerKind: AgentProviderKind.deepSeekResponses,
          mainProfileId: primary,
          fallbackProfileId: fallback,
        ));

    AgentSettingsService settings([AgentConfigStorePort? configStore]) =>
        AgentSettingsService.forTurns(
          configStore: configStore ?? configs,
          profileCatalog: profiles,
          transportCompatibility: compatibility,
        );

    ShirohaAgentRuntime runtimeWith(AgentProviderFactory providerFactory) =>
        ShirohaAgentRuntime(
          conversationService: conversations,
          agentSurface: AgentSurface(const []),
          configResolver: AgentRuntimeConfigResolver(
              configStore: configs,
              profileResolver: profiles,
              transportCompatibility: compatibility),
          providerFactory: providerFactory,
        );

    ConversationController controller(AgentTurnStarter start,
        {AgentConfigStorePort? configStore}) {
      final result = ConversationController(conversations,
          agentSettingsService: settings(configStore), startAgentTurn: start);
      addTearDown(result.dispose);
      return result;
    }

    setUp(() async {
      TestWidgetsFlutterBinding.ensureInitialized();
      sqfliteFfiInit();
      await DatabaseHelper.resetRuntimeProfileForTesting();
      final previous = databaseFactoryOrNull;
      final configRead = RegExp(r'\bFROM (app_settings|ai_\w+)\b');
      // ignore: experimental_member_use
      databaseFactoryOrNull = SqfliteDatabaseFactoryLogger(
        databaseFactoryFfiNoIsolate,
        options: SqfliteLoggerOptions(log: (event) {
          if (event is! SqfliteLoggerSqlEvent ||
              !event.sql.startsWith('SELECT')) {
            return;
          }
          final match = configRead.firstMatch(event.sql);
          if (match != null) reads.add([match.group(1), event.arguments]);
        }),
      );
      addTearDown(() async {
        await DatabaseHelper.resetRuntimeProfileForTesting();
        databaseFactoryOrNull = previous;
      });
      final db = DatabaseHelper.instance;
      store = SqliteAiConfigStore(databaseHelper: db);
      configs = SqliteAgentConfigStore(databaseHelper: db);
      credentials = _Credentials();
      profiles = RegistryAgentProfileRepository(
          aiConfigRepository:
              AiConfigRepository(store: store, credentialStore: credentials));
      var messageId = 0;
      conversations = ConversationService(
        repository: SqliteConversationRepository(databaseHelper: db),
        conversationIdFactory: () => 'thread',
        messageIdFactory: () => 'msg-${++messageId}',
      );
      await addProvider('ds', AiProviderKind.deepseek);
      reads.clear();
    });

    final settingRead = [
      'app_settings',
      [SqliteAgentConfigStore.settingKey]
    ];
    List<List<Object?>> primaryReads(String ref, [String provider = 'ds']) => [
          settingRead,
          [
            'ai_models',
            [ref]
          ],
          [
            'ai_providers',
            [provider]
          ],
          [
            'ai_model_capability_claims',
            [ref]
          ],
        ];

    test('persisted messages keep the SQLite sidebar order and 20-row limits',
        () async {
      await addModel('main', 'deepseek-flash');
      await configs.writeAgentConfig(config('main'));
      final db = await DatabaseHelper.instance.database;
      await db.insert('projects',
          {'project_id': 'A', 'display_name': 'A', 'created_at': 1});
      final scope = ConversationScope.learningSpace('A');
      final ids =
          List.generate(21, (i) => 'seed-${i.toString().padLeft(2, "0")}');
      final sequence = ids.reversed.iterator;
      final seed = ConversationService(
        repository: SqliteConversationRepository(),
        conversationIdFactory: () => sequence.current,
        messageIdFactory: () => 'msg-${sequence.current}',
        clock: () => DateTime.fromMillisecondsSinceEpoch(1, isUtc: true),
      );
      while (sequence.moveNext()) {
        await seed.startWithUserMessage(scope: scope, content: 'seed');
      }
      final pending = Completer<AgentTurnResult>();
      final ui = controller((
              {required conversationId, required userMessageId}) =>
          AgentTurnSession(
              events: const Stream.empty(),
              result: pending.future,
              cancel: () {}));
      await ui.load();
      await ui.loadProjectConversations('A');
      void expectLists(Iterable<String> expected) {
        expect(ui.recent.map((conversation) => conversation.conversationId),
            expected);
        expect(
            ui.projectConversations['A']!
                .map((conversation) => conversation.conversationId),
            expected);
      }

      expectLists(ids.take(20));
      ui.startNew(scope: scope);
      expect(await ui.send('new question'), isTrue);
      final expected = ['thread', ...ids.take(19)];
      expectLists(expected);
      final user = ui.recent.first;
      final reply = await conversations.appendAssistantMessage(
          conversationId: 'thread', content: 'reply');
      pending.complete(AgentTurnSuccess(assistantMessage: reply.message));
      await _until(
          ui,
          () =>
              ui.recent.first == reply.conversation &&
              ui.projectConversations['A']!.first == reply.conversation);
      expect(reply.conversation.updatedAt.isAfter(user.updatedAt), isTrue);
      expectLists(expected);
    });

    for (final size in [1, 10, 100]) {
      test('send and retry point-read just the primary with $size models',
          () async {
        await addModel('main', 'deepseek-flash');
        for (var i = 1; i < size; i++) {
          await addModel('other-$i', 'custom-$i');
        }
        final fallback = size == 1 ? 'deleted' : 'other-1';
        await configs.writeAgentConfig(config('main', fallback: fallback));
        final snapshot = await settings().load();
        expect(snapshot.availableProfiles.single.profileId, 'main');
        expect(snapshot.incompatibleProfiles, hasLength(size - 1));
        expect(snapshot.fallbackUnavailable, isTrue);

        final targets = <String>[];
        final pending = Completer<AgentTurnResult>();
        final ui =
            controller(({required conversationId, required userMessageId}) {
          targets.add(userMessageId);
          return AgentTurnSession(
              events: const Stream.empty(),
              result: pending.future,
              cancel: () {});
        });
        reads.clear();
        expect(await ui.send('test'), isTrue);
        expect(reads, primaryReads('main'));
        reads.clear();
        expect(await ui.send('duplicate'), isFalse);
        expect(await ui.retryLastTurn(), isFalse);
        expect(reads, isEmpty);
        pending.complete(
            const AgentTurnFailed(AgentTurnFailure.temporarilyUnavailable));
        await _until(ui, () => ui.canRetry);
        expect(await ui.retryLastTurn(), isTrue);
        expect(reads, primaryReads('main'));
        expect(credentials.reads, isEmpty);
        expect(targets, ['msg-1', 'msg-1']);
        expect(
            (await conversations.loadConversation(conversationId: 'thread'))
                .messages,
            hasLength(1));
      });
    }

    test(
        'invalid primary blocks before persistence and unrelated corruption is isolated',
        () async {
      final ui = controller((
              {required conversationId, required userMessageId}) =>
          fail('blocked selection started a Turn'));
      Future<void> blocked(AgentTurnFailure failure) async {
        reads.clear();
        expect(await ui.send('keep draft'), isFalse);
        expect(ui.turnFailure, failure);
        expect(ui.activeThread, isNull);
        expect(await conversations.listRecentConversations(), isEmpty);
        expect(credentials.reads, isEmpty);
      }

      await blocked(AgentTurnFailure.agentUnconfigured);
      expect(reads, [settingRead]);
      await configs.writeAgentConfig('invalid');
      await blocked(AgentTurnFailure.agentUnconfigured);
      expect(reads, [settingRead]);

      await configs.writeAgentConfig(config('missing'));
      await blocked(AgentTurnFailure.profileUnavailable);
      await addModel('gone', 'deepseek-flash',
          availability: AiModelAvailability.unavailable);
      await configs.writeAgentConfig(config('gone'));
      await blocked(AgentTurnFailure.profileUnavailable);
      await addModel('near', 'deepseek-flash-extra');
      await configs.writeAgentConfig(config('near'));
      await blocked(AgentTurnFailure.profileUnavailable);
      await addProvider('custom', AiProviderKind.openAiCompatible);
      await addModel('wrong', 'deepseek-flash', provider: 'custom');
      await configs.writeAgentConfig(config('wrong'));
      await blocked(AgentTurnFailure.profileUnavailable);

      final db = await DatabaseHelper.instance.database;
      // Model the owning provider disappearing between the two point reads.
      await db.execute('PRAGMA foreign_keys = OFF');
      try {
        await db.update('ai_models', {'provider_id': 'missing-provider'},
            where: 'model_ref = ?', whereArgs: ['wrong']);
      } finally {
        await db.execute('PRAGMA foreign_keys = ON');
      }
      await blocked(AgentTurnFailure.profileUnavailable);
      expect(reads, [
        settingRead,
        [
          'ai_models',
          ['wrong']
        ],
        [
          'ai_providers',
          ['missing-provider']
        ],
      ]);
      await addModel('main', 'deepseek-v4-pro');
      await configs.writeAgentConfig(config('main'));
      for (final capability in [
        AiModelCapability.textInput,
        AiModelCapability.textOutput,
        AiModelCapability.toolCalling
      ]) {
        await db.insert('ai_model_capability_claims', {
          'model_ref': 'main',
          'capability': capability.storageValue,
          'source': 'providerOfficial',
          'support': 'unsupported',
          'asserted_at': 1,
        });
        await blocked(AgentTurnFailure.profileUnavailable);
        await db.delete('ai_model_capability_claims',
            where: 'model_ref = ?', whereArgs: ['main']);
      }
      // The catalog's summary mapper rejects an empty model label.
      await db.update('ai_models', {'display_name': ''},
          where: 'model_ref = ?', whereArgs: ['near']);
      await configs.writeAgentConfig(config('near'));
      await blocked(AgentTurnFailure.profileUnavailable);
      await configs.writeAgentConfig(config('main', fallback: 'near'));
      final accepted = controller((
              {required conversationId, required userMessageId}) =>
          AgentTurnSession(
              events: const Stream.empty(),
              cancel: () {},
              result: Future.value(
                  const AgentTurnFailed(AgentTurnFailure.cancelled))));
      reads.clear();
      expect(await accepted.send('valid primary'), isTrue);
      expect(accepted.activeThread!.messages.single.messageId, 'msg-1');
      expect(reads, primaryReads('main'));
      expect(credentials.reads, isEmpty);
    });

    for (final table in ['ai_providers', 'ai_model_capability_claims']) {
      test('registry preserves SQLite query failures from $table', () async {
        await addModel('main', 'deepseek-flash');
        credentials.available.add('ds');
        final db = await DatabaseHelper.instance.database;
        await db.execute(
            'CREATE TEMP VIEW $table AS SELECT * FROM missing_fixture_table');
        await expectLater(profiles.readMainProfile('main'),
            throwsA(isA<DatabaseException>()));
        expect(credentials.reads, isEmpty);
        await expectLater(profiles.resolveMainProfile('main'),
            throwsA(isA<DatabaseException>()));
        expect(credentials.reads, table == 'ai_providers' ? isEmpty : ['ds']);
      });
    }

    final longName = {'display_name': 'x' * 201};
    for (final (record, table, key, id, invalidFields) in [
      ('model name', 'ai_models', 'model_ref', 'backup', longName),
      ('provider name', 'ai_providers', 'provider_id', 'backup-ds', longName),
      (
        'model timestamp',
        'ai_models',
        'model_ref',
        'backup',
        {'first_seen_at': 1.5}
      ),
      (
        'provider label type',
        'ai_providers',
        'provider_id',
        'backup-ds',
        {
          'display_name': Uint8List.fromList([120])
        }
      ),
      (
        'capability claim timestamp',
        'ai_model_capability_claims',
        'model_ref',
        'backup',
        {'asserted_at': 1.5}
      ),
    ]) {
      final isClaim = table == 'ai_model_capability_claims';
      group('undecodable $record row', () {
        setUp(() async {
          await addModel('main', 'deepseek-flash');
          await addProvider('backup-ds', AiProviderKind.deepseek);
          await addModel('backup', 'deepseek-v4-pro', provider: 'backup-ds');
          credentials.available.addAll(['ds', 'backup-ds']);
          // These rows satisfy SQLite's constraints but cannot form a registry record.
          final db = await DatabaseHelper.instance.database;
          if (isClaim) {
            await db.insert(table, {
              'model_ref': 'backup',
              'capability': 'textInput',
              'source': 'providerOfficial',
              'support': 'supported',
              'asserted_at': 1,
            });
          }
          expect(
              await db.update(table, invalidFields,
                  where: '$key = ?', whereArgs: [id]),
              1);
          expect(
              (await db.rawQuery('PRAGMA integrity_check'))
                  .single
                  .values
                  .single,
              'ok');
          expect(await db.rawQuery('PRAGMA foreign_key_check'), isEmpty);
        });

        test('settings reject a save while the selection contains corrupt data',
            () async {
          final saved = config('main', fallback: 'backup');
          await configs.writeAgentConfig(saved);
          final service = settings();
          final failure = isClaim
              ? isA<AgentConfigException>().having((e) => e.failure, 'failure',
                  AgentConfigFailure.profileIncomplete)
              : isA<AiConfigException>();
          await expectLater(service.load(), throwsA(failure));
          await expectLater(
              service.save(const AgentConfigCodec().decode(config('main'))),
              throwsA(failure));
          expect(await configs.readAgentConfig(), saved);
          expect(credentials.reads, isEmpty);
        });

        test('a corrupt primary is rejected before writing a User message',
            () async {
          await configs.writeAgentConfig(config('backup', fallback: 'main'));
          final ui = controller((
                  {required conversationId, required userMessageId}) =>
              fail('corrupt primary started a Turn'));
          expect(await ui.send('keep draft'), isFalse);
          expect(ui.turnFailure, AgentTurnFailure.profileUnavailable);
          expect(await conversations.listRecentConversations(), isEmpty);
          expect(credentials.reads, isEmpty);
          await expectLater(
              profiles.resolveMainProfile('backup'),
              throwsA(isA<AgentProfileException>().having(
                  (error) => error.failure,
                  'failure',
                  AgentProfileFailure.dataCorrupt)));
          expect(credentials.reads, isClaim ? ['backup-ds'] : isEmpty);
        });

        for (final (scenario, selections) in <(String, List<String?>)>[
          ('send with the corrupt fallback selected', ['backup']),
          ('retry with the corrupt fallback selected', ['backup', 'backup']),
          ('retry with no fallback selected', [null, null]),
          if (isClaim)
            (
              'retry the same User after clearing the fallback',
              ['backup', null]
            ),
        ]) {
          test(scenario, () async {
            await configs
                .writeAgentConfig(config('main', fallback: selections.first));
            final failFirst = selections.length == 2;
            final provider = _OfflineReply(failFirst: failFirst);
            final resolvedProfiles = <(String, String?)>[];
            final runtime = runtimeWith((resolved) {
              resolvedProfiles.add((
                resolved.profile.profileId,
                resolved.fallbackProfile?.profileId
              ));
              return provider;
            });
            final targets = <String>[];
            late AgentTurnSession session;
            final ui =
                controller(({required conversationId, required userMessageId}) {
              targets.add(userMessageId);
              return session = runtime.startTurn(
                  conversationId: conversationId, userMessageId: userMessageId);
            });
            Future<List<ConversationMessage>> storedMessages() async =>
                (await conversations.loadConversation(conversationId: 'thread'))
                    .messages;

            await settings().validatePrimaryProfile();
            expect(credentials.reads, isEmpty);
            expect(await ui.send('synthetic question'), isTrue);
            if (failFirst) {
              expect(
                  await session.result,
                  isA<AgentTurnFailed>().having(
                      (result) => result.failure,
                      'primary provider failure',
                      AgentTurnFailure.rateLimited));
              final user = (await storedMessages()).single;
              expect((user.role, user.messageId),
                  (ConversationMessageRole.user, 'msg-1'));
              expect(provider.calls, 1);
              await _until(ui, () => ui.canRetry);
              if (selections.last != selections.first) {
                await configs.writeAgentConfig(
                    config('main', fallback: selections.last));
                await expectLater(
                    store.listClaims('backup'),
                    throwsA(isA<AiConfigException>().having((e) => e.failure,
                        'failure', AiConfigFailure.dataCorrupt)));
              }
              expect(await ui.retryLastTurn(), isTrue);
            }
            expect(await session.result, isA<AgentTurnSuccess>());
            await _until(ui, () => ui.activeThread!.messages.length == 2);
            final attempts = selections.length;
            expect(provider.calls, attempts);
            expect(resolvedProfiles, List.filled(attempts, ('main', null)));
            expect(credentials.reads, [
              for (final selection in selections) ...[
                'ds',
                if (isClaim && selection != null) 'backup-ds',
              ],
            ]);
            expect(targets, List.filled(attempts, 'msg-1'));
            expect((await storedMessages()).map((m) => (m.role, m.messageId)), [
              (ConversationMessageRole.user, 'msg-1'),
              (ConversationMessageRole.assistant, 'msg-2'),
            ]);
          });
        }
      });
    }

    test(
        'runtime rereads the selection and credentials after legacy v1 preflight',
        () async {
      await addModel('legacy', 'deepseek-v4-flash');
      await addProvider('second', AiProviderKind.deepseek);
      await addModel('new', 'deepseek-v4-pro', provider: 'second');
      final v1 = jsonDecode(config('legacy')) as Map<String, dynamic>;
      v1.remove('fallback_profile_id');
      v1['schema_version'] = 1;
      await configs.writeAgentConfig(jsonEncode(v1));
      final actualProfiles = <String>[];
      final runtime = runtimeWith((resolved) {
        actualProfiles.add(resolved.profile.profileId);
        return _OfflineReply();
      });
      late AgentTurnSession session;
      final targets = <String>[];
      final ui =
          controller(({required conversationId, required userMessageId}) {
        targets.add(userMessageId);
        return session = runtime.startTurn(
            conversationId: conversationId, userMessageId: userMessageId);
      }, configStore: _SwitchAfterRead(configs, config('new')));
      reads.clear();
      expect(await ui.send('synthetic question'), isTrue);
      expect(
          await session.result,
          isA<AgentTurnFailed>().having((value) => value.failure,
              'runtime failure', AgentTurnFailure.profileUnavailable));
      expect(
          reads
              .where((read) => read.first == 'ai_models')
              .map((read) => read.last),
          [
            ['legacy'],
            ['new']
          ]);
      expect(credentials.reads, ['second']);
      expect(actualProfiles, isEmpty);
      expect(ui.activeThread!.messages, hasLength(1));

      credentials.available.add('second');
      await _until(ui, () => ui.canRetry);
      expect(await ui.retryLastTurn(), isTrue);
      expect(await session.result, isA<AgentTurnSuccess>());
      await _until(ui, () => ui.activeThread!.messages.length == 2);
      expect(actualProfiles, ['new']);
      expect(credentials.reads, ['second', 'second']);
      expect(targets, ['msg-1', 'msg-1']);
    });
  });
}

Future<void> _until(ConversationController ui, bool Function() condition) {
  final done = Completer<void>();
  void observe() {
    if (condition()) {
      ui.removeListener(observe);
      done.complete();
    }
  }

  ui.addListener(observe);
  observe();
  return done.future;
}

final class _Credentials extends Fake implements EngineCredentialStore {
  final reads = <String>[];
  final available = <String>{};

  @override
  Future<String?> readCredential(String engineId) async {
    reads.add(engineId);
    return available.contains(engineId) ? 'fixture' : null;
  }
}

/// Changes the persisted selection just after preflight obtains its snapshot.
final class _SwitchAfterRead implements AgentConfigStorePort {
  _SwitchAfterRead(this.store, this.next);
  final AgentConfigStorePort store;
  String? next;

  @override
  Future<String?> readAgentConfig() async {
    final current = await store.readAgentConfig();
    if (next case final replacement?) {
      next = null;
      await store.writeAgentConfig(replacement);
    }
    return current;
  }

  @override
  Future<void> writeAgentConfig(String encodedConfig) =>
      store.writeAgentConfig(encodedConfig);
}

final class _OfflineReply implements AgentProviderPort {
  _OfflineReply({this.failFirst = false});
  final bool failFirst;
  int calls = 0;

  @override
  final capabilities = const AgentProviderCapabilities(
      functionTools: true, nativeWebSearch: false);

  @override
  Stream<AgentProviderEvent> stream(AgentProviderRequest request,
      AgentCancellationToken cancellationToken) async* {
    calls++;
    if (failFirst && calls == 1) {
      throw const AgentProviderException(AgentProviderFailure.rateLimited);
    }
    yield AgentProviderTextDelta('Done');
    yield AgentProviderCompleted('reply');
  }
}
