import 'package:shiroha_quiz/application/agent/agent_config_service.dart';

mixin InMemoryAgentProfiles implements AgentProfileLookupPort {
  List<AgentProfileSummary> get profiles;

  @override
  Future<List<AgentProfileSummary>> listMainProfiles() async => profiles;

  @override
  Future<AgentProfileSummary?> readMainProfile(String profileId) async =>
      profiles.where((profile) => profile.profileId == profileId).firstOrNull;
}
