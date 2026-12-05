import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:path/path.dart' as p;
import 'package:shiroha_quiz/services/backup/backup_archive_io.dart';
import 'package:shiroha_quiz/services/backup/backup_preview_staging.dart';
import 'package:shiroha_quiz/domain/backup/backup_failure.dart';
import 'package:shiroha_quiz/domain/backup/backup_manifest.dart';
import 'package:shiroha_quiz/domain/backup/backup_values.dart';
import 'package:shiroha_quiz/domain/backup/restore_journal.dart';
import 'package:shiroha_quiz/services/backup/backup_journal_store.dart';
import 'package:shiroha_quiz/services/backup/backup_native_files.dart';
import 'package:shiroha_quiz/services/backup/backup_profile_access.dart';
import 'package:uuid/uuid.dart';

/// A separate OS process owns an extracted synthetic stage and its real lock.
Future<void> main(List<String> args, [Object? message]) async {
  if (args.length == 2 && args[1] == '--exit-after-posix-claim') {
    final root = Directory(args.first);
    final stage = Directory(p.join(root.path, 'staging'))
        .listSync(followLinks: false)
        .whereType<Directory>()
        .single;
    await BackupNativeFiles.remove(
        root, File(p.join(stage.path, BackupValues.databaseArchivePath)),
        afterClaim: () async => exit(0));
    exit(3);
  }
  if (args.length == 2 &&
      args[1] == '--engine-admission' &&
      message is SendPort) {
    final access = BackupProfileAccess(Directory(args.first));
    await access.withJournal(() async => access.admitLive());
    final stop = ReceivePort();
    message.send(stop.sendPort);
    await stop.first;
    // Keep this resource strongly reachable through termination. The engine
    // does not call releaseLive, and its host OS process remains alive.
    Isolate.exit(null, access);
  }
  if (args.length == 2 && args[1] == '--admission') {
    await _admissionFixture(Directory(args[0]));
    return;
  }
  if (args.length == 1) {
    var first = true;
    try {
      final root = Directory(args[0]);
      await BackupProfileAccess(root).withJournal(
          () => BackupPreviewStaging.reclaim(root, beforeDelete: () async {
                if (!first) return;
                first = false;
                stdout.writeln('ready');
                await stdin
                    .transform(utf8.decoder)
                    .transform(const LineSplitter())
                    .first;
              }),
          exclusive: false);
      exit(0);
    } catch (_) {
      exit(2); // The local startup would return a retryable storage failure.
    }
  }
  final stage = await BackupPreviewStaging.createDirectory(
      Directory(args[0]), const Uuid().v4());
  final extracted = await BackupArchiveIo.extractAndValidate(
      packagePath: args[1], stagingRoot: stage.path);
  final owner = await BackupPreviewStaging.hold(stage, extracted.manifest);
  stdout.writeln('ready');
  final command =
      await stdin.transform(utf8.decoder).transform(const LineSplitter()).first;
  if (command == 'release') await owner.release(forget: false);
  exit(0);
}

/// Real OS handles and a bounded synthetic journal for two-process barriers.
Future<void> _admissionFixture(Directory root) async {
  final access = BackupProfileAccess(root);
  final store = BackupJournalStore(keyRoot: root);
  final swapping = RestoreJournal(
      version: 1,
      operationId: 'fixture',
      format: BackupValues.format,
      packageVersion: 1,
      schemaVersion: BackupValues.currentSchemaVersion,
      packageDigest: '0' * 64,
      state: RestoreJournalState.swapping,
      updatedAtUtc: DateTime.utc(2026),
      stagingKey: 'staging/fixture',
      rollbackDbKey: 'rollback/fixture/db',
      rollbackFilesKey: 'rollback/fixture/files');
  final commands = StreamIterator(
      stdin.transform(utf8.decoder).transform(const LineSplitter()));
  stdout.writeln('ready');
  try {
    while (await commands.moveNext()) {
      try {
        switch (commands.current) {
          case 'exit':
            return;
          case 'engine-exit':
            final ready = ReceivePort();
            final stopped = ReceivePort();
            await Isolate.spawnUri(Platform.script,
                [root.path, '--engine-admission'], ready.sendPort,
                packageConfig: await Isolate.packageConfig,
                onExit: stopped.sendPort);
            final stop = await ready.first as SendPort;
            try {
              await access
                  .withJournal(() => access.withExclusiveLive(() async {}));
              throw StateError('missing live owner');
            } on BackupException catch (error) {
              if (error.failure != BackupFailure.restoreBusy) rethrow;
            } finally {
              stop.send(null);
              await stopped.first;
              ready.close();
              stopped.close();
            }
          case 'admit':
            await access.withJournal(() async {
              if (await store.read() != null) throw StateError('journal');
              access.admitLive();
            });
          case 'release':
            await access.withJournal(() async => access.releaseLive());
          case 'try-writer':
            await access
                .withJournal(() => access.withExclusiveLive(() async {}));
          case 'hold-swapping':
            await access.withJournal(() => access.withExclusiveLive(() async {
                  await store.write(swapping);
                  stdout.writeln('swapping');
                  await commands.moveNext();
                }));
            return;
          case 'legacy-swapping':
            // An interrupted older writer left durable evidence despite
            // the current startup's new coordination lock.
            await store.write(swapping);
          default:
            throw StateError('command');
        }
        stdout.writeln('ok');
      } on BackupException catch (error) {
        stdout.writeln(error.failure.name);
      }
    }
  } finally {
    access.releaseLive();
    await commands.cancel();
  }
}
