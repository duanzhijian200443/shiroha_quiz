import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:shiroha_quiz/domain/content/content_node.dart';
import 'package:shiroha_quiz/domain/question/question_draft_v2.dart';
import 'package:shiroha_quiz/services/import_pipeline/local_question_snapshot.dart';

import 'local_question_snapshot_fixture.dart';

Matcher rejected([String? code]) => throwsA(isA<SnapshotFormatException>()
    .having((e) => e.code, 'safe code', code ?? isNotEmpty));

void main() {
  test('offline authoring script produces a file accepted by the App decoder',
      () async {
    final temp = await Directory.systemTemp.createTemp('snapshot_author_');
    try {
      final input = File('${temp.path}/questions.json');
      final output = File('${temp.path}/sample.shiroha-content');
      await input.writeAsBytes(payload(sampleItems()));
      final run = await Process.run(Platform.isWindows ? 'python' : 'python3', [
        '-I',
        '-B',
        'tool/content_snapshot/pack.py',
        input.path,
        output.path
      ]);
      expect(run.exitCode, 0);
      final snapshot = LocalQuestionSnapshot.decode(await output.readAsBytes());
      expect(snapshot.items.map((i) => i.draft.kind), QuestionKind.values);
    } finally {
      await temp.delete(recursive: true);
    }
  });
  test('enforces both ends of the inclusive 1 through 50 item range', () {
    final source = sampleItems().last as Map;
    for (final count in [0, 1, 50, 51]) {
      final items = [
        for (var i = 0; i < count; i++) {...source, 'itemKey': 'q$i'}
      ];
      final bytes = pack(payload(items), count: count);
      if (count == 1 || count == 50) {
        expect(LocalQuestionSnapshot.decode(bytes).items, hasLength(count));
      } else {
        expect(() => LocalQuestionSnapshot.decode(bytes), rejected());
      }
    }
  });
  for (final store in [true, false]) {
    test('published template round trips, store=$store', () {
      final archive = pack(payload(sampleItems()), store: store);
      final result = LocalQuestionSnapshot.decode(archive);
      expect(result.items.map((i) => i.draft.kind), QuestionKind.values);
      final choice = result.items.first.draft;
      expect((choice.answer! as ChoiceAnswer).optionIds,
          [choice.options[1].optionId]);
      expect(choice.explanation!.nodes, isEmpty);
      expect(choice.stem.nodes[1], isA<InlineMathNode>());
      final blank = result.items[1].draft;
      expect((blank.stem.nodes[1] as BlockMathNode).latex,
          r'\frac{1}{2}+\frac{1}{2}=\square');
      expect(blank.explanation, isNull);
      expect(result.items.last.draft.answer, isNull);
      final second = LocalQuestionSnapshot.decode(archive);
      expect(result.fingerprint, second.fingerprint);
      expect(second.items.first.draft.questionId, isNot(choice.questionId));
    });
  }

  test('typed empty content answer survives with its original type', () {
    final items = sampleItems();
    items.last['answer'] = {'type': 'content', 'content': []};
    final result = LocalQuestionSnapshot.decode(pack(payload(items)));
    expect((result.items.last.draft.answer! as ContentAnswer).content.nodes,
        isEmpty);
  });

  test(
      'declines manifest flags, wrong digest, count, date and targeting fields',
      () {
    final source = payload(sampleItems());
    for (final edit in <void Function(Map<String, Object?>)>[
      (m) => m['includesCredentials'] = true,
      (m) => m['itemCount'] = 2,
      (m) => m['createdAt'] = '2026-02-31T00:00:00Z',
      (m) => m['targetBank'] = 'untrusted',
      (m) => (m['payload'] as Map)['sha256'] = '0' * 64,
    ]) {
      expect(() => LocalQuestionSnapshot.decode(pack(source, edit: edit)),
          rejected());
    }
  });

  test(
      'rejects invalid UTF-8, duplicate JSON keys, unsupported nodes and dangling references',
      () {
    expect(() => LocalQuestionSnapshot.decode(pack([255])), rejected());
    final text = utf8.decode(payload(sampleItems())).replaceFirst(
        '"schemaVersion":1', '"schemaVersion":1,"schemaVersion":1');
    expect(() => LocalQuestionSnapshot.decode(pack(utf8.encode(text))),
        rejected());
    for (final edit in <void Function(List<dynamic>)>[
      (items) => items[1]['itemKey'] = 'q1',
      (items) => items[0]['options'][0]['optionKey'] = 'nine',
      (items) => items[0]['answer']['optionKeys'] = ['missing'],
      (items) => items[1]['stem'] = [
            {'type': 'image', 'path': 'asset'}
          ],
      (items) => items[0].remove('explanation'),
    ]) {
      final items = sampleItems();
      edit(items);
      expect(
          () => LocalQuestionSnapshot.decode(pack(payload(items))), rejected());
    }
  });

  test(
      'enforces exact entries, consistent headers, regular file mode, encryption and input limit',
      () {
    final body = payload(sampleItems());
    expect(() => LocalQuestionSnapshot.decode(pack(body, extra: true)),
        rejected());
    expect(
        () => LocalQuestionSnapshot.decode(
            Uint8List(LocalQuestionSnapshot.maxArchiveBytes + 1)),
        rejected('size_limit'));
    for (final fault in [
      'local-name',
      'local-method',
      'extra-local',
      'symlink',
      'encrypted',
      'crc'
    ]) {
      final bytes = pack(body, store: true);
      final data = ByteData.sublistView(bytes);
      final cd = data.getUint32(bytes.length - 6, Endian.little);
      switch (fault) {
        case 'local-name':
          bytes[30] = 0x4e;
        case 'local-method':
          bytes[8] = 12;
        case 'extra-local':
          data.setUint32(cd + 42, 1, Endian.little);
        case 'symlink':
          data.setUint32(cd + 38, 0xa1ff0000, Endian.little);
        case 'encrypted':
          bytes[cd + 8] |= 1;
        case 'crc':
          bytes[cd + 16] ^= 1;
          bytes[14] ^= 1;
      }
      expect(() => LocalQuestionSnapshot.decode(bytes), rejected(),
          reason: fault);
    }
  });

  test(
      'size limits cover actual expansion even when both headers understate the size',
      () {
    final bytes = pack(payload(sampleItems()));
    final data = ByteData.sublistView(bytes);
    final dir = data.getUint32(bytes.length - 6, Endian.little);
    data.setUint32(dir + 24, 1, Endian.little);
    data.setUint32(22, 1, Endian.little);
    expect(() => LocalQuestionSnapshot.decode(bytes), rejected('size_limit'));
  });
}
