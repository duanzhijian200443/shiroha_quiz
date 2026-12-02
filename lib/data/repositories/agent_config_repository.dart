import '../../application/agent/agent_config_service.dart';
import '../../application/agent/agent_config.dart';
import '../../application/ai_config/ai_config_ports.dart';
import '../../core/database/database_helper.dart';
import '../../core/database/sqflite_runtime.dart';

final class SqliteAgentConfigStore
    implements AgentConfigStorePort, AgentModelReferencePort {
  SqliteAgentConfigStore({DatabaseHelper? databaseHelper})
      : _databaseHelper = databaseHelper ?? DatabaseHelper.instance;

  static const String settingKey = 'agent_config_v0';

  final DatabaseHelper _databaseHelper;

  /// Published recipient settings, latest user, attachments and Project
  /// membership share this SQLite authority. A second attempt tolerates an
  /// unrelated commit during validation. Neither transaction waits on a model
  /// response or credential lookup.
  Future<bool> admitFileHistory(
      Future<bool> Function() validate, bool Function() admit) async {
    final db = await _databaseHelper.database;
    for (var attempt = 0; attempt < 2; attempt++) {
      final before = await db.transaction(_revision);
      if (!await validate()) return false;
      if (!db.isOpen || !identical(db, await _databaseHelper.database)) {
        return false;
      }
      final admitted = await db.transaction((txn) async {
        if (await _revision(txn) != before) return null;
        return admit();
      }, exclusive: true);
      if (admitted != null) return admitted;
    }
    return false;
  }

  Future<(int, int)> _revision(Transaction txn) async {
    final local = (await txn.rawQuery('SELECT total_changes() AS n')).single;
    final external = (await txn.rawQuery('PRAGMA data_version')).single;
    return (local['n'] as int, external['data_version'] as int);
  }

  @override
  Future<String?> readAgentConfig() async {
    try {
      return await _databaseHelper.getSetting(settingKey);
    } catch (_) {
      throw const AgentConfigStoreException(
        AgentConfigStoreFailure.temporarilyUnavailable,
      );
    }
  }

  @override
  Future<void> writeAgentConfig(String encodedConfig) async {
    try {
      await _databaseHelper.saveSetting(settingKey, encodedConfig);
    } catch (_) {
      throw const AgentConfigStoreException(
        AgentConfigStoreFailure.temporarilyUnavailable,
      );
    }
  }

  @override
  Future<Set<String>> referencedModelRefs() async {
    final encoded = await readAgentConfig();
    if (encoded == null) return const <String>{};
    final config = const AgentConfigCodec().decode(encoded);
    return <String>{
      config.mainProfileId,
      if (config.fallbackProfileId case final fallback?) fallback,
    };
  }
}
