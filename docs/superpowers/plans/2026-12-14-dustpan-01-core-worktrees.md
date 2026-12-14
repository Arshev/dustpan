# dustpan, план 1: ядро, окно и раздел Worktree — план реализации

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Рабочее приложение dustpan, которое находит git worktree, показывает анализ по каждому, заранее отмечает безопасные и удаляет выбранные без потери коммитов и несохранённой работы.

**Architecture:** Пакет SwiftPM без Xcode-проекта. Библиотека `DustpanCore` — вся логика (запуск процессов, git, правила, размеры, удаление), покрыта `swift test`. Исполняемая цель `Dustpan` — SwiftUI-интерфейс и String Catalog. Скрипт `scripts/bundle-app.sh` собирает `build/dustpan.app` с `Info.plist`. Проверено спайком 2026-12-14: SwiftPM компилирует `.xcstrings` с русскими формами множественного числа, а язык выбирается правильно, только когда бинарник запущен внутри `.app` с `CFBundleLocalizations`.

**Tech Stack:** Swift 6.4 (Xcode 27.2), SwiftUI, Swift Testing (`import Testing`), SwiftPM, GitHub Actions (macOS runner). Сторонних зависимостей нет.

**Spec:** `docs/superpowers/specs/2026-12-14-dustpan-design.md`

### Место плана в дорожной карте

Дизайн разбит на независимые планы, каждый даёт рабочее приложение:
1. **Этот план** — ядро, окно, раздел Worktree, локализация, CI.
2. Базы Postgres (связь с деревьями, сироты, `DROP` и `pg_dump`).
3. Мусор, кэши разработчика, мусор в живых проектах.
4. Удаление приложений с хвостами в `~/Library`.
5. Честная цифра места: собственный размер клонов APFS, удаление из Корзины только своих файлов, снимки Time Machine.
6. Выпуск: иконка, подпись Developer ID, нотаризация, GitHub Releases.

## Global Constraints

- Минимальная macOS — 14 Sonoma (`platforms: [.macOS(.v14)]`), режим языка Swift 6, строгая проверка параллелизма.
- Сторонних зависимостей нет.
- Внешние программы запускаются только через `Process` с массивом аргументов, без шелла. Пустой аргумент — ошибка.
- Пути перед удалением приводятся к абсолютному `realpath`. Удаляется только сам выбранный объект.
- Файлы и папки удаляются только в Корзину. В тестах Корзина подменяется: настоящую Корзину тесты не трогают.
- dustpan не делает `git fetch`. Сеть трогает только `gh` для статуса PR, и только при включённой настройке `checkPullRequests` (по умолчанию включена).
- Порог «простаивает» — 14 дней по умолчанию (`staleAfterDays = 14`).
- Все строки интерфейса — в `Sources/Dustpan/Resources/Localizable.xcstrings`, языки `en` (исходный) и `ru`. Все `Text`/`String(localized:)` в цели `Dustpan` — с `bundle: .module`.
- Лицензия MIT. В примерах и тестах — только синтетические имена (`feature-x`, `ft-101`), никаких реальных проектов.
- Bundle ID — `io.github.arshev.dustpan`, версия `0.1.0`.

## Review Focus

1. **Пути с пробелами и кириллицей** (`~/dev/Админка шаблон`) — список деревьев, статус и удаление работают; поэтому вывод git читается с `-z`. Тест — в задаче 2.
2. **Нет git или `gh` не авторизован** — раздел показывает, чего не хватает, приложение не падает и не теряет остальные результаты. Тесты — в задачах 7 и 9.
3. **Дерево зарегистрировано, но каталог удалён вручную** (`prunable`) — показывается как «каталога нет», предлагается только `git worktree prune`, без попытки отправить в Корзину. Тесты — в задачах 4 и 8.
4. **Заблокированное дерево** (`git worktree lock`) — не отмечается и не удаляется. Тест — в задаче 4.
5. **Ветка со слешем** (`feature/x`) — статус PR находится по `headRefName`, при удалении влитой ветки удаляется именно она. Тесты — в задачах 7 и 8.

---

## Файлы

```
Package.swift
.gitignore                                  (+ .build/, build/)
.github/workflows/ci.yml
scripts/bundle-app.sh
scripts/check-localization.sh
Sources/DustpanCore/
  Process/ProcessRunner.swift               запуск процессов, ProcessResult, ProcessError
  Process/ToolLocator.swift                 поиск git, gh, lsof
  Git/WorktreePorcelain.swift               GitWorktreeEntry + разбор `worktree list --porcelain -z`
  Git/GitClient.swift                       обёртка над git: деревья, базовая ветка, факты
  Git/WorktreeFacts.swift                   WorktreeFacts, CommitSummary
  Worktree/WorktreeRules.swift              PRState, WorktreeBadge, WorktreeVerdict, WorktreePolicy, evaluate
  Worktree/RepoScanner.swift                поиск репозиториев и деревьев, неизвестных git
  Worktree/WorktreeScanService.swift        WorktreeItem, сборка результатов сканирования
  Worktree/WorktreeRemover.swift            удаление дерева, Trashing
  Worktree/CleanupExecutor.swift            удаление выбранного, итоги
  GitHub/GitHubPRClient.swift               статусы PR через gh
  Disk/SizeCalculator.swift                 занятое место без симлинков и с учётом жёстких ссылок
  Disk/UsageProbe.swift                     процессы с рабочей папкой внутри
  Disk/FreeSpace.swift                      свободное место через statfs
Sources/Dustpan/
  DustpanApp.swift                          @main
  AppModel.swift                            @Observable состояние окна
  Views/HeaderView.swift
  Views/WorktreeCardView.swift
  Views/WorktreeRowView.swift
  Views/ConfirmUnsavedSheet.swift
  Views/CleanBarView.swift
  Resources/Localizable.xcstrings
Tests/DustpanCoreTests/
  Support/GitFixture.swift                  временные репозитории для тестов
  Support/TestTrash.swift                   подмена Корзины
  ProcessRunnerTests.swift  ToolLocatorTests.swift  WorktreePorcelainTests.swift
  GitClientTests.swift  WorktreeFactsTests.swift  WorktreeRulesTests.swift
  RepoScannerTests.swift  SizeCalculatorTests.swift  UsageProbeTests.swift
  GitHubPRClientTests.swift  WorktreeRemoverTests.swift  WorktreeScanServiceTests.swift
  CleanupExecutorTests.swift  LocalizationCatalogTests.swift
```

---

### Task 1: Пакет, запуск процессов, поиск программ, CI

**Files:**
- Create: `Package.swift`, `Sources/DustpanCore/Process/ProcessRunner.swift`, `Sources/DustpanCore/Process/ToolLocator.swift`, `Sources/Dustpan/DustpanApp.swift` (временная заглушка: окно с `Text("dustpan")`), `.github/workflows/ci.yml`
- Modify: `.gitignore`
- Test: `Tests/DustpanCoreTests/ProcessRunnerTests.swift`, `Tests/DustpanCoreTests/ToolLocatorTests.swift`

**Interfaces:**
- Produces:
  ```swift
  public struct ProcessResult: Sendable { public let status: Int32; public let stdout: Data; public let stderr: Data
    public var stdoutString: String { get } }
  public enum ProcessError: Error, Equatable { case emptyArgument(index: Int); case toolNotFound(String); case nonZeroExit(status: Int32, stderr: String) }
  public protocol CommandRunning: Sendable {
    func run(_ tool: URL, _ args: [String], cwd: URL?, env: [String: String]) async throws -> ProcessResult }
  extension CommandRunning {
    func run(_ tool: URL, _ args: [String], cwd: URL? = nil) async throws -> ProcessResult      // env = [:]
    func runChecked(_ tool: URL, _ args: [String], cwd: URL? = nil, env: [String: String] = [:]) async throws -> ProcessResult // бросает nonZeroExit
  }
  public struct ProcessRunner: CommandRunning { public init() }
  public struct ToolLocator: Sendable {
    public static let defaultSearchPaths: [URL]   // /opt/homebrew/bin, /usr/local/bin, /usr/bin, /bin
    public init(searchPaths: [URL] = ToolLocator.defaultSearchPaths)
    public func find(_ name: String) -> URL? }
  ```
- `env` дополняет окружение текущего процесса, не заменяет его. `run` не бросает на ненулевом коде — бросает `runChecked`.

- [ ] **Step 1: `Package.swift`** — `swift-tools-version: 6.0`, `name: "dustpan"`, `defaultLocalization: "en"`, `platforms: [.macOS(.v14)]`; цели: `.target(name: "DustpanCore")`, `.executableTarget(name: "Dustpan", dependencies: ["DustpanCore"], resources: [.process("Resources")])`, `.testTarget(name: "DustpanCoreTests", dependencies: ["DustpanCore"])`. В `Resources` пока пустой `Localizable.xcstrings` (`{"sourceLanguage":"en","strings":{},"version":"1.0"}`). В `.gitignore` добавить `.build/` и `build/`.

- [ ] **Step 2: Падающие тесты**

  ```swift
  @Test func emptyArgumentIsRejected() async {
    await #expect(throws: ProcessError.emptyArgument(index: 1)) {
      try await ProcessRunner().run(URL(filePath: "/bin/echo"), ["a", "", "b"]) } }
  @Test func argumentWithSpacesIsPassedVerbatim() async throws {
    let r = try await ProcessRunner().run(URL(filePath: "/bin/echo"), ["a b  c"])
    #expect(r.status == 0); #expect(r.stdoutString == "a b  c\n") }
  @Test func nonZeroExitIsReturnedByRunAndThrownByRunChecked() async throws {
    let r = try await ProcessRunner().run(URL(filePath: "/usr/bin/false"), [])
    #expect(r.status == 1)
    await #expect(throws: ProcessError.self) { try await ProcessRunner().runChecked(URL(filePath: "/usr/bin/false"), []) } }
  @Test func envIsMergedIntoInheritedEnvironment() async throws {
    let r = try await ProcessRunner().run(URL(filePath: "/usr/bin/env"), [], cwd: nil, env: ["DUSTPAN_T": "1"])
    #expect(r.stdoutString.contains("DUSTPAN_T=1")); #expect(r.stdoutString.contains("HOME=")) }
  @Test func cwdIsApplied() async throws {
    let dir = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
    let r = try await ProcessRunner().run(URL(filePath: "/bin/pwd"), [], cwd: dir)
    #expect(r.stdoutString.trimmingCharacters(in: .newlines) == dir.path(percentEncoded: false).trimmingSuffix("/")) }
  ```
  `ToolLocatorTests`: `find("git") != nil`; `find("dustpan-no-such-tool") == nil`; во временной папке с исполняемым файлом `fake-tool` (права `0o755`) `ToolLocator(searchPaths: [tmp]).find("fake-tool") == tmp/fake-tool`; неисполняемый файл (`0o644`) не находится.
  (`trimmingSuffix` — маленький тестовый помощник в том же файле.)

- [ ] **Step 3:** `swift test` — FAIL (типов нет).

- [ ] **Step 4: Реализовать** `ProcessRunner` (`Process` + `Pipe`, чтение stdout и stderr параллельно до завершения, чтобы большой вывод не вешал процесс; `terminationHandler` + continuation) и `ToolLocator` (`FileManager.isExecutableFile`).

- [ ] **Step 5:** `swift test` — PASS. `swift build` собирает и `Dustpan`.

- [ ] **Step 6: CI** — `.github/workflows/ci.yml`: на `push` и `pull_request`, `runs-on: macos-latest`, шаги: checkout, `git config --global user.email ci@example.invalid && git config --global user.name ci`, `swift build`, `swift test`, `scripts/check-localization.sh` (появится в задаче 10; до неё шаг пропускается условием `if [ -x scripts/check-localization.sh ]`).

- [ ] **Step 7: Commit** — `git commit -m "feat: package skeleton, process runner, tool locator, CI"`

---

### Task 2: Тестовые репозитории и разбор `git worktree list`

**Files:**
- Create: `Sources/DustpanCore/Git/WorktreePorcelain.swift`, `Sources/DustpanCore/Git/GitClient.swift` (часть: `worktrees`, `baseRef`, `localBaseBranch`)
- Test: `Tests/DustpanCoreTests/Support/GitFixture.swift`, `Tests/DustpanCoreTests/WorktreePorcelainTests.swift`, `Tests/DustpanCoreTests/GitClientTests.swift`

**Interfaces:**
- Consumes: `CommandRunning`, `ToolLocator` (задача 1).
- Produces:
  ```swift
  public struct GitWorktreeEntry: Equatable, Sendable {
    public var path: URL; public var head: String?; public var branch: String?   // короткое имя: "feature/x"
    public var isBare: Bool; public var isDetached: Bool; public var isLocked: Bool; public var isPrunable: Bool
    public var isMain: Bool }                                                    // первая запись списка
  public func parseWorktreePorcelain(_ data: Data) -> [GitWorktreeEntry]        // формат `--porcelain -z`
  public struct GitClient: Sendable {
    public init(runner: CommandRunning, git: URL)
    public func worktrees(commonGitDir: URL) async throws -> [GitWorktreeEntry] // git --git-dir=<common> worktree list --porcelain -z
    public func baseRef(commonGitDir: URL) async throws -> String?              // "origin/main" | "main" | nil
    public func localBaseBranch(commonGitDir: URL) async throws -> String? }    // "main" | "master" | nil
  ```
- `baseRef`: `symbolic-ref --short refs/remotes/origin/HEAD`; если нет — первая существующая из `origin/main`, `origin/master`, `main`, `master` (`rev-parse --verify --quiet`). `localBaseBranch`: первая существующая из `main`, `master` либо ветка из `origin/HEAD` без `origin/`.
- `GitFixture` (только в тестах): создаёт во временной папке голый «сервер» `remote.git` и клон `repo` с `main`, локальными `user.name`/`user.email`, первым коммитом и `origin/HEAD`. Методы: `commit(in: URL, file: String, message: String, date: Date? = nil)`, `addWorktree(branch: String, from: String = "main") -> URL`, `push(branch:in:)`, `merge(branch:into: "main", squash: Bool)` + push `main`, `git(_ args: [String], in: URL)`. Параметр `parentDirName` позволяет положить всё в папку с пробелом и кириллицей.

- [ ] **Step 1: Падающие тесты разбора** на литеральных данных (`\0` между полями, `\0\0` между записями):
  ```swift
  @Test func parsesMainBranchDetachedLockedPrunable() {
    let raw = "worktree /r\0HEAD aaa\0branch refs/heads/main\0\0" +
              "worktree /r-wt/feature x\0HEAD bbb\0branch refs/heads/feature/x\0locked\0\0" +
              "worktree /r-wt/review\0HEAD ccc\0detached\0\0" +
              "worktree /r-wt/gone\0HEAD ddd\0branch refs/heads/gone\0prunable gitdir file points to non-existent location\0\0"
    let e = parseWorktreePorcelain(Data(raw.utf8))
    #expect(e.map(\.isMain) == [true, false, false, false])
    #expect(e[1].branch == "feature/x"); #expect(e[1].path.path(percentEncoded: false) == "/r-wt/feature x")
    #expect(e[1].isLocked); #expect(e[2].isDetached && e[2].branch == nil); #expect(e[3].isPrunable) }
  @Test func parsesBareMainEntry() { /* "worktree /r.git\0bare\0\0..." → e[0].isBare && e[0].isMain */ }
  ```
- [ ] **Step 2: Падающие интеграционные тесты** (`GitClientTests`, на `GitFixture` с `parentDirName: "Проекты с пробелом"`):
  - `worktreesListsMainAndAdded`: после `addWorktree(branch: "feature/x")` список из двух записей, вторая — нужный путь и `branch == "feature/x"`.
  - `baseRefPrefersOriginHead`: `baseRef == "origin/main"`, `localBaseBranch == "main"`.
  - `baseRefFallsBackToLocalMainWithoutRemote`: в репозитории без remote `baseRef == "main"`.
- [ ] **Step 3:** `swift test --filter WorktreePorcelain` и `--filter GitClient` — FAIL.
- [ ] **Step 4: Реализовать** `parseWorktreePorcelain` и три метода `GitClient`.
- [ ] **Step 5:** тесты — PASS.
- [ ] **Step 6: Commit** — `git commit -m "feat: parse git worktrees, detect base branch"`

---

### Task 3: Факты о дереве

**Files:**
- Create: `Sources/DustpanCore/Git/WorktreeFacts.swift`
- Modify: `Sources/DustpanCore/Git/GitClient.swift` (метод `facts`)
- Test: `Tests/DustpanCoreTests/WorktreeFactsTests.swift`

**Interfaces:**
- Consumes: `GitClient`, `GitWorktreeEntry`, `GitFixture` (задача 2).
- Produces:
  ```swift
  public struct CommitSummary: Equatable, Sendable { public var sha: String; public var subject: String }
  public struct WorktreeFacts: Equatable, Sendable {
    public var entry: GitWorktreeEntry
    public var commonGitDir: URL
    public var hasUpstream: Bool
    public var upstreamMergedIntoBase: Bool
    public var detachedCommitReachable: Bool         // для detached: коммит есть в ветке, remote-ветке или теге
    public var dirtyFiles: [String]                  // незакоммиченные и неотслеживаемые, без игнорируемых
    public var unpushedCommits: [CommitSummary]
    public var lastActivity: Date
    public var remoteRefsFetchedAt: Date? }          // mtime <common>/FETCH_HEAD
  extension GitClient {
    public func facts(for entry: GitWorktreeEntry, commonGitDir: URL, baseRef: String?, localBaseBranch: String?) async throws -> WorktreeFacts }
  ```
- Как считается (решения из спеки, раздел «Правила безопасности»):
  - `dirtyFiles`: `git -C <path> status --porcelain=v1 -z --untracked-files=normal`, имена файлов.
  - `hasUpstream`: `rev-parse --abbrev-ref --symbolic-full-name @{u}` с кодом 0. `upstreamMergedIntoBase`: `merge-base --is-ancestor <upstream> <baseRef>` с кодом 0; без upstream или без `baseRef` — `false`.
  - `unpushedCommits`: `git -C <path> log --format=%H%x1f%s HEAD --not --remotes [<localBaseBranch>]`.
  - `lastActivity`: максимум из даты коммитера `HEAD` (`log -1 --format=%ct`), mtime `<absolute-git-dir>/index` и mtime `<absolute-git-dir>/logs/HEAD`.
  - `detachedCommitReachable`: `for-each-ref --contains <head> --count=1 refs/heads refs/remotes refs/tags` с непустым выводом.
  - Для `isPrunable` факты не собираются (каталога нет): `facts` возвращает пустые `dirtyFiles`/`unpushedCommits` и `lastActivity = .distantPast`.

- [ ] **Step 1: Падающие тесты** (все на `GitFixture`):
  ```swift
  @Test func freshBranchWithoutCommitsHasNoUpstreamAndNothingUnpushed()   // addWorktree("ft-101"): hasUpstream == false, upstreamMergedIntoBase == false, unpushedCommits.isEmpty
  @Test func localCommitsAreUnpushed()                                    // 2 коммита в ft-102 → unpushedCommits.count == 2, subjects в порядке log
  @Test func pushedAndMergedBranchIsMergedIntoBase()                      // ft-103: commit, push, merge в main (обычный), push main → hasUpstream && upstreamMergedIntoBase, unpushed пусто
  @Test func squashMergedBranchIsNotMergedByAncestry()                    // squash: upstreamMergedIntoBase == false
  @Test func dirtyAndUntrackedListedIgnoredNot()                          // изменённый a.txt, новый b.txt, игнорируемый c.log (.gitignore) → dirtyFiles == ["a.txt", "b.txt"] (порядок не важен)
  @Test func branchMergedIntoLocalMainWithoutRemoteIsNotUnpushed()        // репозиторий без remote: коммит в ft-104, merge в local main → unpushedCommits.isEmpty
  @Test func detachedOnUnreachableCommitIsNotReachable()                  // detached HEAD + коммит поверх → detachedCommitReachable == false; detached на коммите main → true
  @Test func lastActivityIsLatestOfCommitIndexAndReflog()                 // коммит с GIT_COMMITTER_DATE = now-30d; mtime index и logs/HEAD выставить now-30d → lastActivity ≈ now-30d (±1 c); затем touch index → lastActivity ≈ now
  ```
- [ ] **Step 2:** `swift test --filter WorktreeFacts` — FAIL.
- [ ] **Step 3: Реализовать** `GitClient.facts(...)`. Команды запускаются параллельно через `async let`, где они независимы.
- [ ] **Step 4:** тесты — PASS.
- [ ] **Step 5: Commit** — `git commit -m "feat: collect worktree facts"`

---

### Task 4: Правила отметки и удаления

**Files:**
- Create: `Sources/DustpanCore/Worktree/WorktreeRules.swift`
- Test: `Tests/DustpanCoreTests/WorktreeRulesTests.swift`

**Interfaces:**
- Consumes: `WorktreeFacts` (задача 3).
- Produces:
  ```swift
  public enum PRState: String, Sendable, Codable { case open, merged, closed }
  public enum WorktreeBadge: Hashable, Sendable {
    case merged, prMerged, prClosed, prOpen, stale(days: Int), unsavedWork, inUse, detached, locked, missingDirectory, unknownToGit }
  public enum WorktreeAction: Equatable, Sendable { case trashAndPrune, pruneOnly, trashOnly, none }
  public struct WorktreeVerdict: Equatable, Sendable {
    public var badges: Set<WorktreeBadge>; public var preselected: Bool
    public var action: WorktreeAction; public var requiresConfirmation: Bool
    public var deletesBranch: Bool }                 // ветка удаляется, только если влита и в ней нет незапушенных коммитов
  public struct WorktreePolicy: Sendable { public var staleAfterDays: Int = 14; public init(staleAfterDays: Int = 14) }
  public func evaluate(_ f: WorktreeFacts, pr: PRState?, inUse: Bool, now: Date, policy: WorktreePolicy) -> WorktreeVerdict
  public func evaluateUnknownToGit() -> WorktreeVerdict
  ```
  `evaluateUnknownToGit()` → `badges == [.unknownToGit]`, `preselected == false`, `action == .trashOnly`, `requiresConfirmation == true`, `deletesBranch == false`.
- Правила (спека, «Worktree» и «Простаивает»):
  ```text
  isMain                          → action .none, preselected false
  locked                          → badge .locked, action .none, preselected false
  isPrunable                      → badge .missingDirectory, action .pruneOnly, preselected true, без подтверждения
  inUse                           → badge .inUse, action .none, preselected false
  unsaved = dirty ∪ unpushed ≠ ∅  → badge .unsavedWork, preselected false, requiresConfirmation true
  merged  = hasUpstream && upstreamMergedIntoBase
  stale   = now − lastActivity ≥ staleAfterDays суток → badge .stale(days:)
  detached && !reachable          → preselected false (подтверждение обязательно)
  preselected = !unsaved && (merged || pr == .merged || pr == .closed || stale) && (!detached || reachable)
  deletesBranch = branch != nil && (merged || pr == .merged) && unpushedCommits.isEmpty
  ```
  Ветка с незапушенными коммитами не удаляется никогда, даже если её upstream влит: эти коммиты больше нигде не лежат.
- [ ] **Step 1: Падающие тесты** — табличный тест `@Test(arguments:)` по случаям, факты строятся помощником `facts(...)` в тестовом файле:
  | случай | ожидание |
  |---|---|
  | свежая ветка без upstream, активность сегодня | `preselected == false`, нет `.merged` |
  | свежая ветка без upstream, активность 20 дней назад | `preselected`, `.stale(days: 20)` |
  | upstream влит, чистое дерево | `preselected`, `.merged`, `deletesBranch` |
  | `pr == .closed`, upstream не влит | `preselected`, `.prClosed`, `deletesBranch == false` |
  | `pr == .merged` (squash) | `preselected`, `deletesBranch` |
  | `pr == .open`, активность сегодня | `preselected == false`, `.prOpen` |
  | грязное дерево, 30 дней | `preselected == false`, `.unsavedWork`, `requiresConfirmation`, `action == .trashAndPrune` |
  | 1 незапушенный коммит, upstream влит | `preselected == false`, `requiresConfirmation`, `deletesBranch == false` |
  | `inUse`, 30 дней | `action == .none`, `.inUse` |
  | `isLocked`, 30 дней | `action == .none`, `.locked` |
  | `isPrunable` | `action == .pruneOnly`, `preselected` |
  | `isMain` | `action == .none` |
  | detached, коммит недостижим, 30 дней | `preselected == false`, `.detached` |
  | detached, коммит достижим, 30 дней | `preselected` |
  | порог `staleAfterDays: 7`, 10 дней | `preselected` |
  и отдельный тест `evaluateUnknownToGit`.
- [ ] **Step 2:** FAIL. **Step 3:** реализовать `evaluate`. **Step 4:** PASS.
- [ ] **Step 5: Commit** — `git commit -m "feat: worktree selection and removal rules"`

---

### Task 5: Поиск репозиториев и каталогов, неизвестных git

**Files:**
- Create: `Sources/DustpanCore/Worktree/RepoScanner.swift`
- Test: `Tests/DustpanCoreTests/RepoScannerTests.swift`

**Interfaces:**
- Produces:
  ```swift
  public struct RepoScanResult: Equatable, Sendable { public var commonGitDirs: [URL]; public var unknownToGitDirs: [URL] }
  public struct RepoScanner: Sendable {
    public static let defaultRootNames = ["dev", "Developer", "Projects", "code", "src"]   // внутри домашней папки, только существующие
    public static func defaultRoots(home: URL) -> [URL]
    public init(maxDepth: Int = 4)
    public func scan(roots: [URL]) -> RepoScanResult }
  ```
- Правила обхода: симлинки не раскрываются; не заходить в `.git`, `node_modules`, `.build`, `target`, `vendor`, `Pods`, `DerivedData`. Каталог с папкой `.git` → её `realpath` в `commonGitDirs`. Голый репозиторий (есть `HEAD`, `objects/`, `refs/`) → сам каталог. Каталог с **файлом** `.git` (`gitdir: <путь>`): если путь существует, общий каталог — `<путь>/../..` (из `…/worktrees/<имя>`), если нет — каталог в `unknownToGitDirs`. `commonGitDirs` без повторов, по `realpath`.
- [ ] **Step 1: Падающие тесты:** обычный репозиторий + два его дерева в соседней папке → один общий каталог; голый репозиторий → найден; дерево, у которого `.git` указывает в никуда → в `unknownToGitDirs`; репозиторий внутри `node_modules` не найден; симлинк на репозиторий не даёт дубля; глубина 5 при `maxDepth: 4` не найдена; `defaultRoots` возвращает только существующие папки.
- [ ] **Step 2:** FAIL. **Step 3:** реализовать. **Step 4:** PASS.
- [ ] **Step 5: Commit** — `git commit -m "feat: discover repositories and orphaned worktree dirs"`

---

### Task 6: Размер, занятость, свободное место

**Files:**
- Create: `Sources/DustpanCore/Disk/SizeCalculator.swift`, `Sources/DustpanCore/Disk/UsageProbe.swift`, `Sources/DustpanCore/Disk/FreeSpace.swift`
- Test: `Tests/DustpanCoreTests/SizeCalculatorTests.swift`, `Tests/DustpanCoreTests/UsageProbeTests.swift`

**Interfaces:**
- Consumes: `CommandRunning`, `ToolLocator`.
- Produces:
  ```swift
  public struct SizeCalculator: Sendable { public init(); public func allocatedSize(of url: URL) throws -> Int64 }
  public protocol UsageProbing: Sendable { func pathsInUse() async throws -> Set<String> }   // realpath рабочих папок процессов
  public struct LsofUsageProbe: UsageProbing { public init(runner: CommandRunning, lsof: URL) }  // lsof -n -P -F n -d cwd
  public func parseLsofCwd(_ data: Data) -> Set<String>                                       // строки, начинающиеся с "n"
  public func isInUse(_ path: URL, inUse: Set<String>) -> Bool                                // равен или лежит внутри (граница по "/")
  public enum FreeSpace { public static func available(at url: URL) throws -> Int64 }         // statfs: f_bavail * f_bsize
  ```
- Для деревьев «занято» — это процесс с рабочей папкой внутри (тесты и серверы запускаются из дерева). Проверка открытых файлов внутри каталога (`lsof +D`) медленная на больших деревьях и нужна прежде всего кэшам — она входит в план 3.
- `allocatedSize` — сумма `totalFileAllocatedSize` без перехода по симлинкам; файл с несколькими жёсткими ссылками (один `fileResourceIdentifier`) считается один раз за вызов.
- [ ] **Step 1: Падающие тесты:**
  - `symlinkTargetNotCounted`: папка с симлинком на файл 5 МБ снаружи → размер < 64 КБ.
  - `hardlinkCountedOnce`: файл 5 МБ и жёсткая ссылка на него → размер в пределах 5 МБ + 64 КБ.
  - `sparseFileCountedByBlocks`: `FileHandle.truncate(atOffset: 100 МБ)` → размер < 1 МБ.
  - `parsesLsofCwd`: `"p123\nfcwd\nn/Users/x/dev/a b\np124\nfcwd\nn/\n"` → `["/Users/x/dev/a b", "/"]`.
  - `inUseBoundary`: `isInUse(/a/b, ["/a/b/c"]) == true`, `isInUse(/a/b, ["/a/bc"]) == false`, `isInUse(/a/b, ["/a"]) == false`.
  - `freeSpaceIsPositive`: `FreeSpace.available(at: tmp) > 0`.
- [ ] **Step 2:** FAIL. **Step 3:** реализовать. **Step 4:** PASS.
- [ ] **Step 5: Commit** — `git commit -m "feat: allocated size, in-use probe, free space"`

---

### Task 7: Статус PR через gh

**Files:**
- Create: `Sources/DustpanCore/GitHub/GitHubPRClient.swift`
- Test: `Tests/DustpanCoreTests/GitHubPRClientTests.swift`

**Interfaces:**
- Consumes: `CommandRunning`, `PRState` (задача 4).
- Produces:
  ```swift
  public enum PRCheckStatus: Equatable, Sendable { case checked, disabled, ghMissing, failed(String) }
  public struct GitHubPRClient: Sendable {
    public init(runner: CommandRunning, gh: URL)
    public func states(repoDir: URL) async -> (states: [String: PRState], status: PRCheckStatus) }
  public func parsePRList(_ data: Data) throws -> [String: PRState]
  ```
- Команда: `gh pr list --state all --limit 500 --json headRefName,state`, рабочая папка — основное дерево репозитория. Ключ — `headRefName` как есть (`feature/x`). Если на одну ветку несколько PR: `open` важнее `merged`, `merged` важнее `closed`. Ненулевой код (нет авторизации, не GitHub) → `([:], .failed(stderr первой строкой))`, без исключения.
- [ ] **Step 1: Падающие тесты** `parsePRList`: `[{"headRefName":"feature/x","state":"MERGED"},{"headRefName":"ft-101","state":"CLOSED"},{"headRefName":"ft-101","state":"OPEN"}]` → `["feature/x": .merged, "ft-101": .open]`; пустой массив → `[:]`; неизвестное состояние пропускается. Тест `failedGhGivesFailedStatus`: подставной `CommandRunning`, возвращающий код 1 и stderr `"gh auth login required"` → `status == .failed("gh auth login required")`, `states.isEmpty`.
- [ ] **Step 2:** FAIL. **Step 3:** реализовать. **Step 4:** PASS.
- [ ] **Step 5: Commit** — `git commit -m "feat: pull request states via gh"`

---

### Task 8: Удаление дерева без потерь

**Files:**
- Create: `Sources/DustpanCore/Worktree/WorktreeRemover.swift`
- Test: `Tests/DustpanCoreTests/Support/TestTrash.swift`, `Tests/DustpanCoreTests/WorktreeRemoverTests.swift`

**Interfaces:**
- Consumes: `GitClient.facts`, `evaluate`, `UsageProbing`, `isInUse` (задачи 3, 4, 6).
- Produces:
  ```swift
  public protocol Trashing: Sendable { func trash(_ url: URL) throws -> URL? }       // возвращает путь в Корзине
  public struct FileManagerTrash: Trashing { public init() }                          // FileManager.trashItem
  public enum RemovalError: Error, Equatable { case notDeletable(Set<WorktreeBadge>), confirmationRequired, outsideObject }
  public struct RemovalOutcome: Equatable, Sendable { public var trashedTo: URL?; public var pruned: Bool; public var branchDeleted: String?; public var branchKept: String? }
  public struct WorktreeRemover: Sendable {
    public init(git: GitClient, usage: UsageProbing, trash: Trashing, policy: WorktreePolicy, now: @Sendable () -> Date)
    public func remove(_ entry: GitWorktreeEntry, commonGitDir: URL, baseRef: String?, localBaseBranch: String?, pr: PRState?, confirmed: Bool) async throws -> RemovalOutcome
    public func removeUnknownToGit(_ dir: URL, confirmed: Bool) async throws -> RemovalOutcome }
  ```
- Порядок в `remove` (спека, «Как удаляется дерево»): заново собрать факты и занятость (данные сканирования могли устареть) → `evaluate` → `action == .none` → `notDeletable`; `requiresConfirmation && !confirmed` → `confirmationRequired`; `realpath` пути не совпадает с основным деревом и не лежит внутри `commonGitDir` (иначе `outsideObject`) → для `.trashAndPrune` каталог в Корзину → `git --git-dir=<common> worktree prune` → если `deletesBranch` — `git --git-dir=<common> branch -D -- <branch>`, иначе ветка остаётся (`branchKept`).
- `TestTrash` переносит в свою временную папку и запоминает, что перенёс.
- [ ] **Step 1: Падающие тесты** (на `GitFixture` и `TestTrash`):
  - `mergedTreeIsTrashedPrunedAndBranchDeleted`: ветка `feature/x` влита и запушена → каталог в `TestTrash`, `git worktree list` без него, ветки `feature/x` нет, `branchDeleted == "feature/x"`.
  - `unsavedTreeNeedsConfirmation`: грязное дерево без `confirmed` → `confirmationRequired`, каталог на месте.
  - `confirmedUnpushedTreeKeepsBranch`: 2 незапушенных коммита, `confirmed: true` → каталог в Корзине, ветка осталась и указывает на тот же коммит, `branchKept != nil`.
  - `inUseTreeIsRefused`: подставной `UsageProbing` возвращает путь дерева → `notDeletable` с `.inUse`.
  - `prunableTreeIsOnlyPruned`: каталог удалён вручную → `trashedTo == nil`, `pruned`, записи нет.
  - `mainWorktreeIsRefused`.
  - `unknownToGitDirNeedsConfirmationThenTrashed`.
- [ ] **Step 2:** FAIL. **Step 3:** реализовать. **Step 4:** PASS.
- [ ] **Step 5: Commit** — `git commit -m "feat: remove worktrees without losing commits"`

---

### Task 9: Сканирование раздела Worktree целиком

**Files:**
- Create: `Sources/DustpanCore/Worktree/WorktreeScanService.swift`
- Test: `Tests/DustpanCoreTests/WorktreeScanServiceTests.swift`

**Interfaces:**
- Consumes: всё из задач 2–7.
- Produces:
  ```swift
  public struct WorktreeItem: Identifiable, Equatable, Sendable {
    public enum Kind: Equatable, Sendable { case registered(WorktreeFacts, baseRef: String?, localBaseBranch: String?), unknownToGit }
    public var id: URL                    // realpath каталога
    public var repoName: String           // имя папки основного дерева, для голого — имя без ".git"
    public var kind: Kind; public var size: Int64; public var pr: PRState?; public var verdict: WorktreeVerdict }
  public struct WorktreeScanReport: Equatable, Sendable {
    public var items: [WorktreeItem]; public var prCheck: PRCheckStatus
    public var missingTool: String?       // "git", если git не найден
    public var remoteRefsFetchedAt: Date? }  // самый старый FETCH_HEAD среди репозиториев
  public struct WorktreeScanService: Sendable {
    public init(tools: ToolLocator, runner: CommandRunning, usage: UsageProbing, sizer: SizeCalculator,
                policy: WorktreePolicy, checkPullRequests: Bool, now: @Sendable () -> Date)
    public func scan(roots: [URL]) async -> WorktreeScanReport }
  ```
- В отчёт попадают все деревья, кроме основных. Порядок: по `repoName`, внутри — по убыванию размера. Репозитории обрабатываются параллельно, не больше 4 одновременно (`withTaskGroup`). Ошибка одного репозитория не роняет остальные: его деревья пропускаются. Размер `prunable` — 0.
- [ ] **Step 1: Падающие тесты:**
  - `endToEnd`: корень с репозиторием и тремя деревьями (влитое, грязное, свежее) → 3 элемента; у влитого `verdict.preselected`, у грязного `.unsavedWork`, у свежего ничего не отмечено; `size > 0`.
  - `missingGitIsReported`: `ToolLocator(searchPaths: [пустая папка])` → `missingTool == "git"`, `items.isEmpty`.
  - `prDisabledIsReported`: `checkPullRequests: false` → `prCheck == .disabled`.
  - `ghMissingIsReported`: git есть, gh нет → `prCheck == .ghMissing`.
  - `unknownToGitDirIsListed`.
- [ ] **Step 2:** FAIL. **Step 3:** реализовать. **Step 4:** PASS.
- [ ] **Step 5: Commit** — `git commit -m "feat: worktree scan service"`

---

### Task 10: Окно, карточка Worktree, локализация, сборка `.app`

**Files:**
- Create: `Sources/Dustpan/AppModel.swift`, `Sources/Dustpan/Views/HeaderView.swift`, `WorktreeCardView.swift`, `WorktreeRowView.swift`, `CleanBarView.swift`, `scripts/bundle-app.sh`, `scripts/check-localization.sh`
- Modify: `Sources/Dustpan/DustpanApp.swift`, `Sources/Dustpan/Resources/Localizable.xcstrings`
- Test: `Tests/DustpanCoreTests/LocalizationCatalogTests.swift`

**Interfaces:**
- Consumes: `WorktreeScanService`, `WorktreeScanReport`, `WorktreeItem`, `FreeSpace`, `RepoScanner.defaultRoots`.
- Produces (для задачи 11):
  ```swift
  @MainActor @Observable final class AppModel {
    enum Phase: Equatable { case idle, scanning, results, cleaning, done }
    var phase: Phase; var report: WorktreeScanReport?; var selection: Set<URL>; var freeBytes: Int64
    var selectedBytes: Int64 { get }              // сумма size выбранных, вложенные пути не считаются дважды
    func scan() async                             // после скана selection = id элементов с verdict.preselected
    func toggle(_ id: URL)                        // элемент с action == .none выбрать нельзя
    var roots: [URL] { get }                      // DUSTPAN_ROOTS (пути через ":", только для отладки) или RepoScanner.defaultRoots(home:)
  }
  ```
- Настройки — сцена `Settings` с двумя параметрами в `@AppStorage`: `staleAfterDays` (степпер 1…90, по умолчанию 14) и `checkPullRequests` (переключатель, по умолчанию включён). Строки: `Settings`, `Idle after %lld days`, `Check pull requests with gh`.
- Экран — по макету спеки (раздел «Экран»), в этом плане одна карточка Worktree:
  - `HeaderView`: «свободно N», «Можно освободить до N», кнопка «Сканировать» с кольцом прогресса (`Circle().trim` + анимация вращения на время `phase == .scanning`).
  - `WorktreeCardView`: раскрываемая карточка с итогом по размеру и числом отмеченных; строки `WorktreeRowView` — галочка, `repoName/имя ветки или папки`, размер (`ByteCountFormatter`, `.file`), значки. Появление строк — `.transition(.move(edge: .top).combined(with: .opacity))`, раскрытие — `withAnimation(.spring)`.
  - Подписи под карточкой: состояние PR (`checked`/`disabled`/`ghMissing`/`failed`), «данные с сервера от N дн.» из `remoteRefsFetchedAt`, «git не найден» при `missingTool`.
  - `CleanBarView`: кнопка «Очистить N» (неактивна при пустом выборе).
- Строки (ключи — английские исходные тексты; все переведены на русский, с формами множественного числа там, где есть число): `Scan`, `Scanning…`, `Free: %@`, `Can free up to %@`, `Clean %@`, `Worktrees`, `%lld selected`, `merged`, `PR merged`, `PR closed`, `PR open`, `%lld days idle`, `unsaved work`, `in use`, `detached`, `locked`, `directory missing`, `unknown to git`, `Pull requests not checked: gh is not installed`, `Pull requests not checked: %@`, `Pull request check is off`, `Remote data is %lld days old`, `git not found`.
- `scripts/bundle-app.sh`: `swift build -c release --arch arm64 --arch x86_64`, собрать `build/dustpan.app` (`Contents/MacOS/Dustpan`, ресурсный бандл `dustpan_Dustpan.bundle` в `Contents/Resources`, `Info.plist`: `CFBundleExecutable=Dustpan`, `CFBundleIdentifier=io.github.arshev.dustpan`, `CFBundleName=dustpan`, `CFBundleShortVersionString=0.1.0`, `CFBundleVersion=1`, `CFBundlePackageType=APPL`, `LSMinimumSystemVersion=14.0`, `CFBundleDevelopmentRegion=en`, `CFBundleLocalizations=[en, ru]`, `NSHighResolutionCapable=true`).
- `scripts/check-localization.sh`: падает (код 1) и печатает строки, если в `Sources/Dustpan` есть `Text("` или `String(localized:` без `bundle: .module` на той же строке.

- [ ] **Step 1: Падающий тест каталога**
  ```swift
  @Test func everyKeyHasRussianTranslation() throws {
    let url = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
      .appending(path: "Sources/Dustpan/Resources/Localizable.xcstrings")
    let catalog = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as! [String: Any]
    let strings = catalog["strings"] as! [String: [String: Any]]
    #expect(!strings.isEmpty)
    for (key, value) in strings {
      let ru = (value["localizations"] as? [String: Any])?["ru"] as? [String: Any]
      #expect(ru != nil, "no ru for \(key)")
      if key.contains("%lld") { #expect(((ru?["variations"] as? [String: Any])?["plural"] as? [String: Any])?.keys.contains("few") == true, "ru plural forms for \(key)") }
    } }
  ```
- [ ] **Step 2:** `swift test --filter LocalizationCatalog` — FAIL (каталог пуст).
- [ ] **Step 3: Реализовать** `AppModel`, представления, каталог строк, оба скрипта.
- [ ] **Step 4:** `swift test` — PASS; `scripts/check-localization.sh` — код 0.
- [ ] **Step 5: Проверка глазами.** `scripts/bundle-app.sh`, затем `open build/dustpan.app --args -AppleLanguages '(ru)'` и `'(en)'`. Нажать «Сканировать», убедиться: кольцо крутится, деревья появляются с анимацией, значки и размеры на месте, тексты на нужном языке, русские формы («1 день», «3 дня», «5 дней»). Сделать снимки окна на обоих языках и показать их автору до приёмки.
- [ ] **Step 6: Commit** — `git commit -m "feat: main window with worktree card, en/ru localization, app bundle script"`

---

### Task 11: Очистка выбранного и итог

**Files:**
- Create: `Sources/DustpanCore/Worktree/CleanupExecutor.swift`, `Sources/Dustpan/Views/ConfirmUnsavedSheet.swift`
- Modify: `Sources/Dustpan/AppModel.swift`, `Sources/Dustpan/Views/CleanBarView.swift`, `Localizable.xcstrings`
- Test: `Tests/DustpanCoreTests/CleanupExecutorTests.swift`

**Interfaces:**
- Consumes: `WorktreeRemover`, `WorktreeItem`, `FreeSpace` (задачи 6, 8, 9).
- Produces:
  ```swift
  public struct CleanupResult: Equatable, Sendable { public var id: URL; public var outcome: RemovalOutcome?; public var error: String? }
  public struct CleanupReport: Equatable, Sendable { public var results: [CleanupResult]; public var freeBefore: Int64; public var freeAfter: Int64
    public var freedBytes: Int64 { max(0, freeAfter - freeBefore) }; public var trashedBytes: Int64 }
  public struct CleanupExecutor: Sendable {
    public init(remover: WorktreeRemover, freeSpaceAt: URL)
    public func clean(_ items: [WorktreeItem], confirmed: Set<URL>) async -> CleanupReport }   // по одному, ошибка элемента не останавливает остальные
  ```
- Интерфейс: если среди выбранного есть элементы с `requiresConfirmation`, перед очисткой открывается `ConfirmUnsavedSheet` — по каждому дереву список изменённых файлов и незапушенных коммитов (`sha` 7 знаков + тема), кнопки «Удалить в Корзину» и «Отмена». Без подтверждения такие элементы не отправляются в `CleanupExecutor`.
- После очистки: анимированный счётчик освобождённого (`.contentTransition(.numericText())`) по `freedBytes`; строка «В Корзине N — место вернётся после её очистки» по `trashedBytes`; список «Ветка оставлена: …» по `branchKept`; ошибки по элементам. Затем автоматически пересканировать.
- Новые строки (en + ru): `Delete to Trash`, `Cancel`, `These worktrees have unsaved work`, `Changed files`, `Commits not on the server`, `Freed %@`, `%@ in Trash — space returns after you empty it`, `Branch kept: %@`, `Could not remove %@: %@`.
- [ ] **Step 1: Падающие тесты** (на `GitFixture`, `TestTrash`):
  - `cleansSelectedAndContinuesAfterError`: два дерева, одно занято (подставной `UsageProbing`) → у занятого `error != nil`, второе удалено.
  - `unconfirmedUnsavedIsSkipped`: грязное дерево без id в `confirmed` → `error != nil`, каталог на месте.
  - `reportCountsTrashedBytes`: `trashedBytes` равен сумме `size` удалённых в Корзину.
- [ ] **Step 2:** FAIL. **Step 3:** реализовать `CleanupExecutor`, лист подтверждения и итог в `AppModel`. **Step 4:** `swift test` — PASS, `scripts/check-localization.sh` — код 0.
- [ ] **Step 5: Проверка глазами** на тестовом корне (не на реальных проектах): создать во временной папке репозиторий с тремя деревьями (влитое, грязное, свежее), запустить приложение с `DUSTPAN_ROOTS=<эта папка>` (см. `AppModel.roots`, задача 10), удалить влитое и грязное с подтверждением, убедиться, что грязное лежит в Корзине со своими файлами, а его ветка осталась. Снимки окна до и после — автору.
- [ ] **Step 6: Commit** — `git commit -m "feat: clean selected worktrees with confirmation and honest result"`
