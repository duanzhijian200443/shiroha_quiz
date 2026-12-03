import 'package:flutter_test/flutter_test.dart';
import 'package:shiroha_quiz/services/import_pipeline/answer_block_matcher.dart';
import 'package:shiroha_quiz/services/import_pipeline/text_question_region.dart';
import 'package:shiroha_quiz/services/import_pipeline/text_question_regionizer.dart';

void main() {
  group('AnswerBlockMatcher Tests', () {
    test('混合区按同题标记拆字段，保留无标记行的完整说明', () {
      const body = '1. 甲题？\n2. 乙题？\n4. 丁题？\n5. 戊题？';
      for (final heading in ['答案与解析', '答案及解析']) {
        final explanations = <int, String>{};
        final result = const AnswerBlockMatcher().splitAnswerBlock(
          '$body\n$heading\n'
          '4. B\n'
          '1. 答案：42 解析：求和所得。\n'
          '5. 由题意可知质量为2。\n'
          '2. B 解析：逐项核对。',
          explanations: explanations,
        );
        expect(result.questionBodyText, body);
        expect(result.answers, {1: '42', 2: 'B'});
        expect(explanations, {
          1: '求和所得。',
          2: '逐项核对。',
          4: 'B',
          5: '由题意可知质量为2。',
        });
      }
    });

    test('纯解析中的行首答案标签与孤立题号均不能提供标准答案', () {
      const body = '1. 第一问？\n3. 第三问？';
      final explanations = <int, String>{};
      final result = const AnswerBlockMatcher().splitAnswerBlock(
        '$body\n解析\n3. 答案：B\n1. 2.5\n8. 答案：C',
        explanations: explanations,
      );
      expect(result.questionBodyText, body);
      expect(result.answers, isEmpty);
      expect(explanations, {1: '2.5', 3: '答案：B'});
    });

    test('追加辨析或无号选项保留已确认的答案和正文切点', () {
      const matcher = AnswerBlockMatcher();
      for (final body in ['题干', '1. 甲题。\n2. 乙题。\n4. 丁题。']) {
        for (final header in ['参考答案', '答案及解析', '解析']) {
          for (final leading in ['', 'B\n']) {
            for (final notes in [
              '',
              '\n解析\n1. 本题逐项辨析如下。\nA. 错。\nB. 对。',
              '\n分析：逐项说明。\n1. 本题如下。\n（Ａ）甲。\n（Ｂ）乙。',
              '\n解析\n1. A 解析：示例点评。\n2. B\n非题号说明',
            ]) {
              final raw = '$body\n$header\n${leading}1. B\n2. A$notes';
              final split = matcher.splitAnswerBlock(raw);
              expect(split.questionBodyText, body);
              expect(split.answers, header == '参考答案' ? {1: 'B', 2: 'A'} : {});
            }
          }
        }
      }
    });

    test('有归属的局部答案独立于真正新题要求推迟的切点', () {
      const matcher = AnswerBlockMatcher();
      const body = '1. 甲题。\nA. 甲\nB. 乙\n答案\nB\n1. B\n'
          '3. 新题。\nA. 丙\nB. 丁';
      final explanations = <int, String>{};
      final terminal = matcher.splitAnswerBlock('$body\n解析\n3. A',
          explanations: explanations);
      expect(terminal.questionBodyText, body);
      expect(terminal.answers, {1: 'B'});
      expect(explanations[3], 'A');
      final key = matcher.splitAnswerBlock('$body\n参考答案\n3. A');
      expect(key.questionBodyText, body);
      expect(key.answers, {1: 'B', 3: 'A'});
      final noTail = matcher.splitAnswerBlock(body);
      expect(noTail.questionBodyText, body);
      expect(noTail.answers, {1: 'B'});
    });

    test('全主观空格键允许任意一项有行内解析，跳号仍按原题号对应', () {
      const matcher = AnswerBlockMatcher();
      for (final numbers in [
        [1, 2, 3],
        [1, 3, 7]
      ]) {
        final body = numbers.map((n) => '$n. 颜色。').join('\n');
        final expected = Map.fromIterables(numbers, ['红色', '蓝色', '白色']);
        for (final annotated in numbers) {
          final lines = expected.entries.map((e) =>
              '${e.key} ${e.value}${e.key == annotated ? ' 解析：样品性质。' : ''}');
          final result =
              matcher.splitAnswerBlock('$body\n参考答案\n${lines.join('\n')}');
          expect(result.answers, expected);
          expect(result.questionBodyText, body);
        }
      }
      const derivation = '1. 甲。\n2. 乙。\n3. 丙。\n参考答案\n'
          '1 红色 解析：样品性质。\n2 x = 8\n3 白色';
      expect(matcher.splitAnswerBlock(derivation).answers, {1: '红色', 3: '白色'});
      final appended = matcher.splitAnswerBlock('题干\n答案\n1 红色\n2 蓝色\n解析\n3. A');
      expect(appended.answers, {1: '红色', 2: '蓝色'});
    });

    test('每个标题只用本段证据，题内答案和选项行保留在题干中', () {
      const body = '1. 第一题。\nA. 甲\nB. 乙\n答案\nA\n'
          '2. 第二题？\n（Ａ）丙\n（Ｂ）丁';
      const matcher = AnswerBlockMatcher();
      for (final heading in ['解析', '参考答案', '答案及解析']) {
        final split = matcher.splitAnswerBlock('$body\n$heading\n1A\n2B');
        expect(split.questionBodyText, body);
        if (heading == '参考答案') {
          expect(split.answers, {1: 'A', 2: 'B'});
        } else {
          expect(split.answers, {1: 'A'});
        }
      }
      final inlineOnly = matcher.splitAnswerBlock(body);
      expect(inlineOnly.questionBodyText, body);
      expect(inlineOnly.answers, {1: 'A'});
    });

    test('纯主观旧格式与混合键采用各自的编号边界', () {
      const matcher = AnswerBlockMatcher();
      const quantity = '2.2.5厘米 解析：折半。';
      final pure = matcher.splitAnswerBlock('题干\n参考答案\n1 蓝色\n$quantity');
      expect(pure.answers, {1: '蓝色', 2: '2.5厘米'});
      final mixed = matcher.splitAnswerBlock('题干\n参考答案\n1 蓝色\n$quantity\n3B');
      expect(mixed.answers, {2: '2.5厘米', 3: 'B'});
      final derivation =
          matcher.splitAnswerBlock('题干\n参考答案\n3. x = 4 解析：折半。\n1 蓝色\n2.5厘米');
      expect(derivation.answers, {3: 'x = 4'});
    });

    test('紧凑答案支持单位、普通说明和标点，保留数学表达式的归属', () {
      const matcher = AnswerBlockMatcher();
      for (final entry in ['1.2.5厘米', '1.2.5 kg', '1.5米', '1. 2.5 m²']) {
        final split = matcher.splitAnswerBlock('题干\n答案\n$entry');
        expect(split.answers[1], entry.substring(2).trim());
      }
      for (final entry in [
        '1B 根据图示可得。',
        '1B 图中成立',
        '1B 由题意可知。',
        '1B Ordinary prose.',
        '1B，任意说明。'
      ]) {
        final split =
            matcher.splitAnswerBlock('题干\n答案\n$entry\n3. x = 4 解析：说明。\n2A = 8');
        expect(split.answers, {1: 'B', 3: 'x = 4'});
      }
    });

    test('主观项要求明确题号，系数、小数和推导续行不产生跨题答案', () {
      const matcher = AnswerBlockMatcher();
      for (final line in [
        '2x = 8',
        '2 x = 8',
        '2(x + 1) = 8',
        '2.5x = 8',
        '2．5',
        '2:3 = 4:6',
        '2 : 3 = 4 : 6',
        '2 ： x ＝ 4 ： y',
        '2 × 4 = 8',
        '2A = 8',
        '2A x = 8',
        '2A .5 = 8',
        '2 + 6 = 8',
        r'2\sqrt{x} = 8',
        '2 因为某条件成立',
        '2. 答案：',
      ]) {
        final result = matcher.splitAnswerBlock(
          '题干\n参考答案\n1A\n3. x = 4 解析：化简如下。\n$line',
        );
        expect(result.answers, {1: 'A', 3: 'x = 4'}, reason: line);
      }
    });

    test('空的答案标题不截走后续独立解析区前的正文', () {
      const questionText = '题目一\n答案\n待填写的正文';
      final result = const AnswerBlockMatcher()
          .splitAnswerBlock('$questionText\n解析\n1. A');
      expect(result.questionBodyText, questionText);
      expect(result.answers, isEmpty);
    });

    test('独立解析段保留上题归属，明确的新答案行结束续行', () {
      const matcher = AnswerBlockMatcher();
      for (final note in ['解析', '分析：如下。']) {
        final lines = [
          '题干',
          '参考答案',
          '1B，另有普通说明。',
          '3. x = 4',
          note,
          '2 : 3 = 4 : 6',
          '2.5',
          '2A = 8',
          if (note == '解析') '参考答案',
          '4.2.5 解析：计算。',
          '第5题：2 : 3 = 4 : 6',
          '6:3',
        ];
        final result = matcher.splitAnswerBlock(lines.join('\n'));
        expect(result.questionBodyText, '题干');
        expect(result.answers,
            {1: 'B', 3: 'x = 4', 4: '2.5', 5: '2 : 3 = 4 : 6', 6: '3'});
        if (note == '解析') {
          lines.removeAt(lines.lastIndexOf('参考答案'));
          final explanationOnly = matcher.splitAnswerBlock(lines.join('\n'));
          expect(explanationOnly.answers, {1: 'B', 3: 'x = 4'});
        }
      }
    });

    test('独立答案行保留数字、明确的小数和紧凑客观项的说明', () {
      final result = const AnswerBlockMatcher().splitAnswerBlock([
        '题干',
        '参考答案',
        '1:3',
        '2.2.5 解析：五除以二。',
        '第3题：2.5',
        '4C；任意短评。',
        '5D，理由：由图可得。',
        '6ＡＤ。另见附图。',
      ].join('\n'));
      expect(result.answers,
          {1: '3', 2: '2.5', 3: '2.5', 4: 'C', 5: 'D', 6: 'ＡＤ'});
    });

    test('明确编号支持数学短答案，紧凑客观答案继续优先', () {
      final result = const AnswerBlockMatcher().splitAnswerBlock('''
题干
参考答案
1A
2√
3 ＡＤ 解析：保留客观答案。
第4题：2x = 8
5、2.5
6．pH
7. 42
8: x + 2
9答案：3x
10正确答案：2
11B，因为符合条件。
12:3
第13题：2:3 = 4:6
2. 冲突短文本
''');
      expect(result.answers, {
        1: 'A',
        2: '√',
        3: 'ＡＤ',
        4: '2x = 8',
        5: '2.5',
        6: 'pH',
        7: '42',
        8: 'x + 2',
        9: '3x',
        10: '2',
        11: 'B',
        12: '3',
        13: '2:3 = 4:6',
      });
    });

    test('混合答案逐行提取，保留主观项的原始大小写', () {
      for (final lineEnding in ['\n', '\r\n', '\r']) {
        final text =
            ['示例题干', '参考答案', '1. A', '2. pH 分析：示例解析。'].join(lineEnding);
        final result = const AnswerBlockMatcher().splitAnswerBlock(text);
        expect(result.answers, {1: 'A', 2: 'pH'});
        expect(result.questionBodyText, '示例题干');
      }
    });

    test('尾部标准答案区被正确识别提取', () {
      const rawText = '''
1. 第一题题目
2. 第二题题目

参考答案
1. A
2. B
''';
      final matcher = const AnswerBlockMatcher();
      final result = matcher.splitAnswerBlock(rawText);

      expect(result.answers.length, 2);
      expect(result.answers[1], 'A');
      expect(result.answers[2], 'B');
      expect(result.questionBodyText.contains('1. 第一题题目'), isTrue);
      expect(result.questionBodyText.contains('参考答案'), isFalse);
    });

    test('答案区在中间时，只要符合连续序列也能识别', () {
      const rawText = '''
前面的内容
参考答案
1. A
2. B
3. C
后面的无关内容
''';
      final matcher = const AnswerBlockMatcher();
      final result = matcher.splitAnswerBlock(rawText);

      expect(result.answers.length, 3);
      expect(result.answers[1], 'A');
      expect(result.answers[3], 'C');
      expect(result.questionBodyText.contains('前面的内容'), isTrue);
    });

    test('答案区内容 1.A / 2.B 被从原文本分离，不会被后续当成新题', () {
      const rawText = '''
第 1 题 测试
第 2 题 测试2
答案与解析
1. 答案：A
2. B 解析：第二个选项成立。
''';
      final matcher = const AnswerBlockMatcher();
      final split = matcher.splitAnswerBlock(rawText);
      final regionizer = const TextQuestionRegionizer();
      final regions =
          regionizer.split(split.questionBodyText, split.answers).regions;

      expect(regions.length, 2);
      expect(regions[0].number, 1);
      expect(regions[1].number, 2);
      // 答案已回填
      expect(regions[0].answerText, 'A');
      expect(regions[1].answerText, 'B');
    });
  });

  group('TextQuestionRegionizer Tests', () {
    test('内嵌编号 "1. TCP 是什么" 不应截断原有题干', () {
      const rawText = '''
1. 以下哪个关于网络协议的说法是正确的？
1. TCP 是什么？这是个内嵌的举例。
2. UDP 是什么？这也是个内嵌举例。
A. 选项A
B. 选项B
2. 下一题
''';
      final regionizer = const TextQuestionRegionizer();
      final regions = regionizer.split(rawText, {}).regions;

      // 第2个 "1. TCP..." 因为不满足单调性，会被当成正文或被 filter 过滤（或者因为其前面没有 A 选项之类的而融合）
      // 由于现有单调性过滤，如果 1 后面跟 1，会保留，但如果是伪题号可能抛弃。
      // 在本框架中，如果 "1. TCP..." 紧跟在 1. 之后，可能会判定为 number=1，但随后题号去重会保留最长文本。
      // 因此期望的题数是 2，或者是 1. 包含了这些正文。

      // 我们测试最终结果的题目数量。
      // 在当前去重逻辑中，同一个 number 出现多次，保留内容最长的。
      expect(regions.length, 2);
      expect(regions.any((r) => r.number == 1), isTrue);
      expect(regions.any((r) => r.number == 2), isTrue);
    });

    test('重复题号保留最长 region', () {
      const rawText = '''
1. 简短题干
1. 较长的题干，包含了更多的信息以及后续的选项内容。
2. 正常题干
''';
      final regionizer = const TextQuestionRegionizer();
      final regions = regionizer.split(rawText, {}).regions;

      expect(regions.length, 2);
      final q1 = regions.firstWhere((r) => r.number == 1);
      expect(q1.rawText.contains('较长的题干'), isTrue);
    });

    test('非选择题（没有 A/B 选项）不应自动进入 repairable', () {
      const rawText = '''
1. 证明题：请证明勾股定理。
2. 填空题：天空是___色的。
''';
      final regionizer = const TextQuestionRegionizer();
      final regions = regionizer.split(rawText, {}).regions;

      expect(regions.length, 2);
      expect(regions[0].kind, TextQuestionKind.subjective);
      expect(regions[0].health, RegionHealth.clean); // 主观题没有AB不修

      expect(regions[1].kind, TextQuestionKind.fillBlank);
      expect(regions[1].health, RegionHealth.clean); // 填空题也没有AB不修
    });

    test('选择题缺少 A/B/C/D 则进入 repairable', () {
      const rawText = '''
1. 以下说法正确的是：
选项内容不规范。
2. 这是一道单选题
A. 对
'''; // 第 2 题只有 A，没有 B
      final regionizer = const TextQuestionRegionizer();
      final regions = regionizer.split(rawText, {}).regions;

      expect(regions.length, 2);
      // 第1题由于没探测到A/B，且没有填空判断符，可能会被当成 subjective。
      // 如果被当成 subjective，它是 clean 的。
      // 第2题有 A 选项，会被判定为 choice。但缺少 B，所以会报错 repairable。
      expect(regions[1].kind, TextQuestionKind.choice);
      expect(regions[1].health, RegionHealth.repairable);
      expect(regions[1].diagnostics.contains('缺少 B 选项'), isTrue);
    });

    test('保留换行符', () {
      const rawText = '''
1. 第一题
这是第二行内容
这是第三行内容
''';
      final regionizer = const TextQuestionRegionizer();
      final regions = regionizer.split(rawText, {}).regions;

      expect(regions[0].rawText.contains('\n这是第二行内容'), isTrue);
      expect(regions[0].rawText.contains('\n这是第三行内容'), isTrue);
    });
  });
}
