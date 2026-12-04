import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:uuid/uuid.dart';

import '../../application/backup/backup_contracts.dart';
import '../../domain/backup/backup_failure.dart';
import '../../domain/backup/backup_manifest.dart';
import 'backup_archive_io.dart';
import 'backup_disk_space.dart';

final class AndroidBackupDirectoryExport implements BackupDirectoryExport {
  AndroidBackupDirectoryExport({required this.profile});
  final String? profile;
  static const _channel = MethodChannel('shiroha/backup_directory_export');
  final String _token = const Uuid().v4();
  File? _package;
  String? _generation;
  bool _closed = false;
  bool _reserveStarted = false;
  final _drained = Completer<BackupFailure?>();
  Future<void>? _localPackageWork;
  static final _pendingDrains = <String, AndroidBackupDirectoryExport>{};

  static DirectoryBackupState _state(Map<Object?, Object?> value) {
    final id = value['id'];
    final name = value['name'];
    if (id is! String || !RegExp(r'^[0-9a-f-]{36}$').hasMatch(id)) {
      throw const BackupException(BackupFailure.storageUnavailable);
    }
    final stage = switch (value['state']) {
      'generated' => DirectoryBackupStage.generated,
      'unconfirmed' => DirectoryBackupStage.unconfirmed,
      'confirmed' => DirectoryBackupStage.confirmed,
      _ => throw const BackupException(BackupFailure.storageUnavailable),
    };
    if (stage == DirectoryBackupStage.confirmed &&
        (name is! String ||
            !RegExp(r'^shiroha_backup_[a-f0-9-]{36}( \([0-9]+\))?\.shiroha$')
                .hasMatch(name))) {
      throw const BackupException(BackupFailure.exportUnconfirmed);
    }
    return DirectoryBackupState(id, stage,
        createdAtMillis: value['createdAt'] as int? ?? 0,
        fileName:
            stage == DirectoryBackupStage.confirmed ? name as String : null);
  }

  @override
  Future<List<DirectoryBackupState>> status() async {
    if (profile == null) return const [];
    // A recreated screen/engine can request the original idempotent fence
    // again even if a previous close reply was itself lost.
    final closing =
        _pendingDrains.values.where((op) => op.profile == profile).toList();
    await Future.wait(closing.map((op) => op.close()));
    final value = await _invoke<List<Object?>>('status');
    if (value == null) {
      throw const BackupException(BackupFailure.storageUnavailable);
    }
    return [for (final item in value) _state(item as Map<Object?, Object?>)];
  }

  @override
  Future<DirectoryBackupState> prepare(
    String? retainedId,
    Future<BackupExportSummary> Function(String path) writeVerifiedPackage, {
    String? replaceId,
  }) async {
    if (_closed) throw const BackupException(BackupFailure.canceled);
    if (_reserveStarted) throw const BackupException(BackupFailure.restoreBusy);
    if (profile == null) {
      throw const BackupException(BackupFailure.storageUnavailable);
    }
    if (profile != 'development' && profile != 'production') {
      throw const BackupException(BackupFailure.canceled);
    }
    _reserveStarted = true;
    try {
      return await _prepare(retainedId, writeVerifiedPackage, replaceId);
    } catch (_) {
      await close();
      rethrow;
    }
  }

  Future<DirectoryBackupState> _prepare(
    String? retainedId,
    Future<BackupExportSummary> Function(String path) writeVerifiedPackage,
    String? replaceId,
  ) async {
    final reservation = await _reply<Map<Object?, Object?>>('reserve', {
      'id': retainedId,
      if (replaceId != null) 'replace': replaceId,
    });
    if (_closed || reservation == null) {
      throw const BackupException(BackupFailure.canceled);
    }
    final state = _state(reservation);
    if (retainedId != null && state.id != retainedId) {
      throw const BackupException(BackupFailure.storageUnavailable);
    }
    final file = File(reservation['path'] as String);
    _generation = state.id;
    _package = file;
    try {
      final local = Completer<void>();
      _localPackageWork = local.future;
      try {
        if (reservation['exists'] == false) {
          if (retainedId != null) {
            throw const BackupException(BackupFailure.storageUnavailable);
          }
          await writeVerifiedPackage(reservation['buildPath'] as String);
        } else if (retainedId == null) {
          throw const BackupException(BackupFailure.storageUnavailable);
        } else if (reservation['sealed'] != true) {
          // Process death after B0's private atomic rename but before its digest
          // receipt. Recover the same complete archive under the normal limits.
          final manifest = await BackupArchiveIo.readManifestOnly(file.path);
          await BackupFreeSpacePolicy.ensureAvailable(
            probe: const PlatformDiskSpaceProbe(),
            path: Directory.systemTemp.path,
            durableBytes: manifest.totalDeclaredBytes,
          );
          await BackupArchiveIo.verifyPackage(
              packagePath: file.path, manifest: manifest);
        }
      } finally {
        local.complete();
        _localPackageWork = null;
      }
      if (_closed) throw const BackupException(BackupFailure.canceled);
      if (reservation['sealed'] != true &&
          await _reply<bool>('prepared') != true) {
        throw const BackupException(BackupFailure.storageUnavailable);
      }
      return DirectoryBackupState(state.id, state.stage,
          fileName: state.fileName,
          createdAtMillis: (await file.lastModified()).millisecondsSinceEpoch);
    } on FileSystemException catch (e) {
      throw BackupException(const {28, 122}.contains(e.osError?.errorCode)
          ? BackupFailure.resourceLimitExceeded
          : BackupFailure.storageUnavailable);
    }
  }

  @override
  Future<bool> select() async =>
      !_closed && await _reply<bool>('select') == true && !_closed;

  @override
  Future<DirectoryBackupState> deliver() async {
    try {
      return await _deliver();
    } catch (_) {
      if (_reserveStarted) await close();
      rethrow;
    }
  }

  Future<DirectoryBackupState> _deliver() async {
    final file = _package;
    if (_closed || file == null) {
      throw const BackupException(BackupFailure.canceled);
    }
    final size = await file.length();
    final name = await _reply<String>('publish', {
      'size': size,
      'requiredSpace': size + BackupFreeSpacePolicy.workingReserve(size),
    });
    if (_closed || name == null) {
      throw const BackupException(BackupFailure.exportUnconfirmed);
    }
    // A native read-back receipt must reach this original live request before
    // its durable state can become confirmed.
    final receipt = await _reply<Map<Object?, Object?>>('confirm');
    if (_closed || receipt == null) {
      throw const BackupException(BackupFailure.exportUnconfirmed);
    }
    final confirmed = _state(receipt);
    if (confirmed.id != _generation ||
        confirmed.stage != DirectoryBackupStage.confirmed ||
        confirmed.fileName != name) {
      throw const BackupException(BackupFailure.exportUnconfirmed);
    }
    return confirmed;
  }

  Future<T?> _reply<T>(String method, [Map<String, Object?>? fields]) {
    final interrupted = method == 'publish' || method == 'confirm'
        ? BackupFailure.exportUnconfirmed
        : BackupFailure.canceled;
    if (_closed) throw BackupException(interrupted);
    return Future.any<T?>([
      _invoke<T>(method, fields),
      _drained.future.then<T?>((refusal) => throw BackupException(
          method == 'reserve' ? refusal ?? interrupted : interrupted)),
    ]);
  }

  Future<T?> _invoke<T>(String method, [Map<String, Object?>? fields]) async {
    try {
      return await _channel.invokeMethod<T>(
          method, {'token': _token, 'profile': profile, ...?fields});
    } on PlatformException catch (e) {
      final failure = switch (e.code) {
        'unsupportedDirectory' => BackupFailure.unsupportedExportDirectory,
        'unsupportedPlatform' => BackupFailure.unsupportedExportPlatform,
        'space' => BackupFailure.resourceLimitExceeded,
        'integrity' => BackupFailure.integrityMismatch,
        'unconfirmed' => BackupFailure.exportUnconfirmed,
        'busy' => BackupFailure.restoreBusy,
        'retentionFull' => BackupFailure.exportRetentionFull,
        'canceled' => BackupFailure.canceled,
        _ => method == 'publish' || method == 'confirm'
            ? BackupFailure.exportUnconfirmed
            : BackupFailure.storageUnavailable,
      };
      final proof = e.details;
      if (method == 'reserve' &&
          proof is Map &&
          proof['token'] == _token &&
          proof['profile'] == profile &&
          (proof['reserve'] == 'notAdmitted' ||
              proof['reserve'] == 'settled')) {
        _finishDrain(failure);
      }
      throw BackupException(failure);
    } on MissingPluginException {
      final failure = method == 'publish' || method == 'confirm'
          ? BackupFailure.exportUnconfirmed
          : BackupFailure.storageUnavailable;
      // The initial call was not implemented. Missing later methods cannot
      // revoke a reservation that this token already acquired.
      if (method == 'reserve') _finishDrain(failure);
      throw BackupException(failure);
    }
  }

  @override
  Future<void> close() async {
    _closed = true;
    if (!_reserveStarted || _drained.isCompleted) return;
    _pendingDrains[_token] = this;
    unawaited(_probeDrain());
    await _drained.future;
  }

  Future<void> _probeDrain() async {
    await _localPackageWork;
    if (_drained.isCompleted) return;
    try {
      final proof = await _invoke<Object?>('close');
      if (proof is Map &&
          proof['token'] == _token &&
          proof['profile'] == profile &&
          proof['drained'] == true) {
        _finishDrain();
      }
    } on BackupException {
      // Absence of a reply cannot release an outstanding native writer.
      // Reopening or closing again requests another fence for this token.
    }
  }

  void _finishDrain([BackupFailure? initialRefusal]) {
    if (_drained.isCompleted) return;
    _closed = true;
    _pendingDrains.remove(_token);
    _drained.complete(initialRefusal);
  }
}
