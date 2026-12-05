library;

import '../parsed_artifacts/parsed_artifact_lifecycle.dart';
import 'retrieval.dart';
import 'retrieval_ports.dart';

final class RetrievalService {
  RetrievalService(
      {required RetrievalScopeResolverPort scopeResolver,
      required RetrievalArtifactSourcePort artifactSource,
      required RetrievalIndexPort index,
      required RetrievalChunkerPort chunker})
      : _scopeResolver = scopeResolver,
        _artifactSource = artifactSource,
        _index = index,
        _chunker = chunker;

  static const String lexicalProjectionVersion = 'rag1.lexical.v1';
  static const int maxQueryScalars = 200;
  static const int maxTokens = 32;
  static const int maxFiles = 64;
  static const int maxLimit = 20;
  static const int maxHitBytes = 6000;
  static const int maxResultBytes = 24000;

  final RetrievalScopeResolverPort _scopeResolver;
  final RetrievalArtifactSourcePort _artifactSource;
  final RetrievalIndexPort _index;
  final RetrievalChunkerPort _chunker;

  Future<RetrievalResult> retrieve(
      {required RetrievalScopeRequest scope,
      required String query,
      int limit = 8,
      RetrievalStrategy strategy = RetrievalStrategy.lexicalV1,
      RetrievalExecutionEvidence? executionEvidence,
      Future<void> Function()? validateAccess,
      AssistantLexicalRetryAccess? assistantRetryAccess}) async {
    if (query.trim().isEmpty ||
        query.runes.length > maxQueryScalars ||
        limit < 1 ||
        limit > maxLimit ||
        strategy != RetrievalStrategy.lexicalV1) {
      throw const RetrievalException(RetrievalFailure.invalidRequest);
    }
    final expression = buildLexicalMatchExpression(query);
    if (expression.isEmpty) {
      throw const RetrievalException(RetrievalFailure.invalidRequest);
    }
    final retryExpression =
        assistantRetryAccess == null ? null : _assistantRetryExpression(query);
    final index = _index;
    final retryIndex =
        retryExpression != null && index is AssistantLexicalIndexPort
            ? index
            : null;
    final verifiedBuildIds = <String, String>{};
    final rawIds = await _scopeResolver.resolveFileIds(scope);
    final fileIds = <String>{...rawIds}.toList()..sort();
    if (fileIds.isEmpty) {
      throw const RetrievalException(RetrievalFailure.scopeEmpty);
    }
    if (fileIds.length > maxFiles) {
      throw const RetrievalException(RetrievalFailure.invalidRequest);
    }

    final snapshots = <RetrievalArtifactSnapshot>[];
    final issues = <RetrievalFileIssue>[];
    for (final fileId in fileIds) {
      await validateAccess?.call();
      try {
        final loaded = await _artifactSource.loadCurrent(fileId);
        await validateAccess?.call();
        final projection = _chunker.project(
            fileId: fileId,
            artifactId: loaded.identity.artifactId,
            revision: loaded.identity.revision,
            document: loaded.sourceDocument);
        await validateAccess?.call();
        executionEvidence?.buildEntered();
        if (retryIndex != null) {
          final build = await retryIndex.ensureVisibleBuild(
              snapshot: loaded.identity,
              chunkerVersion: _chunker.version,
              lexicalProjectionVersion: lexicalProjectionVersion,
              chunks: projection.chunks);
          executionEvidence?.buildCompleted(build.effect);
          verifiedBuildIds[fileId] = build.buildId;
        } else if (index is RetrievalIndexEvidencePort) {
          final effect = await (index as RetrievalIndexEvidencePort)
              .ensureBuildWithEvidence(
                  snapshot: loaded.identity,
                  chunkerVersion: _chunker.version,
                  lexicalProjectionVersion: lexicalProjectionVersion,
                  chunks: projection.chunks);
          executionEvidence?.buildCompleted(effect);
        } else {
          await index.ensureBuild(
              snapshot: loaded.identity,
              chunkerVersion: _chunker.version,
              lexicalProjectionVersion: lexicalProjectionVersion,
              chunks: projection.chunks);
          // No transaction evidence: retain unknown effect, including success.
        }
        await validateAccess?.call();
        final current = await _artifactSource.readCurrentIdentity(fileId);
        if (current == null || !current.sameGeneration(loaded.identity)) {
          issues.add(RetrievalFileIssue(
              fileId: fileId, code: RetrievalFileIssueCode.sourceChanged));
          continue;
        }
        snapshots.add(loaded.identity);
        if (projection.unsupportedExcluded) {
          issues.add(RetrievalFileIssue(
              fileId: fileId,
              code: RetrievalFileIssueCode.unsupportedContentExcluded));
        }
      } on ParsedArtifactLifecycleException catch (error) {
        issues.add(RetrievalFileIssue(
          fileId: fileId,
          code: switch (error.failure) {
            ParsedArtifactLifecycleFailure.fileNotFound ||
            ParsedArtifactLifecycleFailure.sourceUnavailable =>
              RetrievalFileIssueCode.fileUnavailable,
            ParsedArtifactLifecycleFailure.artifactMissing =>
              RetrievalFileIssueCode.artifactMissing,
            ParsedArtifactLifecycleFailure.artifactCorrupt =>
              RetrievalFileIssueCode.artifactCorrupt,
            ParsedArtifactLifecycleFailure.payloadUnsupported =>
              RetrievalFileIssueCode.payloadUnsupported,
            _ => RetrievalFileIssueCode.indexBuildFailed,
          },
        ));
      } on RetrievalException catch (error) {
        if (error.failure == RetrievalFailure.invalidRequest ||
            error.failure == RetrievalFailure.accessDenied) {
          rethrow;
        }
        issues.add(RetrievalFileIssue(
            fileId: fileId,
            code: error.failure == RetrievalFailure.sourceChanged
                ? RetrievalFileIssueCode.sourceChanged
                : RetrievalFileIssueCode.indexBuildFailed));
      } catch (_) {
        issues.add(RetrievalFileIssue(
            fileId: fileId, code: RetrievalFileIssueCode.indexBuildFailed));
      }
    }
    await validateAccess?.call();
    if (snapshots.isEmpty) {
      if (issues.isEmpty) {
        throw const RetrievalException(RetrievalFailure.scopeUnavailable);
      }
      return RetrievalResult(
          frozenScopeSnapshot: RetrievalScopeSnapshot(const []),
          rankedHits: const [],
          perFileIssues: issues);
    }
    final searchResult = retryIndex != null &&
            snapshots.length == fileIds.length &&
            issues.every((i) =>
                i.code == RetrievalFileIssueCode.unsupportedContentExcluded)
        ? await retryIndex.search(
            snapshots: snapshots,
            matchExpression: expression,
            limit: limit,
            maxHitBytes: maxHitBytes,
            maxResultBytes: maxResultBytes,
            assistantRetry: (
                access: assistantRetryAccess!,
                expression: retryExpression!,
                chunkerVersion: _chunker.version,
                verifiedBuildIds: Map.unmodifiable(verifiedBuildIds)
              ))
        : await index.search(
            snapshots: snapshots,
            matchExpression: expression,
            limit: limit,
            maxHitBytes: maxHitBytes,
            maxResultBytes: maxResultBytes);
    await validateAccess?.call();
    for (final fileId in searchResult.sourceChangedFileIds) {
      issues.add(RetrievalFileIssue(
          fileId: fileId, code: RetrievalFileIssueCode.sourceChanged));
    }
    for (final fileId in searchResult.unavailableIndexFileIds) {
      issues.add(RetrievalFileIssue(
          fileId: fileId, code: RetrievalFileIssueCode.indexBuildFailed));
    }
    return RetrievalResult(
        frozenScopeSnapshot: RetrievalScopeSnapshot(snapshots),
        rankedHits: searchResult.hits,
        perFileIssues: issues);
  }

  Future<List<String>> resolveScopeFileIds(RetrievalScopeRequest scope) =>
      _scopeResolver.resolveFileIds(scope);

  Future<void> removeIndex(String fileId) => _index.removeIndex(fileId);
}

// Interleave distinct CJK bigrams into two disjoint OR groups. A row needs
// evidence from both groups. Each term appears once, within the strict query's
// token budget. Latin terms already formed independent strict OR alternatives.
String? _assistantRetryExpression(String query) {
  final bigrams = <String>{};
  for (final match in _cjkRuns.allMatches(query)) {
    final run = match.group(0)!;
    if (run.length > 1) bigrams.addAll(_cjkTerms(run));
  }
  if (bigrams.length < 3) return null;
  final groups = [<String>[], <String>[]];
  for (final (i, term) in bigrams.indexed) {
    groups[i % 2].add('"$term"');
  }
  return groups.map((g) => '(${g.join(' OR ')})').join(' AND ');
}

final _cjkRuns = RegExp(r'[\u3400-\u4dbf\u4e00-\u9fff\uf900-\ufaff]+');

Iterable<String> _cjkTerms(String run) sync* {
  // All admitted CJK ranges consist of BMP scalars.
  if (run.length == 1) yield run;
  for (var i = 1; i < run.length; i++) {
    yield run.substring(i - 1, i + 1);
  }
}

String buildLexicalMatchExpression(String query) {
  final words = RegExp(r'[A-Za-z0-9]+(?:[_-][A-Za-z0-9]+)*')
      .allMatches(query)
      .map((m) => m.group(0)!.toLowerCase())
      .toList();
  final cjkRuns = _cjkRuns.allMatches(query).map((m) => m.group(0)!);
  final groups = <String>[];
  var tokenCount = words.length;
  for (final word in words) {
    groups.add('"${word.replaceAll('"', '""')}"');
  }
  for (final run in cjkRuns) {
    final terms = _cjkTerms(run).toList();
    tokenCount += terms.length;
    groups.add('(${terms.map((term) => '"$term"').join(' AND ')})');
  }
  if (tokenCount > RetrievalService.maxTokens) {
    throw const RetrievalException(RetrievalFailure.invalidRequest);
  }
  return groups.join(' OR ');
}

String lexicalProjection(String input) {
  final output = <String>[];
  for (final match in RegExp(
          r'[A-Za-z0-9]+(?:[_-][A-Za-z0-9]+)*|[\u3400-\u4dbf\u4e00-\u9fff\uf900-\ufaff]+')
      .allMatches(input)) {
    final token = match.group(0)!;
    final chars = token.runes.toList();
    if (RegExp(r'^[A-Za-z0-9]').hasMatch(token)) {
      output.add(token.toLowerCase());
    } else if (chars.length == 1) {
      output.add(token);
    } else {
      for (var i = 0; i < chars.length - 1; i++) {
        output.add(String.fromCharCodes(chars.sublist(i, i + 2)));
      }
    }
  }
  return output.join(' ');
}
