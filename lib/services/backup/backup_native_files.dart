import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:uuid/uuid.dart';

import '../../domain/backup/backup_failure.dart';
import '../../domain/backup/backup_manifest.dart';
import 'sha256.dart';

part 'backup_posix_cleanup.dart';

const _unavailable = BackupException(BackupFailure.storageUnavailable);
const _busy = BackupException(BackupFailure.restoreBusy);

/// OS handles used only for environment admission and unjournaled B0 cleanup.
abstract final class BackupNativeFiles {
  /// A close in another isolate or process cannot release this lock.
  static void Function() lock(String path, {required bool exclusive}) {
    if (Platform.isWindows) {
      final handle = _Windows.open(path,
          access: 0x80000000, share: exclusive ? 0 : 1, create: true);
      return _NativeHandle(Pointer<Void>.fromAddress(handle)).release;
    }
    _Posix.requireSupported();
    final fd = _Posix.openChild(path, _Posix.noFollow | 0x40 | 0x800);
    try {
      if ((FileStat.statSync('/proc/self/fd/$fd').mode & 0xf000) != 0x8000) {
        throw _unavailable;
      }
      // flock(LOCK_EX/LOCK_SH | LOCK_NB) belongs to the open description.
      final errno = _Posix.errno();
      if (_Posix.flock(fd, (exclusive ? 2 : 1) | 4) != 0) {
        throw errno.value == 11 ? _busy : _unavailable;
      }
    } catch (_) {
      _Posix.close(fd);
      rethrow;
    }
    return _NativeHandle.takePosixFd(fd).release;
  }

  /// No recursive removal, and no lookup through the original parent path
  /// after binding. Unsupported filesystems leave the preview retryable.
  static Future<void> remove(Directory root, FileSystemEntity entry,
          {Future<void> Function()? afterBinding,
          Future<void> Function()? afterClaim}) =>
      withPreviewCleanup(
          root,
          (cleanup) => cleanup.remove(entry,
              afterBinding: afterBinding, afterClaim: afterClaim));

  static Future<T> withPreviewCleanup<T>(
      Directory root, Future<T> Function(BackupPreviewCleanup) action) {
    if (Platform.isWindows) return action(BackupPreviewCleanup._(root, null));
    _Posix.requireSupported();
    return _PosixCleanup.withRoot(
        root, (fd) => action(BackupPreviewCleanup._(root, fd)));
  }
}

/// One sweep owns the private transfer namespace until receipt inspection
/// and deletion finish. Engine-group teardown also releases its directory lock.
final class BackupPreviewCleanup {
  BackupPreviewCleanup._(this.root, this._rootFd);
  final Directory root;
  final int? _rootFd;

  Future<Set<String>> restorePending() async {
    final fd = _rootFd;
    return fd == null ? <String>{} : _PosixCleanup.restorePending(fd);
  }

  Future<void> remove(FileSystemEntity entry,
      {Future<void> Function()? afterBinding,
      Future<void> Function()? afterClaim}) async {
    final path = p.normalize(entry.absolute.path);
    if (!p.isWithin(root.absolute.path, path)) throw _unavailable;
    final directory = entry is Directory;
    if (Platform.isWindows) {
      final handle =
          _Windows.open(path, access: 0x10080, share: 7, directory: directory);
      try {
        await afterBinding?.call();
        _Windows.remove(handle);
      } finally {
        _Windows.close(handle);
      }
      return;
    }
    final rootFd = _rootFd!;
    final relative = p.relative(path, from: root.absolute.path);
    final parent = _Posix.walk(rootFd, p.split(p.dirname(relative)));
    final owner = _NativeHandle.takePosixFd(parent);
    try {
      await _PosixCleanup.remove(
          rootFd, parent, relative, directory, afterBinding, afterClaim);
    } finally {
      owner.release();
    }
  }
}

/// A normal Flutter engine/isolate-group teardown can precede OS process
/// exit. The VM closes otherwise unclaimed handles during group shutdown.
final class _NativeHandle implements Finalizable {
  _NativeHandle(this._token) {
    try {
      _finalizer.attach(this, _token, detach: this);
    } catch (_) {
      _close(_token);
      rethrow;
    }
  }

  // fdopen takes the original open description, including its flock and
  // O_PATH binding. The stream is only a close token; it never performs I/O.
  factory _NativeHandle.takePosixFd(int fd) {
    final Pointer<Void> stream;
    try {
      stream = _utf8('r', (mode) => _Posix.fdOpen(fd, mode));
      if (stream == nullptr) throw _unavailable;
    } catch (_) {
      _Posix.close(fd);
      rethrow;
    }
    return _NativeHandle(stream);
  }

  final Pointer<Void> _token;
  bool _closed = false;
  static final _closer = (Platform.isWindows ? _Windows._dll : _libc)
      .lookup<NativeFunction<Int32 Function(Pointer<Void>)>>(
          Platform.isWindows ? 'CloseHandle' : 'fclose');
  // Both platform closers take exactly one pointer. Finalization discards
  // their integer return value, as does the explicit close.
  static final _finalizer = NativeFinalizer(_closer.cast());
  static final _close = _closer.asFunction<int Function(Pointer<Void>)>();

  void release() {
    if (_closed) return;
    _closed = true;
    _finalizer.detach(this);
    _close(_token);
  }
}

final _libc = Platform.isWindows
    ? DynamicLibrary.open('ucrtbase.dll')
    : DynamicLibrary.process();
final _calloc = _libc.lookupFunction<Pointer<Void> Function(Size, Size),
    Pointer<Void> Function(int, int)>('calloc');
final _free = _libc.lookupFunction<Void Function(Pointer<Void>),
    void Function(Pointer<Void>)>('free');

T _buffer<T>(int bytes, T Function(Pointer<Void>) action) {
  final memory = _calloc(1, bytes);
  if (memory == nullptr) throw _unavailable;
  try {
    return action(memory);
  } finally {
    _free(memory);
  }
}

T _utf8<T>(String value, T Function(Pointer<Uint8>) action) {
  final bytes = utf8.encode(value);
  return _buffer(bytes.length + 1, (memory) {
    final ptr = memory.cast<Uint8>();
    ptr.asTypedList(bytes.length).setAll(0, bytes);
    return action(ptr);
  });
}

abstract final class _Posix {
  static void requireSupported() {
    if (!Platform.isLinux && !Platform.isAndroid) throw _unavailable;
  }

  // Linux UAPI: ARM/ARM64 retain their historical O_DIRECTORY/O_NOFOLLOW.
  static final _arm = {
    Abi.linuxArm,
    Abi.linuxArm64,
    Abi.androidArm,
    Abi.androidArm64
  }.contains(Abi.current());
  static int get noFollow => _arm ? 0x8000 : 0x20000;
  static int get _directory => (_arm ? 0x4000 : 0x10000) | noFollow;
  static const _path = 0x200000;
  static const _closeOnExec = 0x80000;
  static final _openAt = _libc.lookupFunction<
      Int32 Function(Int32, Pointer<Uint8>, Int32, VarArgs<(Uint32,)>),
      int Function(int, Pointer<Uint8>, int, int)>('openat');
  static final fdOpen = _libc.lookupFunction<
      Pointer<Void> Function(Int32, Pointer<Uint8>),
      Pointer<Void> Function(int, Pointer<Uint8>)>('fdopen');
  static final close =
      _libc.lookupFunction<Int32 Function(Int32), int Function(int)>('close');
  static final flock = _libc.lookupFunction<Int32 Function(Int32, Int32),
      int Function(int, int)>('flock');
  static final unlinkAt = _libc.lookupFunction<
      Int32 Function(Int32, Pointer<Uint8>, Int32),
      int Function(int, Pointer<Uint8>, int)>('unlinkat');
  static final errno = _libc
      .lookupFunction<Pointer<Int32> Function(), Pointer<Int32> Function()>(
          Platform.isAndroid ? '__errno' : '__errno_location');

  static int _open(int parent, String name, int flags) {
    final fd =
        _utf8(name, (ptr) => _openAt(parent, ptr, flags | _closeOnExec, 0x180));
    if (fd < 0) throw _unavailable;
    return fd;
  }

  static int openDirectory(String path) {
    final parts = p.split(p.normalize(p.absolute(path)));
    final root = _open(-100, parts.first, _directory | _path);
    try {
      return walk(root, parts.skip(1));
    } finally {
      close(root);
    }
  }

  // Referencing a known child needs search permission, not directory listing.
  static int walk(int parent, Iterable<String> names) {
    var fd = _open(parent, '.', _directory | _path);
    try {
      for (final name in names) {
        final child = _open(fd, name, _directory | _path);
        close(fd);
        fd = child;
      }
      return fd;
    } catch (_) {
      close(fd);
      rethrow;
    }
  }

  static int openChild(String path, int flags) {
    final parent = openDirectory(p.dirname(path));
    try {
      return _open(parent, p.basename(path), flags);
    } finally {
      close(parent);
    }
  }
}

final class _UnicodeString extends Struct {
  @Uint16()
  external int length;
  @Uint16()
  external int capacity;
  external Pointer<Uint16> buffer;
}

final class _ObjectAttributes extends Struct {
  @Uint32()
  external int length;
  @IntPtr()
  external int root;
  external Pointer<_UnicodeString> name;
  @Uint32()
  external int flags;
  external Pointer<Void> securityDescriptor;
  external Pointer<Void> securityQualityOfService;
}

abstract final class _Windows {
  static final _dll = DynamicLibrary.open('kernel32.dll');
  static final _create = _dll.lookupFunction<
      IntPtr Function(Pointer<Uint16>, Uint32, Uint32, Pointer<Void>, Uint32,
          Uint32, IntPtr),
      int Function(Pointer<Uint16>, int, int, Pointer<Void>, int, int,
          int)>('CreateFileW');
  static final close = _dll
      .lookupFunction<Int32 Function(IntPtr), int Function(int)>('CloseHandle');
  static final _createRelative = DynamicLibrary.open('ntdll.dll')
      .lookupFunction<
          Int32 Function(
              Pointer<IntPtr>,
              Uint32,
              Pointer<_ObjectAttributes>,
              Pointer<Void>,
              Pointer<Void>,
              Uint32,
              Uint32,
              Uint32,
              Uint32,
              Pointer<Void>,
              Uint32),
          int Function(
              Pointer<IntPtr>,
              int,
              Pointer<_ObjectAttributes>,
              Pointer<Void>,
              Pointer<Void>,
              int,
              int,
              int,
              int,
              Pointer<Void>,
              int)>('NtCreateFile');
  static final _info = _dll.lookupFunction<
      Int32 Function(IntPtr, Int32, Pointer<Void>, Uint32),
      int Function(
          int, int, Pointer<Void>, int)>('GetFileInformationByHandleEx');
  static final _setInfo = _dll.lookupFunction<
      Int32 Function(IntPtr, Int32, Pointer<Void>, Uint32),
      int Function(int, int, Pointer<Void>, int)>('SetFileInformationByHandle');

  static int open(String path,
      {required int access,
      required int share,
      bool create = false,
      bool directory = false}) {
    final parent = _openDirectory(p.dirname(path));
    try {
      return _openAt(parent, p.basename(path),
          access: access, share: share, directory: directory, create: create);
    } finally {
      close(parent);
    }
  }

  static int _openAt(int parent, String name,
      {required int access,
      required int share,
      required bool directory,
      bool create = false}) {
    // NtCreateFile's RootDirectory binds even OPEN_IF to this physical
    // directory. No named ancestor is traversed again, and an untrusted
    // reparse point cannot redirect creation of the fixed lock file.
    final bytes = name.length * 2;
    if (bytes == 0 || bytes > 65532) throw _unavailable;
    return _buffer(
        sizeOf<_ObjectAttributes>() +
            sizeOf<_UnicodeString>() +
            sizeOf<IntPtr>() * 3 +
            bytes +
            2, (memory) {
      final attrs = memory.cast<_ObjectAttributes>();
      final unicode = Pointer<_UnicodeString>.fromAddress(
          attrs.address + sizeOf<_ObjectAttributes>());
      final result = Pointer<IntPtr>.fromAddress(
          unicode.address + sizeOf<_UnicodeString>());
      final ioStatus = (result + 1).cast<Void>(); // IO_STATUS_BLOCK, two words.
      final chars = (result + 3).cast<Uint16>();
      chars.asTypedList(name.length).setAll(0, name.codeUnits);
      unicode.ref
        ..length = bytes
        ..capacity = bytes + 2
        ..buffer = chars;
      attrs.ref
        ..length = sizeOf<_ObjectAttributes>()
        ..root = parent
        ..name = unicode
        ..flags = 0x40; // OBJ_CASE_INSENSITIVE, single child component.
      // FILE_OPEN_IF/FILE_OPEN; FILE_OPEN_REPARSE_POINT and expected kind.
      final status = _createRelative(
          result,
          access,
          attrs,
          ioStatus,
          nullptr,
          0x80,
          share,
          create ? 3 : 1,
          0x200000 | (directory ? 1 : 0x40),
          nullptr,
          0);
      if (status < 0) {
        throw create && status.toUnsigned(32) == 0xc0000043
            ? _busy
            : _unavailable;
      }
      final handle = result.value;
      try {
        _requirePlain(handle, directory: directory);
        return handle;
      } catch (_) {
        close(handle);
        rethrow;
      }
    });
  }

  static void _requirePlain(int handle, {required bool directory}) {
    final attributes = _buffer(8, (memory) {
      if (_info(handle, 9, memory, 8) == 0) throw _unavailable;
      return memory.cast<Uint32>().value;
    });
    if ((attributes & 0x400) != 0 || ((attributes & 0x10) != 0) != directory) {
      throw _unavailable;
    }
  }

  static int _openDirectory(String path) {
    final components = p.split(p.normalize(p.absolute(path)));
    final root = components.first;
    final extended = root.startsWith(r'\\')
        ? r'\\?\UNC\' + root.substring(2)
        : r'\\?\' + root;
    var handle = _buffer((extended.length + 1) * 2, (memory) {
      final ptr = memory.cast<Uint16>();
      ptr.asTypedList(extended.length).setAll(0, extended.codeUnits);
      // Open only the drive/share root by path. Every subsequent lookup
      // names one component relative to an already verified directory.
      final h = _create(ptr, 0xa0, 7, nullptr, 3, 0x02200000, 0);
      if (h == -1) throw _unavailable;
      return h;
    });
    try {
      _requirePlain(handle, directory: true);
      for (final name in components.skip(1)) {
        final child =
            _openAt(handle, name, access: 0xa0, share: 7, directory: true);
        close(handle);
        handle = child;
      }
      return handle;
    } catch (_) {
      close(handle);
      rethrow;
    }
  }

  static void remove(int handle) {
    _buffer(1, (memory) {
      memory.cast<Uint8>().value = 1;
      // FileDispositionInfo (FILE_DISPOSITION_INFO.DeleteFile).
      if (_setInfo(handle, 4, memory, 1) == 0) throw _unavailable;
    });
  }
}
