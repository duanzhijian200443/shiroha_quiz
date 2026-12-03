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
        fileName:
            stage == DirectoryBackupStage.confirmed ? name as String : null);
  }

  @override
  Future<DirectoryBackupState?> status() async {
    if (profile == null) return null;
    final value = await _invoke<Map<Object?, Object?>>('status');
    return value == null ? null : _state(value);
  }

  @override
  Future<DirectoryBackupState> prepare(
    String? retainedId,
    Future<BackupExportSummary> Function(String path) writeVerifiedPackage,
  ) async {
    if (_closed) throw const BackupException(BackupFailure.canceled);
    if (profile == null) {
      throw const BackupException(BackupFailure.storageUnavailable);
    }
    final reservation =
        await _invoke<Map<Object?, Object?>>('reserve', {'id': retainedId});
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
      if (reservation['exists'] == false) {
        await writeVerifiedPackage(file.path);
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
      if (_closed) throw const BackupException(BackupFailure.canceled);
      if (reservation['sealed'] != true) await _invoke<bool>('prepared');
      return state;
    } on FileSystemException catch (e) {
      throw BackupException(const {28, 122}.contains(e.osError?.errorCode)
          ? BackupFailure.resourceLimitExceeded
          : BackupFailure.storageUnavailable);
    }
  }

  @override
  Future<bool> select() async =>
      !_closed && await _invoke<bool>('select') == true && !_closed;

  @override
  Future<DirectoryBackupState> deliver() async {
    final file = _package;
    if (_closed || file == null) {
      throw const BackupException(BackupFailure.canceled);
    }
    final size = await file.length();
    final name = await _invoke<String>('publish', {
      'size': size,
      'requiredSpace': size + BackupFreeSpacePolicy.workingReserve(size),
    });
    if (_closed || name == null) {
      throw const BackupException(BackupFailure.exportUnconfirmed);
    }
    // A native read-back receipt must reach this original live request before
    // its durable state can become confirmed.
    final receipt = await _invoke<Map<Object?, Object?>>('confirm');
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

  Future<T?> _invoke<T>(String method, [Map<String, Object?>? fields]) async {
    try {
      return await _channel.invokeMethod<T>(
          method, {'token': _token, 'profile': profile, ...?fields});
    } on PlatformException catch (e) {
      throw BackupException(switch (e.code) {
        'unsupportedDirectory' => BackupFailure.unsupportedExportDirectory,
        'unsupportedPlatform' => BackupFailure.unsupportedExportPlatform,
        'space' => BackupFailure.resourceLimitExceeded,
        'integrity' => BackupFailure.integrityMismatch,
        'unconfirmed' => BackupFailure.exportUnconfirmed,
        'busy' => BackupFailure.restoreBusy,
        'canceled' => BackupFailure.canceled,
        _ => method == 'publish' || method == 'confirm'
            ? BackupFailure.exportUnconfirmed
            : BackupFailure.storageUnavailable,
      });
    } on MissingPluginException {
      throw BackupException(method == 'publish' || method == 'confirm'
          ? BackupFailure.exportUnconfirmed
          : BackupFailure.storageUnavailable);
    }
  }

  @override
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    try {
      await _invoke<void>('close');
    } on BackupException {
      // Activity teardown revokes the temporary operation. The private package survives.
    }
  }
}
