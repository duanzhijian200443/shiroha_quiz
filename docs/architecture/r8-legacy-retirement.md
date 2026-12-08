# R8 Legacy Surface Retirement

## Status

COMPLETE（R8D/R8A/R8B/R8C 已落地；final acceptance 由
`test/r8_legacy_retirement_acceptance_test.dart` 永久证明）

Database version: 15（不变）

## 1. Purpose

R8 的目标是让 QuestionList / Practice / WrongBook 三个消费者共享同一条
typed-authority 读取不变式：**typed 行的事实来源永远是 sidecar draft**，V1
compatibility row 只服务 legacy 行与旧消费者，绝不作为 typed 页面显示来源；
UI 不得直连 SQLite 或自行 join sidecar。

本文件描述退役完成后的当前契约：已退役的旧 raw-map 消费面、保留的兼容
表面、三个消费者共同的 typed 读取入口，以及明确延后的工作。

## 2. Retired

以下生产路径已删除，无剩余消费者：

- `QuestionRepository.getQuestionsByBank` / `searchQuestions`；
- `ReviewRepository.getStudySessionQuestions` /
  `getDetailedWrongQuestions`，及
  `ReviewEngineService.getWrongBookEntries` /
  `getDetailedWrongQuestions` 转发；
- `ReviewRepository.deleteQuestionAndRelatedData` /
  `deleteQuestionBank`，及 `ReviewEngineService` 对应转发（删除统一走
  `QuestionRepository.deleteQuestion` / `deleteQuestionBank`）；
- `lib/core/quiz_session_controller.dart`（无 UI 消费者）；
- `PracticePage` / `WrongBookPage` 的 raw-map 读取路径，以及这两个页面中
  对 typed 行 V1 投影的重解析与占位化行为。

## 3. Retained Compatibility

以下表面继续保留，legacy 行行为不变（retirement ≠ unsupported）：

- **legacy writer**：`saveQuestionsToBank` / `saveQuestionDraftsToBank` /
  `updateQuestion`（legacy 分支）/ `savePreviewQuestion`（legacy 分支）继续
  服务 legacy 行；`QuestionEditScreen` 旧编辑器只对 legacy 行开放；
- **historical legacy renderer**：历史 legacy 行继续按 V1 内容渲染
  （`StructuredContentRenderer` / `buildLatexWidget` 路径），
  `LegacyPersistedQuestion.question` 与
  `PersistedQuestionView.legacyEditPayload` 保持不变；
- **V1 compatibility rows**：typed 行仍保留 V1 兼容父行，仅服务旧消费者与
  旧编辑器，绝不作为 typed 页面显示来源；typed 显式空不回退 V1 decoy 或
  占位符；
- **migration / schema**：v15 schema（`question_v2_payloads` sidecar、
  `ON DELETE CASCADE`）保持不变，不新增表、列、迁移或依赖；
- **DatabaseHelper 底层旧读取**：`getQuestionsByBank` / `searchQuestions`
  作为底层数据库方法保留给未迁移的旧调用方；三个消费者不再使用；
- **统一删除入口**：`QuestionRepository.deleteQuestion(storageId)` /
  `deleteQuestionBank`，typed 行依赖 v15 FK 级联清理 sidecar 与
  review_states。

## 4. Typed production authority

三个消费者共享 `PersistedQuestion` union 解码规则。QuestionList 与 WrongBook
通过 Application 查询端口获取展示投影。

- QuestionList：`QuestionListScreen` →
  `QuestionListQueryPort.readQuestionListPage`（R7D 定义按页校验与全库搜索）；
- Practice：`PracticePage` → `ReviewEngineService.initStudySession` →
  `ReviewRepository.getPersistedStudySessionQuestions`（新题/到期选择、
  type 过滤、limit、`state DESC, next_review_time ASC` 顺序、全局错题本
  分支均在 SQL 层完成，仅增加 sidecar LEFT JOIN 并逐行 union 解码）；
- WrongBook：「我的 → 错题记录」经 `WrongBookPage` 调用
  `QuestionListQueryPort.listQuestionsForBank('🔥 全局错题本')`，全量读取所有
  题库中有错误 AnswerAttempt 或 `review_states.lapses > 0` 的题目。SQL 按
  `COALESCE(last_lapse_time, 0) DESC, id DESC` 排序。页面通过
  `PersistedQuestionViewAdapter.fromApplication` 投影并保留查询顺序。

不变式：

- typed 行内容权威 = `question_v2_payloads` sidecar（`QuestionDraftV2`
  draft）；corrupt/partial/unsafe sidecar 使整批读取安全失败，绝无 legacy
  fallback；
- typed 显式空保持显式空，不回退 V1 decoy、占位符（如「无题干」）或 legacy
  placeholder；
- 复习指标（lapses/difficulty/stability/lastLapseTime）来自
  `review_states` 已有列。只有错误作答而没有 ReviewState 的题目仍展示，
  隐去指标块。有 ReviewState 且 lapses 为零时显示实际的零；
- 页面只经投影（`PracticeQuestionView` / `PersistedQuestionView`）消费
  union 行，不直连 SQLite、不自 join sidecar。

## 5. Mutation safety

- `updateQuestion` / `savePreviewQuestion` 对 typed storageId 的 legacy
  content mutation 被拦截（`QuestionV2LegacyMutationBlockedException`），
  sidecar 与 V1 兼容投影不变；legacy 行 mutation 继续按既有行为工作；
- 删除统一走 `QuestionRepository.deleteQuestion(storageId)`，依赖 v15 FK
  `ON DELETE CASCADE` 清理 sidecar 与 review_states；清除错题（只改
  review_states）保持不变；
- 错题入口传入正式组合的查询与修改依赖。legacy 编辑和删除使用
  `QuestionMutationCommand`，typed 行的「修正答案」使用 `TypedAnswerCommand`；
  typed 行禁止进入旧编辑器。含图题的答案写入沿用原映射器的托管资源校验。
  成功修改或删除后重新读取整份错题本，读取失败时显示安全错误页并允许重试。
- 题目列表与错题记录共用「修正答案」页。系统和顶部返回都按打开时的文本或
  选项 ID 集合判断改动。未改或已改回时直接退出。有改动时可继续编辑或放弃，
  取消弹窗保留输入，放弃编辑不写入。保存期间页面保留到写入结束，失败后
  保留输入供重试，成功返回 `true` 让原入口刷新。

## 6. Deferred

以下内容明确延后，不属于 R8 关闭范围：

- typed 编辑器、选项结构编辑；
- 历史 rejected audit、V1 backfill；
- 删除 legacy writer 或 V1 compatibility row；
- 数据库版本升级（保持 15）、MCP；
- P5/P6/P7、多文件 typed merge、AI repair typed reconciliation；
- RichContent asset/table 扩展。

## 7. Final retirement criteria

全部满足，R8 关闭：

1. QuestionList / Practice / WrongBook 均经 `PersistedQuestion` union 读取；
   三个消费面无 raw map 返回、无 UI 直连 SQLite/join sidecar（由
   `test/r8_legacy_retirement_acceptance_test.dart` 的计数/边界场景永久
   证明）；
2. typed 行三处展示均以 sidecar 为权威，显式空不回退 V1 decoy/占位符；
3. WrongBook 展示指标来自 `review_states` 已有列，缺少状态保留为空；
4. 旧 raw-map 消费面已删除，legacy 行行为不变（历史 legacy 行在三个
   消费者中仍可用）；
5. DB 版本保持 15，无 schema/migration/依赖变更。
