import 'dart:async';
import 'dart:convert';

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
      final runtime = ShirohaAgentRuntime(
        conversationService: conversations,
        agentSurface: AgentSurface(const []),
        configResolver: AgentRuntimeConfigResolver(
            configStore: configs,
            profileResolver: profiles,
            transportCompatibility: compatibility),
        providerFactory: (resolved) {
          actualProfiles.add(resolved.profile.profileId);
          return _OfflineReply();
        },
      );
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
  @override
  final capabilities = const AgentProviderCapabilities(
      functionTools: true, nativeWebSearch: false);

  @override
  Stream<AgentProviderEvent> stream(AgentProviderRequest request,
      AgentCancellationToken cancellationToken) async* {
    yield AgentProviderTextDelta('Done');
    yield AgentProviderCompleted('reply');
  }
}
