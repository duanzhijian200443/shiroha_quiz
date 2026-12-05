part of 'backup_native_files.dart';

/// A sweep holds the restore directory lock. Only the sweep writes its new
/// mode-0700 transfer directories. Public staging names are never unlinked.
abstract final class _PosixCleanup {
  static const _prefix = '.preview-claim-v1-';
  static final _claimName =
      RegExp(r'^(\.preview-claim-v1-[0-9a-f]{64})\.(new|held|done)$');
  static final _token = RegExp(
      r'^\.preview-transfer-[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$');
  static final _mkdirAt = _libc.lookupFunction<
      Int32 Function(Int32, Pointer<Uint8>, Uint32),
      int Function(int, Pointer<Uint8>, int)>('mkdirat');
  // Android 10 allows the kernel operation but has no libc renameat2 symbol.
  // Use the same Linux UAPI on both platforms, including the Linux test host.
  static final _renameAt2Number = switch (Abi.current()) {
    Abi.androidArm || Abi.linuxArm => 382,
    Abi.androidIA32 || Abi.linuxIA32 => 353,
    Abi.androidX64 || Abi.linuxX64 => 316,
    Abi.androidArm64 ||
    Abi.linuxArm64 ||
    Abi.androidRiscv64 ||
    Abi.linuxRiscv32 ||
    Abi.linuxRiscv64 =>
      276,
    _ => null,
  };
  static final _syscall = _libc.lookupFunction<
      Long Function(Long,
          VarArgs<(Long, Pointer<Uint8>, Long, Pointer<Uint8>, UnsignedLong)>),
      int Function(
          int, int, Pointer<Uint8>, int, Pointer<Uint8>, int)>('syscall');
  static final _linkAt = _libc.lookupFunction<
      Int32 Function(Int32, Pointer<Uint8>, Int32, Pointer<Uint8>, Int32),
      int Function(int, Pointer<Uint8>, int, Pointer<Uint8>, int)>('linkat');

  static String _fd(int fd) => '/proc/self/fd/$fd';
  static String _slot(String relative) =>
      '$_prefix${sha256Hex(utf8.encode(relative))}';

  static Future<T> withRoot<T>(
      Directory root, Future<T> Function(int) action) async {
    final fd = _Posix.openChild(root.path, _Posix._directory);
    final owner = _NativeHandle.takePosixFd(fd);
    try {
      if (_Posix.flock(fd, 2 | 4) != 0) throw _unavailable;
      return await action(fd);
    } finally {
      owner.release();
    }
  }

  static void _unlink(int parent, String name, {required bool directory}) {
    if (_utf8(name, (n) => _Posix.unlinkAt(parent, n, directory ? 0x200 : 0)) !=
        0) {
      throw _unavailable;
    }
  }

  static int _renameNoReplace(
      int source, String oldName, int parent, String name) {
    final number = _renameAt2Number;
    if (number == null) return 38; // ENOSYS
    return _utf8(
        oldName,
        (from) => _utf8(name, (to) {
              final errno = _Posix.errno();
              const noReplace = 1;
              return _syscall(number, source, from, parent, to, noReplace) == 0
                  ? 0
                  : errno.value;
            }));
  }

  static bool _returnEntry(int claim, int parent, String name) {
    final moveError = _renameNoReplace(claim, 'entry', parent, name);
    if (moveError == 0) return true;
    if (!const {17, 22, 38, 95}.contains(moveError)) return false;
    // Resume the earlier hard-link return when the destination exists or
    // the filesystem lacks RENAME_NOREPLACE. Flags 0 preserve a symlink.
    final error = _utf8(
        'entry',
        (from) => _utf8(name, (to) {
              final errno = _Posix.errno();
              return _linkAt(claim, from, parent, to, 0) == 0 ? 0 : errno.value;
            }));
    if (error == 17) {
      // EEXIST can be a prior linkat that published this return before unlink.
      // identicalSync compares device/inode without following a final link.
      try {
        if (!FileSystemEntity.identicalSync(
            '${_fd(claim)}/entry', '${_fd(parent)}/$name')) {
          return false;
        }
      } on FileSystemException {
        return false;
      }
    } else if (error != 0) {
      return false;
    }
    _unlink(claim, 'entry', directory: false);
    return true;
  }

  static Set<String> _names(int fd) => Directory(_fd(fd))
      .listSync(followLinks: false)
      .map((entry) => p.basename(entry.path))
      .toSet();

  // A hard link records the open regular file even if its public dentry is
  // subsequently renamed. Both paths passed to identicalSync are private.
  static void _witness(int leaf, int claim) {
    if (_utf8(
            _fd(leaf),
            (from) => _utf8(
                'expected', (to) => _linkAt(-100, from, claim, to, 0x400))) !=
        0) {
      throw _unavailable;
    }
  }

  static bool _matches(int leaf, int claim, bool directory) {
    final captured = '${_fd(claim)}/entry';
    if (!directory) {
      return FileSystemEntity.identicalSync('${_fd(claim)}/expected', captured);
    }
    if (FileSystemEntity.typeSync(captured, followLinks: false) !=
        FileSystemEntityType.directory) {
      return false;
    }
    // An interior "." compares the directories themselves, including the
    // directory behind the procfs descriptor, using the VM's device/inode check.
    return FileSystemEntity.identicalSync('${_fd(leaf)}/.', '$captured/.');
  }

  static void _finish(
      int parent, String token, int claim, Link receipt, String slot) {
    final names = _names(claim);
    if (names.contains('entry')) return;
    if (names.difference({'expected'}).isNotEmpty) throw _unavailable;
    if (names.contains('expected')) {
      if (FileSystemEntity.typeSync('${_fd(claim)}/expected',
              followLinks: false) !=
          FileSystemEntityType.file) {
        throw _unavailable;
      }
      _unlink(claim, 'expected', directory: false);
    }
    final done = receipt.path == '$slot.done'
        ? receipt
        : receipt.renameSync('$slot.done');
    _unlink(parent, token, directory: true);
    done.deleteSync();
  }

  static Future<void> remove(
      int root,
      int parent,
      String relative,
      bool directory,
      Future<void> Function()? afterBinding,
      Future<void> Function()? afterClaim) async {
    final name = p.basename(relative);
    final leaf = _Posix._open(parent, name, _Posix._path | _Posix.noFollow);
    final leafOwner = _NativeHandle.takePosixFd(leaf);
    try {
      final type = FileStat.statSync(_fd(leaf)).mode & 0xf000;
      if (type != (directory ? 0x4000 : 0x8000)) throw _unavailable;
      final token = '.preview-transfer-${const Uuid().v4()}';
      final slot = '${_fd(root)}/${_slot(relative)}';
      if (_names(root).any((n) =>
          n == '${p.basename(slot)}.held' || n == '${p.basename(slot)}.done')) {
        throw _unavailable;
      }
      var receipt = Link('$slot.new');
      // symlink creates an exclusive, single-step record. Its payload is read
      // only with readlink. A pending record protects its old public name.
      receipt.createSync('$token/$relative');
      if (_utf8(token, (n) => _mkdirAt(parent, n, 0x1c0)) != 0) {
        receipt.deleteSync();
        throw _unavailable;
      }
      final claim = _Posix._open(parent, token, _Posix._directory);
      final claimOwner = _NativeHandle.takePosixFd(claim);
      try {
        if (!directory) _witness(leaf, claim);
        receipt = receipt.renameSync('$slot.held');
        await afterBinding?.call();
        // Capture only when the filesystem supports the same no-overwrite
        // move needed to return any entry, including a replacement directory.
        if (_renameNoReplace(parent, name, claim, 'entry') != 0) {
          throw _unavailable;
        }
        try {
          await afterClaim?.call();
          if (!_matches(leaf, claim, directory)) throw _unavailable;
          _unlink(claim, 'entry', directory: directory);
        } catch (_) {
          _returnEntry(claim, parent, name);
          rethrow;
        }
      } finally {
        try {
          _finish(parent, token, claim, receipt, slot);
        } finally {
          claimOwner.release();
        }
      }
    } finally {
      leafOwner.release();
    }
  }

  static Set<String> restorePending(int root) {
    final retained = <String>{};
    for (final name in _names(root)) {
      final match = _claimName.firstMatch(name);
      if (match == null) continue;
      final slot = match[1]!;
      final phase = match[2]!;
      final receipt = Link('${_fd(root)}/$name');
      final fields = p.split(receipt.targetSync());
      if (fields.length < 3 ||
          !_token.hasMatch(fields.first) ||
          fields[1] != 'staging' ||
          fields.any((part) => part == '.' || part == '..' || part == '/')) {
        throw _unavailable;
      }
      final relative = p.joinAll(fields.skip(1));
      if (_slot(relative) != slot) throw _unavailable;
      try {
        final parent = _Posix.walk(root, p.split(p.dirname(relative)));
        try {
          // The transfer directory moves with its physical parent. Recreating
          // the public parent elsewhere cannot redirect a handback.
          if (phase != 'held' && !_names(parent).contains(fields.first)) {
            // The transfer could not yet have run, or its disposition finished.
            receipt.deleteSync();
            continue;
          }
          final claim = _Posix._open(parent, fields.first, _Posix._directory);
          try {
            final names = _names(claim);
            if (names.difference({'expected', 'entry'}).isNotEmpty ||
                (names.contains('entry') &&
                    (phase != 'held' ||
                        !_returnEntry(claim, parent, fields.last)))) {
              retained.add(relative);
              continue;
            }
            _finish(parent, fields.first, claim, receipt, '${_fd(root)}/$slot');
          } finally {
            _Posix.close(claim);
          }
        } finally {
          _Posix.close(parent);
        }
      } on BackupException {
        retained.add(relative);
      }
    }
    return retained;
  }
}
