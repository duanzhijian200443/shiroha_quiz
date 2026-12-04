import 'dart:async';

import '../backup/backup_restore_gate.dart';
import 'semantic_embedding.dart';

/// One semantic invocation, bound at creation to the current LIVE instance.
final class SemanticRequest {
  SemanticRequest({
    BackupRestoreMutationGateState? gate,
    DateTime? deadline,
    DateTime Function()? clock,
  })  : _gate = gate ?? BackupRestoreMutationGate.instance,
        _deadline = deadline,
        _clock = clock ?? DateTime.now {
    _generation = _gate.liveDataGeneration;
  }

  final BackupRestoreMutationGateState _gate;
  late final Object? _generation;
  final DateTime? _deadline;
  final DateTime Function() _clock;
  final _settled = Completer<void>();
  bool _started = false;
  SemanticFailure? _retired;

  /// Holds one B0 lease through [action], including its awaited owner cleanup.
  /// [action] must join all I/O it admits, even after withdrawal or timeout.
  Future<T> run<T>(Future<T> Function() action) async {
    if (_started || _retired != null) {
      throw const SemanticException(SemanticFailure.cancelled);
    }
    _started = true;
    BackupRestoreMutationLease? lease;
    try {
      check();
      lease = _gate.acquireMutationLease();
      final result = await action();
      check();
      return result;
    } finally {
      _retired ??= SemanticFailure.cancelled;
      lease?.release();
      _settled.complete();
    }
  }

  /// Checks admission inside [run] before each new operation and after awaits.
  void check() {
    if (!_started) throw const SemanticException(SemanticFailure.cancelled);
    final deadline = _deadline;
    final expired =
        _retired == null && deadline != null && !_clock().isBefore(deadline);
    if (_generation == null ||
        !identical(_generation, _gate.liveDataGeneration)) {
      _retired ??= SemanticFailure.cancelled;
    }
    if (expired) _retired ??= SemanticFailure.deadlineExceeded;
    final failure = _retired;
    if (failure != null) throw SemanticException(failure);
  }

  /// Withdraws immediately and joins the original work, including on repeats.
  Future<void> close() {
    _retired ??= SemanticFailure.cancelled;
    if (!_started && !_settled.isCompleted) _settled.complete();
    return _settled.future;
  }
}
