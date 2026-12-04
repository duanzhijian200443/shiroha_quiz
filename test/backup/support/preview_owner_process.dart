import 'dart:convert';
import 'dart:io';

import 'package:shiroha_quiz/services/backup/backup_archive_io.dart';
import 'package:shiroha_quiz/services/backup/backup_preview_staging.dart';
import 'package:uuid/uuid.dart';

/// A separate OS process owns an extracted synthetic stage and its real lock.
Future<void> main(List<String> args) async {
  if (args.length == 1) {
    var first = true;
    try {
      await BackupPreviewStaging.reclaim(Directory(args[0]),
          beforeDelete: () async {
        if (!first) return;
        first = false;
        stdout.writeln('ready');
        await stdin
            .transform(utf8.decoder)
            .transform(const LineSplitter())
            .first;
      });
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
