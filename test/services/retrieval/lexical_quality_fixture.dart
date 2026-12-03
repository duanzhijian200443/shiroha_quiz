// Synthetic documents and source-based relevance judgments for the benchmark.
// Change the corpus version if a document, query, or judgment changes.
const lexicalCorpusVersion = 'zh-mixed-v1';

final lexicalCorpus = <String, String>{
  'weather': '''# 露点观测

清晨叶片上的水珠来自水汽凝结。叶面温度降到露点时，水汽会凝成液滴。

通风百叶箱应远离热源，箱内探头用干布擦净。

# 降水量

雨量筒读数按毫米记录，小数保留一位。''',
  'cache': '''# 缓存替换

LRU 淘汰最久未访问的条目，再次读取条目会刷新顺序。

缓存容量为 256 项，超额写入会触发淘汰。

# 先进先出

FIFO 只按入队时间移除队首，读取不会改变顺序。''',
  'motion': '''# 匀速运动

匀速直线运动满足 s = v × t。速度为 12 m/s，经过 3 s 后位移为 36 m。

计时器每隔 3 s 闪一次灯，蓝色标记表示开始。''',
  'catalog': '''# 资料目录

露点观测栏目已经迁到第二页，附录只列目录。

仓库按先进先出轮换标签，货架旁的时钟每隔 36 s 报时。

LRU 是器材柜贴纸上的三个字母，贴纸不记录替换顺序。

蓝色信封装有 256 张空白卡片。

索引把 cache 作为计算机条目的分类名，目录只列页码。''',
  // One paragraph. The calibration sentence falls in the 200-scalar overlap
  // of two current windows. The buoy measurement appears only after it.
  'survey': '# 河岸巡查\n\n'
      '${'岸边每隔十步记录一次水位。' * 85}'
      '复核校准线时须对齐铜片缺口。'
      '${'测完后在格纸上描下岸线。' * 18}'
      '北岸浮标的钟差为七秒，校时须减去七秒。',
};

// A gold passage is a source file and an answer-bearing excerpt. It survives
// fresh artifact/chunk IDs and can be credited only once across overlapping
// windows. The heading lookup specifically asks for the section title.
class GoldPassage {
  const GoldPassage(this.fileId, this.excerpt, {this.heading = false});

  final String fileId;
  final String excerpt;
  final bool heading;
}

const _dew = GoldPassage('weather', '叶面温度降到露点时，水汽会凝成液滴');
const _dewTitle = GoldPassage('weather', '露点观测', heading: true);
const _shelter = GoldPassage('weather', '箱内探头用干布擦净');
const _rain = GoldPassage('weather', '雨量筒读数按毫米记录');
const _lru = GoldPassage('cache', '淘汰最久未访问的条目');
const _fifo = GoldPassage('cache', '只按入队时间移除队首，读取不会改变顺序');
const _motion = GoldPassage('motion', '匀速直线运动满足 s = v × t');
const _speed = GoldPassage('motion', '速度为 12 m/s，经过 3 s 后位移为 36 m');
const _calibration = GoldPassage('survey', '复核校准线时须对齐铜片缺口');
const _buoy = GoldPassage('survey', '北岸浮标的钟差为七秒');

class JudgedQuery {
  const JudgedQuery(this.id, this.text, this.gold);

  final String id;
  final String text;
  final List<GoldPassage> gold;
}

// Empty gold means the corpus contains no relevant passage, even when lexical
// distractors are returned. Invalid requests are outside these judgments.
final judgedQueries = [
  const JudgedQuery('zh-term', '水汽凝结', [_dew]),
  const JudgedQuery('natural-question', '为什么清晨的叶片上会有水珠？', [_dew]),
  const JudgedQuery('punctuated-question', '雨量筒，读数用什么单位？', [_rain]),
  const JudgedQuery('mixed-lru', 'LRU 淘汰', [_lru]),
  const JudgedQuery('heading', '露点观测', [_dewTitle]),
  const JudgedQuery('body', '通风百叶箱', [_shelter]),
  const JudgedQuery('heading-to-body', '露点观测，探头怎样清洁？', [_shelter]),
  const JudgedQuery('heading-to-cause', '露点观测，叶片上的水珠从哪里来？', [_dew]),
  const JudgedQuery('formula', 's = v × t', [_motion]),
  const JudgedQuery('number-unit', '12 m/s', [_speed]),
  const JudgedQuery('synonym', '最近最少使用', [_lru]),
  const JudgedQuery('mixed-paraphrase', 'cache 中按最近使用时间挑选淘汰项的方法是什么？', [_lru]),
  const JudgedQuery('mixed-fifo', 'FIFO 读取顺序', [_fifo]),
  const JudgedQuery('two-passages', '露点观测 雨量筒读数', [_dewTitle, _rain]),
  const JudgedQuery('overlap', '复核校准线', [_calibration]),
  const JudgedQuery('late-window', '北岸浮标', [_buoy]),
  const JudgedQuery('absent-topic', '火星冰川', []),
  const JudgedQuery('absent-palette', '256 色调色板', []),
  JudgedQuery('valid-200-scalars', 'z' * 200, const []),
  JudgedQuery('valid-32-tokens', List.filled(32, 'z').join(' '), const []),
];

final invalidQueries = {
  'blank': ' \t ',
  'punctuation': '？×……🧊',
  'over-200-scalars': 'z' * 201,
  'over-32-tokens': List.filled(33, 'z').join(' '),
};
