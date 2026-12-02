/// Provider encoding is downstream of Application evidence.
library;

import '../capabilities/capability.dart';

final class AgentToolDispatchResult {
  const AgentToolDispatchResult(
      {required this.json,
      required this.receipt,
      this.readReuse,
      this.fileContentAbsent = false});
  final String json;
  final ExecutionReceipt receipt;
  final CapabilityReadReuse? readReuse;

  /// Only the owning projection can attest that it emitted no retrieved
  /// content. An unclassified egress result still requires a live grant.
  final bool fileContentAbsent;
}
