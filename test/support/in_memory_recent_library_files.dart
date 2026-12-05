import 'package:shiroha_quiz/application/file_library/file_library_ports.dart';
import 'package:shiroha_quiz/domain/assets/library_file.dart';

/// Both metadata reads use the fixture's own file catalog and read behavior.
mixin InMemoryRecentLibraryFiles implements LibraryFileRepositoryPort {
  Future<List<LibraryFile>> readFixtureFiles();

  @override
  Future<List<LibraryFile>> findAll() => readFixtureFiles();

  @override
  Future<List<LibraryFile>> findRecent({required int limit}) async {
    final files = List.of(await readFixtureFiles())
      ..sort((left, right) {
        final created = right.createdAt.compareTo(left.createdAt);
        return created != 0 ? created : left.fileId.compareTo(right.fileId);
      });
    return files.take(limit).toList(growable: false);
  }
}
