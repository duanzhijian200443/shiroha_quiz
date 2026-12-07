import 'dart:math';

import '../../core/database/sqflite_runtime.dart';
import '../../core/database/training_content_v29_schema.dart';
import '../../domain/training/category_key.dart';
import '../../domain/training/training_content.dart';
import '../../domain/training/training_content_member.dart';

/// Internal admission signal; callers map it to their safe result boundary.
final class TrainingContentRevisionMismatch implements Exception {
  const TrainingContentRevisionMismatch();
}

/// Reads one authoritative configuration through the caller's transaction.
/// When provided, revision admission precedes member decoding and selection.
/// Missing content is null; malformed persisted data throws and is never healed.
Future<TrainingContent?> readTrainingContent(
  DatabaseExecutor db,
  String id, {
  int? expectedRevision,
}) async {
  final rows = await db
      .query(trainingContentsTable, where: 'content_id = ?', whereArgs: [id]);
  if (rows.isEmpty) return null;
  final row = rows.single;
  final revision = row['revision'] as int;
  if (revision <= 0) {
    throw const FormatException('Invalid training revision.');
  }
  if (expectedRevision != null && revision != expectedRevision) {
    throw const TrainingContentRevisionMismatch();
  }
  final category = _contentCategory(row);
  final members = await db.query(trainingContentMembersTable,
      where: 'content_id = ?',
      whereArgs: [id],
      orderBy: 'position ASC, bank_name ASC');
  return _decodeContent(row, category, members);
}

/// Reads IDs from an ordered category listing through its original transaction.
/// An FFI TEXT read can strip a leading BOM. Bind those decoded IDs, then group
/// by the input slot so an alias or missing parent has the same effect as an
/// individual lookup. A parent without members must still reach validation.
Future<Map<String, TrainingContent>> readListedTrainingContents(
    DatabaseExecutor db, List<String> ids) async {
  const batchSize = 256;
  final contents = <String, TrainingContent>{};
  for (var start = 0; start < ids.length; start += batchSize) {
    final batch = ids.sublist(start, min(start + batchSize, ids.length));
    final values = List.generate(batch.length, (i) => '($i, ?)').join(', ');
    final rows = await db.rawQuery('''
      WITH requested(slot, id) AS (VALUES $values)
      SELECT requested.slot, c.*, m.content_id IS NOT NULL AS has_member,
        m.bank_name, m.weight_percent, m.position, m.binding_status, m.invalidation_reason
      FROM requested
      JOIN $trainingContentsTable c ON c.content_id = requested.id
      LEFT JOIN $trainingContentMembersTable m ON m.content_id = requested.id
      ORDER BY requested.slot, m.position, m.bank_name
    ''', batch);
    final groups = List.generate(batch.length, (_) => <Map<String, Object?>>[]);
    for (final row in rows) {
      groups[row['slot'] as int].add(row);
    }
    for (var i = 0; i < batch.length; i++) {
      final group = groups[i];
      if (group.isEmpty) {
        throw const FormatException('Missing listed training content.');
      }
      final parent = group.first;
      contents[batch[i]] = _decodeContent(parent, _contentCategory(parent),
          group.where((row) => row['has_member'] == 1));
    }
  }
  return contents;
}

CategoryKey _contentCategory(Map<String, Object?> row) {
  const codec = CategoryKeyCodec();
  final encoded = row['category_key'] as String;
  final category = codec.decodeString(encoded);
  if (codec.encodeString(category) != encoded) {
    throw const FormatException('Invalid training category.');
  }
  return category;
}

TrainingContent _decodeContent(Map<String, Object?> row, CategoryKey category,
    Iterable<Map<String, Object?>> members) {
  return TrainingContent(
    contentId: row['content_id'] as String,
    categoryKey: category,
    name: row['name'] as String,
    questionLimit: row['question_limit'] as int,
    sortOrder: row['sort_order'] as int,
    revision: row['revision'] as int,
    members: [
      for (final member in members)
        TrainingContentMember(
          bankName: member['bank_name'] as String,
          weightPercent: member['weight_percent'] as int,
          position: member['position'] as int,
          bindingStatus: TrainingBindingStatus.values
              .byName(member['binding_status'] as String),
          invalidationReason: member['invalidation_reason'] == null
              ? null
              : TrainingBindingInvalidationReason.values
                  .byName(member['invalidation_reason'] as String),
        )
    ],
  );
}
