import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:shiroha_quiz/services/backup/sha256.dart';

List<dynamic> sampleItems() {
  final doc =
      File('docs/product/question-snapshot-authoring.md').readAsStringSync();
  final json =
      doc.replaceAll('\r\n', '\n').split('```json\n').last.split('```').first;
  return (jsonDecode(json) as Map)['items'] as List;
}

Uint8List pack(List<int> body,
    {int count = 3,
    void Function(Map<String, Object?>)? edit,
    bool extra = false,
    bool store = false}) {
  final manifest = <String, Object?>{
    'format': 'shiroha.question-snapshot',
    'formatVersion': 1,
    'packageId': 'a94ea482-d164-4115-be86-8eed859129ac',
    'createdAt': '2026-12-01T01:02:03Z',
    'producerVersion': 'test-1',
    'payload': {
      'path': 'questions.json',
      'bytes': body.length,
      'sha256': sha256Hex(body)
    },
    'itemCount': count,
    'includesCredentials': false,
    'includesLearningHistory': false,
  };
  edit?.call(manifest);
  final archive = Archive();
  for (final (name, bytes) in [
    ('manifest.json', utf8.encode(jsonEncode(manifest))),
    ('questions.json', body),
    if (extra) ('third', <int>[1])
  ]) {
    archive.addFile(ArchiveFile(name, bytes.length, bytes)..compress = !store);
  }
  return Uint8List.fromList(ZipEncoder().encode(archive)!);
}

List<int> payload(List<dynamic> items) =>
    utf8.encode(jsonEncode({'schemaVersion': 1, 'items': items}));
