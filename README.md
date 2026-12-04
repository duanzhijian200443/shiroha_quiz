# Shiroha Quiz

A local-first Flutter app for Windows and Android for the Chinese CS 408
postgraduate entrance exam (考研计算机 408). Import your own question banks,
practise new questions and review due items with spaced repetition.

> Shiroha Quiz 是 Windows 和 Android 上的本地优先 408 刷题应用。自备题库后即可练习和复习。
> 使用在线 AI 或 OCR 时，按配置将所选内容发送给服务商。仓库不附带真题、题库或第三方学习资料。

## Features

- **Local-first**: no account, no cloud sync, no third-party analytics or telemetry
  SDKs. Runtime data lives under the OS application-support directory
  (`<Application Support>/Shiroha/<profile>`).
- **Document import.** Select a target bank and a PDF or DOCX. Track the import
  under 今日 → 解析任务 and review the draft before saving questions. OCR is
  available for scanned pages. Eligible perfect imports can auto-save if you
  turn on that option.
- **Typed content model**: questions, options, answers and explanations are stored as
  structural `RichContent` (Markdown, LaTeX math, images, tables).
- **Practice and review.** 今日 offers 新题挑战 and 复习巩固 for the selected training
  content or category. You can also practise from a bank, 错题本 or an adopted
  study plan. Under 我的 → 设置与数据 → 练习设置 choose 即时答题 to confirm one
  answer at a time or 集中答题 to submit a round together. Reopening an
  unfinished round restores its saved mode and progress.
- **Optional AI, bring your own key**: OpenAI-compatible endpoints, DeepSeek,
  Zhipu/BigModel, SiliconFlow, Gemini-compatible endpoints, or a local Ollama
  endpoint. Keys are kept in the OS secure storage and never enter the database,
  logs, or exports. Question-import OCR and Practice photo answers are explicit
  user actions.
- **Assistant and external clients.** The built-in assistant uses Application
  tools. Local stdio MCP v0 offers six read-only tools. On Android 10+, use
  我的 → 外部 Agent 授权 to grant access and enable HTTPS on private Wi-Fi.
  Its Profile 3 offers 11 tools for scoped reads, generated-question proposals
  and proposal status. Generation requires a foreground window and a saved
  policy for local Review or direct saving. Opt-in background access is limited
  to question reads. Lock-screen continuation requires an already authenticated
  session. [Android setup and permissions](docs/product/agent-refactor/android-http-mcp-v1.md)
- **Windows full backups.** In 我的 → 备份与数据管理, choose 导出完整备份 to save a
  `.shiroha` file. Choose 恢复完整备份 to inspect and prepare it, then
  开始恢复完整备份 to replace the current app data, including study history,
  library files and conversations.
- **Android full backups.** On builds with directory export, generate a complete
  copy on the device, then choose a copy and a local destination. If delivery is
  unconfirmed, check that directory first. The complete copy stays on the device.
  Older filename-only pickers cannot export. Restore pickers that filter on
  `.shiroha` require Android to recognize that file type. [Backup and restore support for your version](docs/architecture/b0-shiroha-backup-restore.md)
- **Local question packages.** In 我的 → 备份与数据管理 → 导入结构化题目包, select
  a `.shiroha-content` file and an existing target bank. Accept or reject
  each question before saving.

## Requirements

- Flutter 3.41.9 stable matches the PR builds. Run `flutter doctor` to check
  the toolchain for your target.
- Windows desktop builds use Visual Studio 2022 with **Desktop development with
  C++**. The app uses the system `winsqlite3`.
- Android builds use the Android SDK and a full JDK 21. If Flutter selects a
  different JDK, set `flutter config --jdk-dir "<path-to-jdk-21>"` on your
  machine. To run the app, start an emulator or connect an Android device
  with USB debugging enabled.

## Getting started

From the repository root, resolve the locked packages and choose a target.

```sh
flutter pub get
```

**Windows**

```sh
flutter run -d windows
```

**Android**

List devices and use the ID of the Android target in the second command.

```sh
flutter devices
flutter run -d <android-device-id>
```

To compile without launching, run `flutter build windows --debug` on Windows or
`flutter build apk --debug` with the Android toolchain.

Focused checks used during development:

```bash
dart format --output=none --set-exit-if-changed <changed files>
flutter analyze <changed production files>
flutter test --concurrency=1 <focused tests>
```

Full repository verification (release-level, run from the repository root in
PowerShell):

```powershell
.\scripts\verify.ps1
```

## Repository layout

| Path | Contents |
|---|---|
| `lib/` | Flutter UI, Application layer, Domain layer, Data/infrastructure |
| `test/` | Regression, characterization and acceptance tests |
| `docs/` | Architecture contracts, ADRs and product specifications |
| `tool/` | Offline acceptance / OCR-smoke tooling |
| `windows/` | Windows desktop runner |
| `android/` | Android app and platform integration |
| `ARCHITECTURE.md` | Canonical dependency and boundary contract |

## Documents and third-party rights

This repository does **not** ship exam papers, question banks, OCR output or any
other third-party study material:

- `tool/import_cases/*.json` stores only a case id, expected question count and
  document-file metadata; you supply the actual document yourself.
- The sample documents under `tools/llm_parser/` are synthetic test inputs.

Software dependencies keep their own licenses — see
[THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md). In particular
`syncfusion_flutter_pdf` is **not** MIT-licensed and requires a Syncfusion
license (community or commercial) of your own.

## License

MIT — see [LICENSE](LICENSE). Copyright (c) 2026 段志剑 (duanzhijian200443).
