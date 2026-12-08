# R7D — V2-first QuestionList and RichContent Rendering

## Status

R7D 将第一个生产读取页面 `QuestionListScreen` 迁移为 V2-first 读取：

```text
QuestionListQueryPort.readQuestionListPage
→ Repository 逐行解码 PersistedQuestion union
→ QuestionListPage（QuestionPresentationRead）
→ PersistedQuestionViewAdapter（presentation projection）
→ PersistedQuestionCard
→ RichContentRenderer / StructuredContentRenderer
```

Typed 行的事实来源是 sidecar draft（stem/options/answer/explanation），
V1 compatibility row 只保留给旧消费者，不作为 typed 页面展示来源。

## 实现边界

- 页面通过 Application 的 `QuestionListQueryPort.readQuestionListPage` 读取。
  禁止 `getQuestionsByBank`、`searchQuestions`、`DatabaseHelper`、raw SQL
  或 UI 自行 join sidecar。
- 普通浏览首批至多读取并解码 50 道题，滚动或点击加载更多时读取后续页。首批在同一数据库快照内统计完整题数，`onLoadFinished` 成功仍报告题库总数。普通题库按创建时间倒序，全局错题本按最近失误时间倒序，同时间按存储 ID、行键倒序续读。续页沿用 SQLite 排序键的原值和类型，包括既有读取支持的历史非整型失误时间。展示时的整数投影独立于游标比较。
- 全局错题本的文本失误时间和文本 ID 按数据库编码保留原始字节，包括前导 BOM 和内嵌 NUL。上页末题被删除后，仍从游标保存的失误时间、存储 ID 和行键继续读取。
- 普通题库按 SQLite 的 `created_at DESC, COALESCE(id, '') DESC, rowid DESC` 全序分页。文本 ID 的游标保留数据库原始字节，兼容前导 BOM、空 ID 和历史 NULL 行。续页从上页末行的三个键值直接定位，即使该行已删除仍可继续。同一时刻、同一 ID 的大量行按 rowid 续读。每个索引范围最多取 50 个轻量键，选出当前页后才读取题目和 sidecar。
- 可写数据库通过原有校验后，为非空题库名安装非唯一查询索引，覆盖新库、现有 v40 和升级后的数据库。仅建索引遇到 SQLite 的 `BUSY`、`LOCKED` 或 `FULL`（含对应扩展码）时，本次打开沿用无索引查询，下次可写打开再尝试安装。原有校验失败及其余建索引错误继续向调用方传播。显式只读打开沿用现有索引执行同一排序。此索引可重建，B0 接受缺少它的旧包，沿用可写打开流程重建。SQLite `user_version`、业务数据和备份容器格式沿用原契约。
- 当前请求读到任一 corrupt / partial / unsafe sidecar 时，Repository 立即抛错，页面清除全部已展示题目并显示
  固定安全错误页（固定文案、重试按钮、`onLoadFinished(null)`），禁止
  legacy fallback，禁止展示异常正文、payload、storageId、sourceId、路径
  或 stack trace。
- typed 内容只走 `RichContentRenderer`（经 `RichContentFieldRenderer`
  桥接），legacy 内容继续走 `StructuredContentRenderer`；不复制 tokenizer、
  LaTeX renderer 或 RawFallback placeholder，typed TextNode 不再交给 legacy
  tokenizer 重解析。
- 搜索覆盖所选题库全部成员。输入停顿 400ms 后从首批开始按页扫描既有可见文本投影，以小写字面子串匹配。凑够一批结果后可继续加载，稀疏匹配一直扫描到库尾。换词、换库或刷新使旧请求失效；旧成功或失败均不能改变当前展示或回调。无需持久化搜索索引。
- 编辑或删除成功后按当前查询重新读取已展开的结果窗口。读取失败不会写回、修复或删除损坏的原始数据。按页校验仅适用于 QuestionList，练习、导入、备份恢复与其他全量读取消费者继续执行各自的完整性校验。
- typed 行禁止进入旧编辑器（`onPressed == null`，不创建
  `QuestionEditScreen`，不调用 `updateQuestion`）；legacy 行继续走旧编辑器，
  返回成功后重新读取 union 并重应用当前 query。
- 删除统一走 `QuestionRepository.deleteQuestion(storageId)`，typed 依赖
  v15 FK `ON DELETE CASCADE` 删除 sidecar；失败只显示固定文案。

## R7C 遗留前置项（R7C.1，必须在 R7E 前关闭）

R7D 只做读取与展示，禁止修改 writer。以下两项由独立 R7C.1 任务关闭：

1. **attempt-aware typed commit ownership**：`commitTyped` 必须核验
   TaskManager 中任务仍存在、状态为 pendingReview、attemptToken 与
   attemptNumber 匹配、route 为 typedV2、reason 为
   `typed_candidate_ready`，防止已删除任务、过期页面、被替换 attempt
   继续调用 V2 writer。
2. **durable / awaitable task completion**：`TaskManager.completeTask`
   必须等待持久化完成或提供可等待的完成协议，避免事务成功后任务状态
   持久化失败导致重启后重复提交。

## P3 显示层兼容

R7C 允许题型在 staging 中改变（如 singleChoice → fillBlank/shortAnswer）
并保留原 typed options。R7D 只做显示层兼容：只要
`draft.options.isNotEmpty` 就展示，不以 kind 隐藏。结构性题型转换的收紧
延期至 R7C.1 或 typed editor。

## 隐私与搜索边界

`searchText` 只包含可见内容：TextNode 文本、InlineMath/BlockMath latex、
option label、ChoiceAnswer label、ContentAnswer 文本/数学、解析文本/数学。
RawFallbackNode 不进入搜索文本（不输出 rawJson、payload、source/path/url），
legacy 搜索文本只含 content/options/answer/explanation。

## 非目标

PracticePage / WrongBookPage V2-first、typed editor、选项结构编辑、历史
backfill、数据库版本升级（保持 15）、MCP、P5/P6/P7 不在 R7D 范围。
