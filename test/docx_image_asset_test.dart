import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:archive/archive.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:path/path.dart' as p;
import 'package:shiroha_quiz/services/import_pipeline/adapters/docx_document_adapter.dart';
import 'package:shiroha_quiz/services/import_pipeline/document_part.dart';
import 'package:shiroha_quiz/services/import_pipeline/import_parse_request.dart';
import 'package:shiroha_quiz/services/import_pipeline/import_pipeline_service.dart';
import 'package:shiroha_quiz/services/import_pipeline/parsed_document.dart';
import 'package:shiroha_quiz/services/task_manager.dart';

const _documentXml = '<w:document xmlns:w="urn:test"><w:body>'
    '<w:p><w:r><w:t>1. Test item</w:t><w:drawing></w:drawing></w:r></w:p>'
    '<w:p><w:r><w:t>A. First</w:t></w:r></w:p>'
    '<w:p><w:r><w:t>B. Second</w:t></w:r></w:p>'
    '<w:p><w:r><w:t>答案：A</w:t></w:r></w:p>'
    '</w:body></w:document>';

void main() {
  late Directory tempDir;
  late Directory imageRoot;

  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('docx_asset_test');
    imageRoot = await Directory(p.join(tempDir.path, 'images')).create();
  });

  tearDown(() async {
    await tempDir.delete(recursive: true);
  });

  File createMockDocx(String name, Map<String, dynamic> files) {
    final archive = Archive();
    for (final entry in files.entries) {
      List<int> bytes;
      if (entry.value is String) {
        bytes = utf8.encode(entry.value);
      } else {
        bytes = entry.value as List<int>;
      }
      archive.addFile(ArchiveFile(entry.key, bytes.length, bytes));
    }
    final zipBytes = ZipEncoder().encode(archive)!;
    final file = File(p.join(tempDir.path, name));
    file.writeAsBytesSync(zipBytes);
    return file;
  }

  for (final length in [254, 255]) {
    test('reads a PNG with a $length-character archive filename', () async {
      const extension = '.PNG';
      final name = '${'a' * (length - extension.length)}$extension';
      final archivePath = 'word/media/$name';
      final png = img.encodePng(img.Image(width: 2, height: 1));
      final file = createMockDocx('long.docx', {
        'word/document.xml': _documentXml,
        archivePath: png,
      });

      final parsed = await IOOverrides.runZoned(
        () => DocxDocumentAdapter.parse(
            filePath: file.path, sourceName: 'long.docx'),
        getSystemTempDirectory: () => imageRoot,
      );
      addTearDown(parsed.releaseImages);
      expect(parsed.fallbackUsed, isFalse);
      expect(parsed.signals.imageCount, 1);
      final asset = parsed.imageAssets.single;
      final part = parsed.parts.whereType<ImagePart>().single;
      expect(asset.originalPath, archivePath);
      expect(asset.order, 0);
      expect(asset.id, 'long.docx_img_0');
      expect(asset.byteLength, png.length);
      expect(asset.isResolvable, isTrue);
      expect(part.path, archivePath);
      expect(part.resolvedPath, asset.extractedPath);
      final output = File(asset.extractedPath!);
      expect(p.extension(output.path), extension);
      final bytes = await output.readAsBytes();
      expect(bytes, orderedEquals(png));
      expect(img.decodePng(bytes)?.width, 2);
      await parsed.releaseImages();
      expect(imageRoot.listSync(), isEmpty);
    });
  }

  test('same-name parses own independent readable images until release',
      () async {
    final first = createMockDocx('first.docx', {
      'word/document.xml': _documentXml,
      'word/media/image1.png': [1],
    });
    final second = createMockDocx('second.docx', {
      'word/document.xml': _documentXml,
      'word/media/image1.png': [2, 3],
    });

    final parsed = await IOOverrides.runZoned(
      () => Future.wait([first, second].map((file) => DocxDocumentAdapter.parse(
          filePath: file.path, sourceName: 'same.docx'))),
      getSystemTempDirectory: () => imageRoot,
    );
    final files = <File>[];
    for (final document in parsed) {
      final asset = document.imageAssets.single;
      final part = document.parts.whereType<ImagePart>().single;
      expect(asset.originalPath, 'word/media/image1.png');
      expect(asset.isResolvable, isTrue);
      expect(part.path, asset.originalPath);
      expect(part.assetId, asset.id);
      expect(part.resolvedPath, asset.extractedPath);
      expect(document.diagnostics, contains('docxImagePlacement'));
      files.add(File(part.resolvedPath!));
    }
    expect(files.first.parent.path, isNot(files.last.parent.path));
    expect(await files.first.readAsBytes(), [1]);
    expect(await files.last.readAsBytes(), [2, 3]);
    await parsed.first.releaseImages();
    expect(await files.first.parent.exists(), isFalse);
    expect(await files.last.readAsBytes(), [2, 3]);
    await parsed.last.releaseImages();
    expect(imageRoot.listSync(), isEmpty);
  });

  test('text import retains image counts and placeholders without extraction',
      () async {
    final file = createMockDocx('text.docx', {
      'word/document.xml': _documentXml,
      'word/media/image1.png': [2, 4, 6],
    });
    final pipeline = ImportPipelineService.forTesting(
      taskManager: TaskManager.forTesting(),
      textParser: (_, {required taskId, required isMarkdown}) async =>
          fail('unexpected generic text parser'),
      visionParser: (_) async => fail('unexpected vision parser'),
      ocrParser: (
              {required filePath,
              required sourceName,
              required format,
              required explanationRetentionMode}) async =>
          fail('unexpected OCR parser'),
    );
    var tempRootRequests = 0;
    final result = await IOOverrides.runZoned(
      () => pipeline.parseFiles(ImportParseRequest(
        filePaths: [file.path],
        fileNames: const ['text.docx'],
        mode: ImportParseMode.text,
        maxConcurrency: 1,
        taskId: 'docx-text-media',
      )),
      getSystemTempDirectory: () {
        tempRootRequests++;
        return imageRoot;
      },
    );
    expect(tempRootRequests, 0);
    expect(imageRoot.listSync(), isEmpty);
    expect(result.questions, hasLength(1));
    final text = result.diagnostics['rawTextPreview'] as String;
    expect(text, contains('1. Test item [IMAGE]'));
    expect(text, isNot(contains('[Image asset=')));
    final diagnostics = result.diagnostics['text.docx'] as Map;
    expect(diagnostics['partCount'], 5);
    expect(diagnostics['signals']['imageCount'], 1);
    expect(diagnostics, contains('docxImagePlacement'));
    final asset = (diagnostics['imageAssets'] as List).single;
    expect(asset['originalPath'], 'word/media/image1.png');
    expect(asset['byteLength'], 3);
    expect(asset['extractedPath'], isNull);
    expect(asset['isResolvable'], isFalse);
  });

  test('missing document.xml with media falls back without allocating images',
      () async {
    final file = createMockDocx('bad.docx', {
      // missing word/document.xml
      'word/media/image1.png': [0x89, 0x50, 0x4E, 0x47],
    });

    var tempRootRequests = 0;
    final parsed = await IOOverrides.runZoned(
      () => DocxDocumentAdapter.parse(
          filePath: file.path, sourceName: 'bad.docx'),
      getSystemTempDirectory: () {
        tempRootRequests++;
        return imageRoot;
      },
    );
    expect(parsed.fallbackUsed, true);
    expect(parsed.diagnostics['fallbackReason'], contains('word/document.xml'));
    expect(tempRootRequests, 0);
    expect(imageRoot.listSync(), isEmpty);
  });

  test('partial extraction is released before either fallback outcome',
      () async {
    final file = createMockDocx('partial.docx', {
      'word/document.xml': _documentXml,
      'word/media/first.png': [1],
      'word/media/second.png': [2],
    });
    final parentZone = Zone.current;
    for (final failFallback in [false, true]) {
      File? firstImage;
      var firstImageWritten = false;
      final parsed = await IOOverrides.runZoned(
        () => DocxDocumentAdapter.parseForTesting(
          sourceName: 'partial.docx',
          readBytes: file.readAsBytes,
          fallbackToText: (_) {
            expect(imageRoot.listSync(), isEmpty);
            if (failFallback) throw FileSystemException('fallback', file.path);
            return 'fallback text';
          },
        ),
        getSystemTempDirectory: () => imageRoot,
        createFile: (path) {
          final output = parentZone.run(() => File(path));
          if (p.isWithin(imageRoot.path, path)) {
            if (firstImage != null) {
              firstImageWritten = firstImage!.existsSync();
              throw FileSystemException('simulated write failure', path);
            }
            firstImage = output;
          }
          return output;
        },
      );
      expect(firstImageWritten, isTrue);
      expect(imageRoot.listSync(), isEmpty);
      expect(parsed.fallbackUsed, isTrue);
      expect(
          parsed.contentStatus,
          failFallback
              ? ParsedDocumentContentStatus.infrastructureFailure
              : ParsedDocumentContentStatus.usable);
      expect(parsed.imageAssets, isEmpty);
      expect(parsed.toPlainTextForParsing(), isNot(contains(tempDir.path)));
      expect(parsed.diagnostics.toString(), isNot(contains(tempDir.path)));
    }
  });
}
