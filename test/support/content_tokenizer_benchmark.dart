// Run with: dart run test/support/content_tokenizer_benchmark.dart
// Synthetic, local diagnostic timings only; no wall-clock CI pass threshold.
import 'dart:convert';
import 'dart:io';

import 'package:shiroha_quiz/utils/content_tokenizer.dart';

import 'content_tokenizer_baseline.dart';

void main() {
  stdout.writeln(
      'Dart ${Platform.version.split(' ').first}; ${Platform.operatingSystem}; '
      '7 alternating samples after 3 warmups; median microseconds per call');
  stdout.writeln('case,units,code_units,before_us,after_us,speedup');
  for (final size in [4000, 8000, 16000]) {
    for (final kind in [
      'slashes',
      'missing_alt',
      'missing_url',
      'invalid_uri'
    ]) {
      final input = switch (kind) {
        'slashes' => '${r'\' * size}' r'$x$ tail',
        'missing_alt' => '![' * size,
        'missing_url' => '${'![a](' * size}tail',
        _ => '${'![' * size}](relative)',
      };
      Object before() => kind == 'slashes'
          ? BaselineContentTokenizer.tokenizeMathSpans(input)
          : BaselineContentTokenizer.tokenize(input);
      Object after() => kind == 'slashes'
          ? ContentTokenizer.tokenizeMathSpans(input)
          : ContentTokenizer.tokenize(input);
      final equivalent = kind == 'slashes'
          ? jsonEncode(spanSnapshot(
                  BaselineContentTokenizer.tokenizeMathSpans(input))) ==
              jsonEncode(
                  spanSnapshot(ContentTokenizer.tokenizeMathSpans(input)))
          : jsonEncode(
                  tokenSnapshot(BaselineContentTokenizer.tokenize(input))) ==
              jsonEncode(tokenSnapshot(ContentTokenizer.tokenize(input)));
      if (!equivalent) throw StateError('Output mismatch: $kind/$size');
      for (var i = 0; i < 3; i++) {
        before();
        after();
      }
      final oldTimes = <int>[];
      final newTimes = <int>[];
      for (var i = 0; i < 7; i++) {
        if (i.isEven) {
          oldTimes.add(measure(before));
          newTimes.add(measure(after));
        } else {
          newTimes.add(measure(after));
          oldTimes.add(measure(before));
        }
      }
      oldTimes.sort();
      newTimes.sort();
      final oldMedian = oldTimes[3];
      final newMedian = newTimes[3];
      stdout.writeln('$kind,$size,${input.length},$oldMedian,$newMedian,'
          '${(oldMedian / newMedian).toStringAsFixed(2)}');
    }
  }
}

int measure(Object Function() action) {
  final watch = Stopwatch()..start();
  final result = action();
  watch.stop();
  if ((result as List).isEmpty) throw StateError('Missing synthetic output');
  return watch.elapsedMicroseconds;
}
