import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:archive/archive.dart' show getCrc32;
import 'package:uuid/uuid.dart';

import '../../domain/generated_question/generated_question_contract.dart';
import '../../domain/question/question_draft_v2.dart';
import '../backup/sha256.dart';

typedef LocalSnapshotItem = ({String itemKey, QuestionDraftV2 draft});

final class SnapshotFormatException implements Exception {
  const SnapshotFormatException(this.code, [this.itemIndex]);
  final String code;
  final int? itemIndex;

  @override
  String toString() => 'SnapshotFormatException($code)';
}

Never _invalid() => throw const SnapshotFormatException('malformed_package');
void _require(bool valid) {
  if (!valid) _invalid();
}

final class LocalQuestionSnapshot {
  LocalQuestionSnapshot._(
      this.packageId, this.fingerprint, List<LocalSnapshotItem> items)
      : items = List.unmodifiable(items);
  final String packageId, fingerprint;
  final List<LocalSnapshotItem> items;
  static const maxArchiveBytes = 2 * 1024 * 1024;
  static const maxPayloadBytes = 1024 * 1024;
  static const maxManifestBytes = 64 * 1024;

  factory LocalQuestionSnapshot.decode(Uint8List bytes) {
    int? itemIndex;
    try {
      final entries = _SnapshotZip(bytes).read();
      final manifest = entries['manifest.json']!;
      final body = entries['questions.json']!;
      final m = generatedObject(
          generatedDecode(utf8.decode(manifest), maxBytes: maxManifestBytes),
          const [
            'format',
            'formatVersion',
            'packageId',
            'createdAt',
            'producerVersion',
            'itemCount',
            'payload',
            'includesLearningHistory',
            'includesCredentials'
          ]);
      _require(m['format'] == 'shiroha.question-snapshot' &&
          generatedInt(m['formatVersion']) == 1 &&
          m['includesLearningHistory'] == false &&
          m['includesCredentials'] == false);
      final id = m['packageId'];
      if (id is! String ||
          !RegExp(r'^[0-9a-fA-F]{8}(?:-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}$')
              .hasMatch(id)) {
        _invalid();
      }
      _require(_utcTimestamp(m['createdAt']));
      final producer = m['producerVersion'];
      _require(producer is String &&
          RegExp(r'^[A-Za-z0-9][A-Za-z0-9._+-]{0,63}$').hasMatch(producer));
      final count = generatedInt(m['itemCount'], min: 1, max: 50);
      final payload =
          generatedObject(m['payload'], const ['path', 'bytes', 'sha256']);
      _require(payload['path'] == 'questions.json');
      final digest = sha256Hex(body);
      if (generatedInt(payload['bytes'], min: 1, max: maxPayloadBytes) !=
              body.length ||
          generatedDigest(payload['sha256']) != digest) {
        throw const SnapshotFormatException('integrity_failed');
      }
      final root = generatedObject(
          generatedDecode(utf8.decode(body)), const ['schemaVersion', 'items']);
      _require(generatedInt(root['schemaVersion']) == 1);
      final rawItems = generatedList(root['items']);
      _require(rawItems.length == count);
      final keys = <String>{};
      final items = <LocalSnapshotItem>[];
      for (var i = 0; i < count; i++) {
        itemIndex = i;
        final item = _readItem(rawItems[i]);
        _require(keys.add(item.itemKey));
        items.add(item);
      }
      return LocalQuestionSnapshot._(id.toLowerCase(),
          sha256Hex(ascii.encode('${sha256Hex(manifest)}:$digest')), items);
    } on GeneratedQuestionException catch (e) {
      final code = switch (e.failure) {
        GeneratedFailure.resourceLimit => 'size_limit',
        GeneratedFailure.unsafePayload ||
        GeneratedFailure.unsupportedContent =>
          'unsupported_content',
        _ => 'malformed_package'
      };
      throw SnapshotFormatException(code, itemIndex);
    } on SnapshotFormatException catch (e) {
      throw SnapshotFormatException(e.code, e.itemIndex ?? itemIndex);
    } on FormatException {
      throw SnapshotFormatException('malformed_package', itemIndex);
    } on IOException {
      throw const SnapshotFormatException('malformed_package');
    } on RangeError {
      throw SnapshotFormatException('malformed_package', itemIndex);
    }
  }
}

bool _utcTimestamp(Object? value) {
  if (value is! String ||
      !RegExp(r'^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d(?:\.\d+)?(?:Z|\+00:00)$')
          .hasMatch(value)) {
    return false;
  }
  final utc = DateTime.tryParse(value);
  return utc != null &&
      utc.isUtc &&
      utc.toIso8601String().substring(0, 19) == value.substring(0, 19);
}

LocalSnapshotItem _readItem(Object? raw) {
  generatedSize(raw, GeneratedLimits.itemBytes);
  final item = generatedObject(raw,
      const ['itemKey', 'kind', 'stem', 'options', 'answer', 'explanation']);
  final key = generatedToken(item['itemKey']);
  final kind =
      QuestionKind.values.where((k) => k.name == item['kind']).firstOrNull;
  if (kind == null) _invalid();
  const uuid = Uuid();
  final options = <QuestionOption>[];
  final optionIds = <String, String>{};
  final labels = <String>{};
  for (final value in generatedList(item['options'], max: 26)) {
    final option =
        generatedObject(value, const ['optionKey', 'label', 'content']);
    final local = generatedToken(option['optionKey']);
    final label = option['label'];
    if (label is! String ||
        label.isEmpty ||
        !labels.add(label) ||
        optionIds.containsKey(local)) {
      _invalid();
    }
    final id = uuid.v4();
    optionIds[local] = id;
    options.add(QuestionOption(
        optionId: id,
        label: label,
        content: generatedContent(option['content'], nonempty: true)));
  }
  _require(kind == QuestionKind.singleChoice
      ? options.length >= 2
      : options.isEmpty);
  QuestionAnswer? answer;
  if (item['answer'] != null) {
    if (kind == QuestionKind.singleChoice) {
      final m = generatedObject(item['answer'], const ['type', 'optionKeys']);
      final refs = generatedList(m['optionKeys'], max: 1);
      _require(m['type'] == 'choice' && refs.length == 1);
      final option = optionIds[generatedToken(refs.single)];
      if (option == null) _invalid();
      answer = ChoiceAnswer(optionIds: [option]);
    } else {
      final m = generatedObject(item['answer'], const ['type', 'content']);
      _require(m['type'] == 'content');
      answer = ContentAnswer(content: generatedContent(m['content']));
    }
  }
  return (
    itemKey: key,
    draft: QuestionDraftV2(
        questionId: uuid.v4(),
        kind: kind,
        stem: generatedContent(item['stem'], nonempty: true),
        options: options,
        answer: answer,
        explanation: item['explanation'] == null
            ? null
            : generatedContent(item['explanation']))
  );
}

/// Reads only the two regular root entries. Local headers and their ranges
/// must agree with the central directory before any bytes are released.
final class _SnapshotZip {
  _SnapshotZip(this.bytes) : data = ByteData.sublistView(bytes);
  final Uint8List bytes;
  final ByteData data;
  int u16(int offset) => data.getUint16(offset, Endian.little);
  int u32(int offset) => data.getUint32(offset, Endian.little);
  Uint8List slice(int start, int end) =>
      Uint8List.sublistView(bytes, start, end);

  Map<String, Uint8List> read() {
    if (bytes.length > LocalQuestionSnapshot.maxArchiveBytes) {
      throw const SnapshotFormatException('size_limit');
    }
    var end = bytes.length - 22;
    final lower = max(0, end - 65535);
    while (end >= lower &&
        !(u32(end) == 0x06054b50 && end + 22 + u16(end + 20) == bytes.length)) {
      end--;
    }
    _require(end >= lower &&
        u32(end + 4) == 0 &&
        u16(end + 8) == 2 &&
        u16(end + 10) == 2);
    final directory = u32(end + 16);
    _require(directory + u32(end + 12) == end);
    var cursor = directory;
    final ranges = <({int start, int end})>[];
    final result = <String, Uint8List>{};
    for (var i = 0; i < 2; i++) {
      _require(cursor + 46 <= end &&
          u32(cursor) == 0x02014b50 &&
          u16(cursor + 34) == 0);
      final flags = u16(cursor + 8), method = u16(cursor + 10);
      _require((flags & ~0x080e) == 0 && (method == 0 || method == 8));
      final crc = u32(cursor + 16),
          compressed = u32(cursor + 20),
          size = u32(cursor + 24);
      final nameLength = u16(cursor + 28), extraLength = u16(cursor + 30);
      final name = ascii.decode(slice(cursor + 46, cursor + 46 + nameLength));
      _require((name == 'questions.json' || name == 'manifest.json') &&
          !result.containsKey(name));
      final cap = name == 'questions.json'
          ? LocalQuestionSnapshot.maxPayloadBytes
          : LocalQuestionSnapshot.maxManifestBytes;
      if (size > cap) throw const SnapshotFormatException('size_limit');
      final attributes = u32(cursor + 38);
      final fileType = (attributes >> 16) & 0xf000;
      _require(
          (attributes & 0x10) == 0 && (fileType == 0 || fileType == 0x8000));
      final local = u32(cursor + 42);
      _require(local + 30 <= directory &&
          u32(local) == 0x04034b50 &&
          flags == u16(local + 6) &&
          method == u16(local + 8));
      _require(u16(local + 26) == nameLength &&
          ascii.decode(slice(local + 30, local + 30 + nameLength)) == name);
      _checkExtra(cursor + 46 + nameLength, extraLength);
      final localExtra = local + 30 + nameLength;
      _checkExtra(localExtra, u16(local + 28));
      final start = localExtra + u16(local + 28);
      var stop = start + compressed;
      _require(stop <= directory);
      final descriptor = (flags & 8) != 0;
      for (final (offset, expected) in [
        (14, crc),
        (18, compressed),
        (22, size)
      ]) {
        final actual = u32(local + offset);
        _require(actual == expected || descriptor && actual == 0);
      }
      if (descriptor) {
        if (u32(stop) == 0x08074b50) stop += 4;
        _require(stop + 12 <= directory &&
            u32(stop) == crc &&
            u32(stop + 4) == compressed &&
            u32(stop + 8) == size);
        stop += 12;
      }
      ranges.add((start: local, end: stop));
      final raw = slice(start, start + compressed);
      final Uint8List decoded;
      if (method == 0) {
        _require(compressed == size);
        decoded = raw;
      } else {
        final output = _BoundedOutput(size);
        final inflate = ZLibDecoder(raw: true).startChunkedConversion(output);
        inflate.add(raw);
        inflate.close();
        decoded = output.bytes.takeBytes();
      }
      if (decoded.length != size || getCrc32(decoded) != crc) {
        throw const SnapshotFormatException('integrity_failed');
      }
      result[name] = decoded;
      cursor += 46 + nameLength + extraLength + u16(cursor + 32);
    }
    ranges.sort((a, b) => a.start.compareTo(b.start));
    _require(cursor == end &&
        ranges.first.start == 0 &&
        ranges.first.end == ranges.last.start &&
        ranges.last.end == directory);
    return result;
  }

  void _checkExtra(int start, int length) {
    final end = start + length;
    while (start < end) {
      _require(start + 4 <= end);
      final id = u16(start);
      // ZIP64, AES and alternate Unicode paths change fields used for admission.
      _require(id != 1 && id != 0x9901 && id != 0x7075);
      start += 4 + u16(start + 2);
    }
    _require(start == end);
  }
}

final class _BoundedOutput implements Sink<List<int>> {
  _BoundedOutput(this.limit);
  final int limit;
  final bytes = BytesBuilder(copy: false);
  @override
  void add(List<int> chunk) {
    if (chunk.length > limit - bytes.length) {
      throw const SnapshotFormatException('size_limit');
    }
    bytes.add(chunk);
  }

  @override
  void close() {}
}
