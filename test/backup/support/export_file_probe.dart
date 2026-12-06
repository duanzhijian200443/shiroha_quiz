import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

enum ExportIoStep { length, read, write, endOfDirectory, close, delete, rename }

/// Observes archive I/O on real temporary files. The close hook runs after the
/// OS handle closes so a second cleanup failure can be injected independently.
final class ExportFileProbe extends IOOverrides {
  ExportFileProbe(this.paths, this.onStep) {
    addTearDown(() {
      for (final handle in opened.values) {
        try {
          handle.closeSync();
        } on FileSystemException {
          // Already closed by the writer.
        }
      }
    });
  }

  final Set<String> paths;
  final void Function(String path, ExportIoStep step) onStep;
  final opened = <String, RandomAccessFile>{};

  @override
  File createFile(String path) {
    final file = super.createFile(path);
    return paths.contains(path) ? _ProbedFile(file, this) : file;
  }
}

final class _ProbedFile extends Fake implements File {
  _ProbedFile(this.file, this.probe);

  final File file;
  final ExportFileProbe probe;

  @override
  String get path => file.path;
  @override
  int lengthSync() => file.lengthSync();
  @override
  void createSync({bool recursive = false, bool exclusive = false}) =>
      file.createSync(recursive: recursive, exclusive: exclusive);
  @override
  Future<bool> exists() => file.exists();
  @override
  Future<FileSystemEntity> delete({bool recursive = false}) {
    probe.onStep(path, ExportIoStep.delete);
    return file.delete(recursive: recursive);
  }

  @override
  Future<File> rename(String newPath) {
    probe.onStep(path, ExportIoStep.rename);
    return file.rename(newPath);
  }

  @override
  RandomAccessFile openSync({FileMode mode = FileMode.read}) {
    final raw = file.openSync(mode: mode);
    probe.opened[path] = raw;
    return _ProbedHandle(raw, (step) => probe.onStep(path, step));
  }
}

final class _ProbedHandle extends Fake implements RandomAccessFile {
  _ProbedHandle(this.raw, this.onStep);

  final RandomAccessFile raw;
  final void Function(ExportIoStep) onStep;

  @override
  int lengthSync() {
    onStep(ExportIoStep.length);
    return raw.lengthSync();
  }

  @override
  int readIntoSync(List<int> buffer, [int start = 0, int? end]) {
    onStep(ExportIoStep.read);
    return raw.readIntoSync(buffer, start, end);
  }

  @override
  void setPositionSync(int position) => raw.setPositionSync(position);

  @override
  void writeFromSync(List<int> buffer, [int start = 0, int? end]) {
    // The archive's last buffered header starts with the ZIP EOCD signature.
    final isEnd = (end ?? buffer.length) - start >= 4 &&
        buffer[start] == 0x50 &&
        buffer[start + 1] == 0x4b &&
        buffer[start + 2] == 0x05 &&
        buffer[start + 3] == 0x06;
    onStep(isEnd ? ExportIoStep.endOfDirectory : ExportIoStep.write);
    raw.writeFromSync(buffer, start, end);
  }

  @override
  void closeSync() {
    raw.closeSync();
    onStep(ExportIoStep.close);
  }
}
