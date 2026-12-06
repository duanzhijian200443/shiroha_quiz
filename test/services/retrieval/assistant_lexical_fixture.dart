// Held-out judgments fixed separately from zh-mixed-v1 and the query builder.
// Answers must precede the named near distractor at K=3. Negative cases have
// explicit ceilings, including one plausible but unanswerable price question.
const heldOutDocuments = {
  'pump': '检修手动泵时，密封圈应涂薄层硅脂，再装回阀座。',
  'pump-catalog': '手动泵已经移到东侧器材柜，目录仅记录柜号。',
  'vane': '校准风向标时，先让指针朝向正北，再锁紧底座。',
  'vane-catalog': '风向标的运输箱印有指针图案，箱内仅有清单。',
  'rack': '钛泵支架仅作展品。',
  'card': '校温卡已经送入档案室。',
};

const heldOutAnswers = [
  (
    query: '手动泵的密封圈应该怎样保养？',
    file: 'pump',
    excerpt: '密封圈应涂薄层硅脂',
    distractor: 'pump-catalog',
  ),
  (
    query: '校准风向标时应该把指针朝向哪里？',
    file: 'vane',
    excerpt: '先让指针朝向正北',
    distractor: 'vane-catalog',
  ),
];

const heldOutUnanswerable = [
  (query: '海底电缆的折射率是多少？', allowedFiles: <String>[]),
  (query: '钛泵如何校温？', allowedFiles: <String>[]),
  (query: '资料中提过密封圈的售价吗？', allowedFiles: ['pump']),
];

// Independent bookbinding judgments. This corpus runs in its own database so
// neither the frozen corpus nor the earlier holdouts acquire new FTS rows.
const bindingDocuments = {
  'press': '# 装帧记录\n\n压合前把两张衬纸叠平，然后用木板均匀施压。\n\n成品出架后用棉布隔层。',
  'shelf': '# 品名索引\n\nRILL 是这册的代号，索引只列书架号。',
};

const bindingAnswer = '把两张衬纸叠平，然后用木板均匀施压';
const bindingDirectory = '索引只列书架号';
const bindingAnswers = [
  (id: 'binding-mixed', query: 'RILL 装帧时应该怎样叠放衬纸再施压？'),
  (id: 'binding-chinese', query: '代号，装帧时应该怎样叠放衬纸再施压？'),
];
const bindingControls = [
  (id: 'true-directory', query: 'RILL 索引列的是书架号吗？'),
  (id: 'exact-term', query: 'RILL'),
];
// Both queries have the same one allowed strict index hit. The second also
// shares a real subject AND material with the manual, which contains no price.
const bindingUnanswerable = [
  (id: 'binding-freight', query: 'RILL 每米棉布的运费是多少？'),
  (id: 'binding-price', query: 'RILL 装帧用的衬纸每张售价是多少？'),
];
