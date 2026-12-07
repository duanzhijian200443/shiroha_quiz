import 'dart:io';
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';

enum ExportIoStep {
  beforeOpen,
  length,
  read,
  write,
  endOfDirectory,
  close,
  delete,
  rename
}

/// Observes archive I/O on real temporary files. The close hook runs after the
/// OS handle closes so a second cleanup failure can be injected independently.
final class ExportFileProbe extends IOOverrides {
  ExportFileProbe(this.paths, this.onStep) {
    addTearDown(() {
      for (final handle in opened.keys) {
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
  final opened = <RandomAccessFile, String>{};
  final closed = <RandomAccessFile>[];
  final _active = <RandomAccessFile, FileMode>{};
  int peakInputs = 0;
  int peakOutputs = 0;

  void expectReleased({required int inputs, required int outputs}) {
    expect(peakInputs, inputs, reason: 'peak input handles');
    expect(peakOutputs, outputs, reason: 'peak output handles');
    expect(_active, isEmpty);
    expect(closed, unorderedEquals(opened.keys));
    for (final handle in opened.keys) {
      expect(handle.lengthSync, throwsA(isA<FileSystemException>()));
    }
  }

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
    probe.onStep(path, ExportIoStep.beforeOpen);
    final raw = file.openSync(mode: mode);
    probe.opened[raw] = path;
    probe._active[raw] = mode;
    final inputs = probe._active.values.where((m) => m == FileMode.read).length;
    probe.peakInputs = max(probe.peakInputs, inputs);
    probe.peakOutputs = max(probe.peakOutputs, probe._active.length - inputs);
    return _ProbedHandle(raw, (step) {
      if (step == ExportIoStep.close) {
        probe._active.remove(raw);
        probe.closed.add(raw);
      }
      probe.onStep(path, step);
    });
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
