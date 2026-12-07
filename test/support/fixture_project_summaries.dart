import 'package:shiroha_quiz/application/projects/project_repository.dart';
import 'package:shiroha_quiz/domain/projects/project.dart';

Future<Set<String>> fixtureLinkedKeys(
  Iterable<String> candidates,
  Future<List<String>> Function(String key) listProjectIds,
) async =>
    {
      for (final key in Set<String>.of(candidates))
        if ((await listProjectIds(key)).isNotEmpty) key,
    };

List<ProjectWithCounts> fixtureProjectSummaries(
  Iterable<Project> projects, {
  Map<String, Set<String>> files = const {},
  Map<String, Set<String>> banks = const {},
  String? linkedFileId,
}) {
  final ordered = projects.toList()
    ..sort((left, right) {
      final created = left.createdAt.compareTo(right.createdAt);
      return created != 0 ? created : left.projectId.compareTo(right.projectId);
    });
  return [
    for (final project in ordered)
      if (linkedFileId == null ||
          (files[project.projectId]?.contains(linkedFileId) ?? false))
        (
          project: project,
          fileCount: files[project.projectId]?.length ?? 0,
          bankCount: banks[project.projectId]?.length ?? 0,
        ),
  ];
}
