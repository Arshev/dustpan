# dustpan, план 3: разделы «Мусор» и «Разработка» — план реализации

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** dustpan находит мусор (кэши пользователя и приложений, логи, старые установщики в Downloads), кэши разработчика (Xcode, симуляторы, пакетные менеджеры, `node_modules` и `target/` простаивающих проектов) и восстановимые артефакты в простаивающих проектах. Безопасное отмечается заранее, и выбранное убирается в Корзину; среды симуляторов удаляются через `simctl` после окна «необратимо», большие логи обнуляются.

**Architecture:** Новая папка `Sources/DustpanCore/Files/`. В ней:

- **Каталог правил** — чистые данные: какие пути, к какому разделу относятся и что отмечается заранее.
- **Три сканера:**
  - пути в домашней папке;
  - артефакты в проектах — git-чекауты под корнями плана 1, только простаивающие, только игнорируемое git;
  - симуляторы через `xcrun simctl`.
- **Общая проверка «используется»:** рабочая папка, открытые файлы и аргументы процессов.
- **Исполнитель с повторной проверкой** перед каждым действием.

Все элементы — `FileItem` с id = канонический путь. `AppModel` получает третью выборку и две карточки (Мусор, Разработка) с группами. Вложенное не считается и не удаляется дважды — ни внутри раздела, ни с выбранными деревьями Worktree.

**Tech Stack:** Swift 6.4 (Xcode 27.2), SwiftUI, Swift Testing, SwiftPM. Внешние программы: `lsof`, `ps`, `git`, `xcrun simctl`. Сторонних зависимостей нет.

**Spec:** `docs/superpowers/specs/2026-12-14-dustpan-design.md`: цели 1–3; «Правила безопасности» — «Общие», «Что отмечено заранее в Мусоре и Разработке», «Простаивает»; «Честная цифра места» (размеры, вложенное); «Не цели» (Docker); «Что решено о том, как строим» (полный доступ к диску).

**Ветка:** `plan-3-junk-caches` от `main` (планы 1 и 2 влиты). Push и PR — по команде автора, мерж — только автор.

## Global Constraints

- Всё из Global Constraints планов 1 и 2 действует:
  - macOS 14, Swift 6 strict concurrency, без зависимостей;
  - `Process` без шелла, пустой аргумент — ошибка;
  - строки только через `Localizable.xcstrings` (en + ru, множественное число) с `bundle: .module`;
  - только синтетические имена в тестах и примерах;
  - тесты не трогают настоящую Корзину и настоящую домашнюю папку.
- Программа ничего не удаляет сама. Заранее отмечается только то, что программы сами пересоздадут.
- Файлы и папки — только в Корзину. Исключения:
  - среды симуляторов — `xcrun simctl delete <udid>`, по одной, после окна «необратимо»; никогда не `delete unavailable`;
  - большие логи в проектах обнуляются (`truncate` до 0), а не удаляются.
- **Занятое не трогать.** Объект «используется», если внутри него:
  - рабочая папка процесса,
  - открытый файл,
  - или путь из аргументов запущенного процесса.

  Если проверку провести не удалось, всё считается занятым: ничего не отмечено, очистка отказывает.
- **Цель удаления — сам объект.** Перед действием путь приводится к `realpath` и должен совпасть с показанным и лежать внутри корня своего правила. Симлинк не удаляется и не считается: удаление идёт без следования по ссылкам.
- Не отмечаются заранее:
  - Xcode Archives;
  - iOS DeviceSupport;
  - логи моложе 14 дней;
  - `.dmg`/`.pkg` моложе 14 дней;
  - кэши, без которых не работают приложения (`~/.cache/huggingface`, `~/.cache/codex-runtimes`);
  - всё в `~/.cache`, чего нет в списке известных восстановимых кэшей.
- Downloads: предлагаются только `.dmg` и `.pkg` прямо в `~/Downloads`; остальные файлы не показываются.
- Docker: `Docker.raw` только показывается (реальный размер по занятым блокам) с подсказкой команды; выбрать его нельзя никогда.
- Порог «простаивает» — `staleAfterDays` из настроек (по умолчанию 14), тот же, что у Worktree.
- Сеть не используется.

## Решения строителя (rulings)

1. **Проекты — только git-чекауты** под корнями плана 1: основные и связанные деревья из `RepoScanner`. Папки без git не сканируются: без git нельзя ни проверить, что артефакт игнорируется, ни оценить активность.
2. **Артефакт удаляется, только если git его игнорирует** — `git check-ignore`, по всем кандидатам чекаута одним вызовом через `--stdin -z`. Плюс сосед-признак:
   - `node_modules` — рядом есть `package.json`;
   - `target` — рядом `Cargo.toml` или `pom.xml`.

   Отслеживаемая git папка с таким именем — исходники, её не трогаем.
3. **Какие артефакты ищутся в простаивающем чекауте** (глубина до 4, внутрь `.git`, `node_modules` и `target` не заходим):
   - `node_modules`, `target` — раздел Разработка, отмечены заранее;
   - `node_modules/.cache`, `coverage`, `tmp/cache`, `test-results` — раздел Разработка, группа «Мусор в проектах», отмечены заранее.

     Если выбран сам `node_modules`, его `.cache` внутри не считается отдельно.
   - Файлы `log/*.log` больше 50 МБ — обнуляются, отмечены заранее.
4. **В активном чекауте ничего не предлагается.** Активный — тот, где последняя активность моложе порога или в нём работает процесс. Активность считается по правилу спеки: коммит, `index`, reflog. Для неё вынести существующий `lastActivity` из `WorktreeFacts` в публичный метод `GitClient`.
5. **Кэши в домашней папке** задаются каталогом правил с точными путями. Общие правила «все дети папки» (`~/Library/Caches/*`, `~/.cache/*`, `~/Library/Logs/*`, `~/Library/Containers/*/Data/Library/Caches`) пропускают пути, которые забрало более точное правило: у одного пути — одно правило.
   - В `~/Library/Caches/*` отмечается заранее всё, кроме `com.apple.*`: системные кэши показываются, но не отмечаются.
   - В `~/.cache/*` отмечаются только известные восстановимые (`uv`, `pip`, `pre-commit`, `node`, `node-gyp`, `rubocop_cache`, `selenium`, `puppeteer`, `ms-playwright`, `gh`); остальное показывается без отметки.
6. **Логи `~/Library/Logs/*`:** возраст — по самой поздней дате изменения файла внутри. Моложе 14 дней — показывается без отметки.
7. **Возраст установщика** в Downloads — по дате добавления в папку (`addedToDirectoryDate`, иначе дата создания).
8. **Симуляторы:**
   - `xcrun simctl list devices -j`;
   - предлагаются только устройства с `isAvailable == false`, отмечены заранее;
   - размер — по `dataPath`;
   - удаление — `simctl delete <udid>` и проверка, что `dataPath` исчез; иначе — честная ошибка.

   Доступные устройства не предлагаются вовсе: их «сброс» — не уборка.
9. **«Используется»:**
   - `lsof -b -n -P -F n0` — рабочие папки и открытые файлы всех процессов одним вызовом, с таймаутом 20 с;
   - `ps -axww -o args=` — аргументы, из которых берутся токены, начинающиеся с `/`.

   Объект занят, если хоть один путь лежит в нём (граница по компонентам пути). Ошибка или таймаут → снимок «всё занято».
10. **Полный доступ к диску.** Если общее правило не смогло прочитать папку из-за `EPERM`/`EACCES`, отчёт помечает, что нужен полный доступ. Карточка тогда показывает заметку и кнопку, которая открывает `x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles`.
11. **Порядок очистки:** базы → файлы → деревья. Файловый элемент внутри выбранного дерева не удаляется отдельно и не считается дважды, при этом остаётся отмеченным в своей карточке.
12. **Docker:** `~/Library/Containers/com.docker.docker/Data/vms/0/data/Docker.raw`, размер по занятым блокам. Строка в Разработке с подсказкой `docker system prune`, без галочки.

## Review Focus

1. **Запущенная программа держит кэш** (MCP-сервер из `~/.npm/_npx/<hash>`, открытый `.dmg`, запущенное приложение и его `~/Library/Caches/<id>`) — объект «используется», не отмечен и не удаляется даже вручную. Тесты — в задачах 1 и 7.
2. **Симлинк вместо папки** (`node_modules` дерева указывает на основной чекаут; кэш — симлинк на другой диск) — не считается и не удаляется, удаляется не цель ссылки. Тесты — в задачах 3, 4 и 7.
3. **Папка с именем артефакта, отслеживаемая git** (`coverage/` или `target/` с исходниками) — не предлагается. Тест — в задаче 4.
4. **Нет полного доступа к диску или нечитаемая папка** — раздел показывает, что пропущено, и не падает; размеры остального верны. Тесты — в задачах 3 и 8.
5. **Выбраны дерево и `node_modules` внутри него** — освобождаемое считается один раз, очистка не падает на исчезнувшем пути. Тесты — в задачах 7 и 8.

---

## Файлы

```
Sources/DustpanCore/Files/
  FileItem.swift                 FileItem, FileSection, FileAction, FileBadge, FileGroup, FileScanReport
  UsageSnapshot.swift            InUseProbe (lsof + ps), UsageSnapshot.isInUse(_:)
  CleanupCatalog.swift           правила домашней папки: пути, раздел, группа, политика отметки
  HomeScanner.swift              правила → элементы: дети, точные пути, Downloads, логи, доступ
  ProjectArtifactScanner.swift   простаивающие чекауты → артефакты (check-ignore, соседи, логи)
  SimulatorScanner.swift         simctl list/delete, разбор JSON
  FileScanService.swift          всё вместе + Docker → FileScanReport
  FileRemover.swift              повторная проверка и действие (Корзина, обнуление, simctl)
  FileCleanupExecutor.swift      порядок, вложенное, замер места → FileCleanupReport
Sources/DustpanCore/Git/GitClient.swift     + lastActivity(worktree:), checkIgnored(_:in:)
Sources/DustpanCore/Git/WorktreeFacts.swift lastActivity берёт из GitClient
Sources/Dustpan/
  AppServices.swift              + FileScanning/FileCleaning и живые реализации
  AppModel.swift                 + раздел файлов, вложенное между разделами
  DustpanApp.swift               + две карточки в порядке спеки
  Views/FileCardView.swift       карточка с группами (Мусор / Разработка)
  Views/FileGroupRowView.swift   группа: галочка на всю группу, раскрытие в элементы
  Views/ConfirmCleanSheet.swift  + секция «Симуляторы — необратимо», строка об обнулении логов
  Views/CleanupResultView.swift  + итоги по файлам
  Resources/Localizable.xcstrings
Tests/DustpanCoreTests/
  Support/TempHome.swift         временная «домашняя папка» с правилами
  UsageSnapshotTests.swift, CleanupCatalogTests.swift, HomeScannerTests.swift,
  ProjectArtifactScannerTests.swift, SimulatorScannerTests.swift, FileScanServiceTests.swift,
  FileRemoverTests.swift, FileCleanupExecutorTests.swift
Tests/DustpanTests/  AppModelTests.swift, Support/Fakes.swift, ScreenSnapshotTests.swift, __Snapshots__/
docs/superpowers/specs/2026-12-14-dustpan-design.md, README.md
```

---

### Task 1: Проверка «используется» — рабочие папки, открытые файлы, аргументы

**Files:**
- Create: `Sources/DustpanCore/Files/UsageSnapshot.swift`
- Test: `Tests/DustpanCoreTests/UsageSnapshotTests.swift`

**Interfaces:**
- Consumes: `CommandRunning`, `ToolLocator`, `withTimeout`, `parseLsofCwd`, `canonicalURL` (план 1).
- Produces:
  ```swift
  public struct UsageSnapshot: Sendable, Equatable {
    public static let everythingInUse: UsageSnapshot      // probeFailed == true
    public var paths: Set<String>                         // канонические, без завершающего "/"
    public var probeFailed: Bool
    public init(paths: Set<String>, probeFailed: Bool = false)
    public func isInUse(_ url: URL) -> Bool               // probeFailed → true; иначе путь равен url или лежит внутри (граница "/")
  }
  public protocol UsageSnapshotting: Sendable { func snapshot() async -> UsageSnapshot }
  public struct InUseProbe: UsageSnapshotting {
    public static let defaultTimeout: Duration = .seconds(20)
    public init(runner: CommandRunning, lsof: URL?, ps: URL?, timeout: Duration = defaultTimeout)
    public func snapshot() async -> UsageSnapshot
  }
  func parseLsofNames(_ data: Data) -> Set<String>        // все "n/..." поля (рабочие папки и файлы)
  func parsePsArgumentPaths(_ data: Data) -> Set<String>  // токены через пробел, начинающиеся с "/"
  ```
- Вызовы:
  - `lsof -b -n -P -F n0` — без `-d`, все дескрипторы;
  - `ps -axww -o args=`.

  Оба параллельно, общий таймаут. Нет `lsof` или `ps`, ненулевой код без вывода, таймаут — `everythingInUse`. Путь из аргументов приводится к `realpath`, если существует, иначе берётся как есть без завершающего `/`.

- [ ] **Step 1: Падающие тесты**
  - `lsofNamesIncludeFilesAndCwd`: синтетический вывод с `fcwd\0n/a/b\0`, `ftxt\0n/x/y.node\0`, `n` без `/` и путь с переводом строки → все абсолютные пути.
  - `psArgumentPaths`: строки `node /Users/u/.npm/_npx/abc/node_modules/.bin/srv --flag` и `/Applications/X.app/Contents/MacOS/X -psn` → оба пути. Токен `--root=/tmp` не берётся: токены, начинающиеся с `-`, не берутся.
  - `isInUseByBoundary`: при `paths = ["/a/bc"]` путь `/a/b` не занят; `/a/bc/d` и `/a/bc` заняты.
  - `failedProbeMeansEverythingInUse`: `lsof` = nil → `probeFailed`, `isInUse` любого пути → true.
  - `timeoutMeansEverythingInUse`: подставной runner висит дольше таймаута 0,2 с → `probeFailed`.
  - `realProbeSeesOwnOpenFile`: открыть файл во временной папке через `FileHandle`, `InUseProbe` с настоящими `lsof`/`ps` → `isInUse(папка)`. Трейт `.timeLimit(.minutes(1))`.
- [ ] **Step 2:** FAIL. **Step 3:** реализовать. **Step 4:** `swift test --filter UsageSnapshotTests` — PASS.
- [ ] **Step 5: Commit** — `git commit -m "feat: in-use check by open files, working dirs and process arguments"`

---

### Task 2: Каталог правил и модель элементов

**Files:**
- Create: `Sources/DustpanCore/Files/FileItem.swift`, `Sources/DustpanCore/Files/CleanupCatalog.swift`
- Test: `Tests/DustpanCoreTests/CleanupCatalogTests.swift`

**Interfaces:**
- Produces:
  ```swift
  public enum FileSection: String, Sendable, CaseIterable { case junk, developer }
  public enum FileGroup: String, Sendable, CaseIterable {
    // junk
    case appCaches, containerCaches, userCaches, logs, installers
    // developer
    case xcodeDerivedData, xcodeArchives, xcodeDeviceSupport, simulators, packageCaches, projectDependencies, projectJunk, projectLogs, docker
    public var section: FileSection { get }
  }
  public enum FileAction: Equatable, Sendable { case trash, truncate, simctlDelete(udid: String), none }
  public enum FileBadge: Hashable, Sendable { case inUse, recent(days: Int), keepsAppsWorking, system, irreversible, truncates }
  public struct FileItem: Identifiable, Equatable, Sendable {
    public var id: URL                 // realpath
    public var group: FileGroup
    public var title: String           // имя для строки (последний компонент, имя симулятора, "repo / node_modules")
    public var size: Int64
    public var action: FileAction
    public var allowedRoot: URL        // удаляемый путь обязан лежать строго внутри (по компонентам пути)
    public var badges: Set<FileBadge>
    public var selectable: Bool
    public var preselected: Bool
    public init(...)                   // memberwise, public
  }
  public struct DockerInfo: Equatable, Sendable { public var path: URL; public var allocatedBytes: Int64; public init(path: URL, allocatedBytes: Int64) }
  public struct FileScanReport: Equatable, Sendable {
    public var items: [FileItem]
    public var needsFullDiskAccess: Bool
    public var skipped: [URL]          // не прочитанные пути
    public var docker: DockerInfo?
    public var missingTools: [String]  // "lsof", "xcrun"…
    public init(...)
  }
  public enum HomeRuleKind: Equatable, Sendable {
    case exact(String)                 // путь от home; папка целиком — один элемент
    case children(String)              // каждый ребёнок папки — элемент
    case containerCaches               // ~/Library/Containers/*/Data/Library/Caches — по контейнеру
    case installers                    // ~/Downloads/*.dmg|*.pkg
  }
  public enum PreselectPolicy: Equatable, Sendable {
    case always, never, olderThan(days: Int), allowlist(Set<String>), exceptPrefix(String)
  }
  public struct HomeRule: Equatable, Sendable {
    public var group: FileGroup; public var kind: HomeRuleKind; public var preselect: PreselectPolicy
    public var keepsAppsWorking: Set<String>   // имена детей, которые получают .keepsAppsWorking и не отмечаются
  }
  public enum CleanupCatalog { public static let homeRules: [HomeRule] }
  ```
- Каталог (точные значения, пути от `~`):
  ```text
  developer.xcodeDerivedData   exact Library/Developer/Xcode/DerivedData                always
  developer.xcodeArchives      exact Library/Developer/Xcode/Archives                   never
  developer.xcodeDeviceSupport children Library/Developer/Xcode/iOS DeviceSupport       never   (+ watchOS/tvOS/visionOS DeviceSupport тем же правилом)
  developer.packageCaches      exact .npm/_cacache, Library/Caches/Yarn, Library/pnpm/store, Library/Caches/Homebrew,
                               .gradle/caches, Library/Caches/CocoaPods, Library/Caches/pip, .cache/pip, .cache/uv,
                               .bun/install/cache, .bundle/cache, go/pkg/mod, .cargo/registry/cache,
                               Library/Caches/ms-playwright, Library/Caches/node-gyp     always
  developer.packageCaches      children .npm/_npx                                        always   (занятые — по задаче 1)
  junk.appCaches               children Library/Caches                                   exceptPrefix("com.apple.")
  junk.userCaches              children .cache   allowlist(uv pip pre-commit node node-gyp rubocop_cache selenium puppeteer ms-playwright gh)
                               keepsAppsWorking: huggingface, codex-runtimes, torch, whisper, lm-studio, ollama
  junk.containerCaches         containerCaches                                           always
  junk.logs                    children Library/Logs                                     olderThan(14)
  junk.installers              installers                                                olderThan(14)
  ```
  Точное правило выигрывает у общего: `children` и `containerCaches` пропускают детей, чей путь совпадает с путём `exact` или лежит под ним.

- [ ] **Step 1: Падающие тесты:**
  - `catalogPinsSpecValues`: Archives и DeviceSupport — `never`; DerivedData — `always`; logs и installers — `olderThan(14)`; `huggingface` и `codex-runtimes` в `keepsAppsWorking`; ни одно `exact` правило не указывает на `.cache/huggingface`.
  - `everyGroupHasASection`: Мусор — appCaches, containerCaches, userCaches, logs, installers; остальное — Разработка.
  - `exactPathsAreUnique`: никакой путь не объявлен двумя правилами.
- [ ] **Step 2:** FAIL. **Step 3:** реализовать типы и каталог. **Step 4:** PASS.
- [ ] **Step 5: Commit** — `git commit -m "feat: cleanup catalog and file item model"`

---

### Task 3: Сканер домашней папки

**Files:**
- Create: `Sources/DustpanCore/Files/HomeScanner.swift`, `Tests/DustpanCoreTests/Support/TempHome.swift`
- Test: `Tests/DustpanCoreTests/HomeScannerTests.swift`

**Interfaces:**
- Consumes: каталог и типы задачи 2, `UsageSnapshot` (задача 1), `SizeCalculator`, `canonicalURL` (план 1).
- Produces:
  ```swift
  public struct HomeScanResult: Equatable, Sendable { public var items: [FileItem]; public var skipped: [URL]; public var needsFullDiskAccess: Bool }
  public struct HomeScanner: Sendable {
    public init(home: URL, rules: [HomeRule] = CleanupCatalog.homeRules, sizer: SizeCalculator = SizeCalculator(),
                now: @escaping @Sendable () -> Date)
    public func scan(usage: UsageSnapshot) -> HomeScanResult
  }
  ```
- Правила обхода:
  - Элемент только для существующей папки или файла, который не симлинк: `lstat`, симлинк пропускается без следования.
  - Размер — `SizeCalculator`.
  - Возраст для `olderThan`:
    - логи — самая поздняя дата изменения файла внутри;
    - установщики — `addedToDirectoryDate`, иначе дата создания.
  - `.recent(days:)` ставится, когда возраст меньше порога.
  - Занятое (`usage.isInUse`): бейдж `.inUse`, `selectable = false`, `preselected = false`.
  - `exceptPrefix`: дети с префиксом получают `.system` и не отмечаются.
  - `keepsAppsWorking`: бейдж и без отметки.
  - Пустая папка (размер 0) не показывается.
  - Нечитаемая папка правила, `EPERM`/`EACCES` → путь в `skipped`. Если она под `~/Library`, ставится `needsFullDiskAccess = true`. Отсутствующая папка — не пропуск.
  - `allowedRoot` — родительская папка элемента (для `exact` — родитель пути правила, для `children` — сама папка правила, для `installers` — `~/Downloads`).
  - `action` всегда `.trash`.
- `TempHome` (только тесты): временная папка, `make(_ relativePath:, size:, modified:)` для файлов, симлинки, `chmod` для нечитаемых.

- [ ] **Step 1: Падающие тесты** на `TempHome`:
  - `derivedDataIsOneItemPreselected`;
  - `archivesShownNotPreselected`;
  - `libraryCachesChildrenExceptApple`: `com.apple.foo` → `.system`, не отмечен; `org.example.app` → отмечен;
  - `exactRuleClaimsPath`: `Library/Caches/Homebrew` есть только в `packageCaches`, не в `appCaches`;
  - `userCachesAllowlist`: `.cache/uv` отмечен; `.cache/unknown-tool` показан без отметки; `.cache/huggingface` → `.keepsAppsWorking`, не отмечен;
  - `logsByNewestFile`: папка, в которой старый файл и один новый → `.recent`, не отмечена; полностью старая → отмечена;
  - `installersOnlyDmgPkgTopLevel`: `old.dmg` (20 дней) отмечен; `new.pkg` (3 дня) показан без отметки; `dump.sql` и `sub/x.dmg` не показаны;
  - `symlinkIsSkipped`: `Library/Caches/link` → симлинк на папку вне home — его нет среди элементов, и цель не посчитана;
  - `inUseChildNotSelectable`: `UsageSnapshot(paths: [<child>/file])` → `.inUse`, не выбирается;
  - `unreadableLibraryFolderAsksForAccess`: `chmod 000` на `Library/Caches` → в `skipped`, `needsFullDiskAccess`. Под root не работает: `#require(getuid() != 0)`;
  - `missingFoldersAreNotGaps`;
  - `emptyFolderHidden`.
- [ ] **Step 2:** FAIL. **Step 3:** реализовать. **Step 4:** PASS.
- [ ] **Step 5: Commit** — `git commit -m "feat: scan caches, logs and installers in the home folder"`

---

### Task 4: Артефакты в простаивающих проектах

**Files:**
- Create: `Sources/DustpanCore/Files/ProjectArtifactScanner.swift`
- Modify: `Sources/DustpanCore/Git/GitClient.swift`, `Sources/DustpanCore/Git/WorktreeFacts.swift`
- Test: `Tests/DustpanCoreTests/ProjectArtifactScannerTests.swift`

**Interfaces:**
- Consumes: `RepoScanner`, `GitClient.worktrees(commonGitDir:)`, `repositoryName(mainWorktree:)`, `GitFixture`, `UsageSnapshot`, `SizeCalculator`.
- Produces:
  ```swift
  extension GitClient {
    /// Самая поздняя из: дата коммита HEAD, mtime index, последняя запись reflog HEAD (вынесено из WorktreeFacts без изменения поведения).
    public func lastActivity(worktree path: URL) async throws -> Date
    /// Какие из `paths` (относительно `worktree`) git игнорирует: check-ignore --stdin -z; статус 1 = ни один.
    public func checkIgnored(_ relativePaths: [String], in worktree: URL) async throws -> Set<String>
  }
  public struct ProjectArtifactScanner: Sendable {
    public static let bigLogBytes: Int64 = 50 * 1024 * 1024
    public static let maxDepth = 4
    public init(tools: ToolLocator, runner: CommandRunning, scanner: RepoScanner = RepoScanner(),
                sizer: SizeCalculator = SizeCalculator(), staleAfterDays: Int, bigLogBytes: Int64 = bigLogBytes,
                now: @escaping @Sendable () -> Date)
    public func scan(roots: [URL], usage: UsageSnapshot) async -> (items: [FileItem], skipped: [URL], gitMissing: Bool)
  }
  ```
- Чекауты: все не `bare`, не `prunable` деревья всех репозиториев (основные и связанные). Простаивает, если:
  - `now − lastActivity ≥ staleAfterDays` суток;
  - и `!usage.isInUse(чекаут)`.

  Иначе чекаут пропускается целиком.
- Кандидаты (обход без следования по симлинкам, не заходя в `.git`, `node_modules`, `target`):
  ```text
  node_modules  (рядом package.json)            group projectDependencies  .trash  preselected
  target        (рядом Cargo.toml или pom.xml)  group projectDependencies  .trash  preselected
  node_modules/.cache, coverage, tmp/cache, test-results   group projectJunk  .trash  preselected
  log/*.log  > bigLogBytes (обычный файл)       group projectLogs  .truncate  preselected, badge .truncates
  ```
  Кандидат остаётся, только если он в `checkIgnored`. `allowedRoot` = чекаут. `title` = `"<repo> / <путь в чекауте>"`. `.cache` внутри `node_modules` элементом не делается, когда сам `node_modules` — элемент.
- Ошибка git по чекауту → путь в `skipped`. Нет git → `gitMissing`, пустой список.

- [ ] **Step 1: Падающие тесты** на `GitFixture` (простаивание — через `GIT_COMMITTER_DATE` старого коммита плюс `touch` index и reflog в прошлое; помощник в тесте):
  - `idleCheckoutOffersIgnoredArtifacts`: `.gitignore` содержит `node_modules/`, `coverage/`, `target/`, `log/*.log`. Ожидается:
    - `node_modules` с `package.json` → `projectDependencies`;
    - `coverage` → `projectJunk`;
    - `log/test.log` 2 МБ при `bigLogBytes: 1 МБ` (данные пишутся, не разреженный файл) → `.truncate`; `log/small.log` 100 КБ — не предлагается.
  - `trackedFolderIsNotOffered`: `coverage/` закоммичена → не предлагается.
  - `targetNeedsManifest`: `target/` без `Cargo.toml`/`pom.xml` → не предлагается.
  - `activeCheckoutOffersNothing`: свежий коммит → пусто.
  - `checkoutInUseOffersNothing`: `UsageSnapshot` с путём внутри чекаута → пусто.
  - `symlinkedNodeModulesSkipped`: в связанном дереве `node_modules` — симлинк на `node_modules` основного → не предлагается и не считается.
  - `cacheInsideOfferedNodeModulesNotSeparate`.
  - `lastActivityUnchangedForWorktrees`: тесты `WorktreeFactsTests` проходят без изменений.

- [ ] **Step 2:** FAIL. **Step 3:** реализовать. **Step 4:** `swift test --filter 'ProjectArtifactScanner|WorktreeFacts|GitClient'` — PASS.
- [ ] **Step 5: Commit** — `git commit -m "feat: offer ignored build artifacts in idle checkouts"`

---

### Task 5: Симуляторы

**Files:**
- Create: `Sources/DustpanCore/Files/SimulatorScanner.swift`
- Test: `Tests/DustpanCoreTests/SimulatorScannerTests.swift`

**Interfaces:**
- Produces:
  ```swift
  public struct SimulatorDevice: Equatable, Sendable { public var udid: String; public var name: String; public var runtime: String; public var dataPath: URL; public var isAvailable: Bool }
  func parseSimctlDevices(_ data: Data) throws -> [SimulatorDevice]     // {"devices": {"<runtime id>": [{udid,name,dataPath,isAvailable,...}]}}
  public struct SimulatorClient: Sendable {
    public init(runner: CommandRunning, xcrun: URL?)
    public func devices() async throws -> [SimulatorDevice]           // xcrun simctl list devices -j
    public func delete(udid: String) async throws                     // xcrun simctl delete <udid>; udid — только [0-9A-F-]{36}
  }
  public struct SimulatorScanner: Sendable {
    public init(client: SimulatorClient, sizer: SizeCalculator = SizeCalculator())
    public func scan(usage: UsageSnapshot) async -> (items: [FileItem], missingTool: Bool)
  }
  ```
- Элемент — только для недоступных устройств:
  - `id` = `realpath(dataPath)`;
  - `group .simulators`, `action .simctlDelete(udid:)`;
  - `badges [.irreversible]`, отмечен заранее;
  - `title` = `"<name> · <runtime short>"`;
  - `allowedRoot` = `~/Library/Developer/CoreSimulator/Devices`, а `dataPath` вне него — не предлагается;
  - занятый — `.inUse`.

  `udid`, не проходящий проверку формата, отбрасывается. Нет `xcrun` или ошибка → `missingTool`, пусто.

- [ ] **Step 1: Падающие тесты** (подставной runner с JSON-фикстурой — синтетические udid):
  - `onlyUnavailableOffered`;
  - `badUdidRejected` (`"--all"`, пустой) — `delete` бросает, не запуская процесс;
  - `dataPathOutsideRootNotOffered`;
  - `parseRealShape` — фикстура в форме реального вывода Xcode 27 с полями `dataPath`, `dataPathSize`, `logPath`, `isAvailable`, `availabilityError`;
  - `deleteRunsExactlyOneUdid` — аргументы `["simctl", "delete", "<udid>"]`.
- [ ] **Step 2:** FAIL. **Step 3:** реализовать. **Step 4:** PASS.
- [ ] **Step 5: Commit** — `git commit -m "feat: offer unavailable simulators for deletion by udid"`

---

### Task 6: Сканирование разделов целиком и Docker

**Files:**
- Create: `Sources/DustpanCore/Files/FileScanService.swift`
- Test: `Tests/DustpanCoreTests/FileScanServiceTests.swift`

**Interfaces:**
- Consumes: задачи 1–5 (`DockerInfo` — из задачи 2).
- Produces:
  ```swift
  public struct FileScanService: Sendable {
    public init(home: URL, usage: any UsageSnapshotting, homeScanner: HomeScanner,
                projects: ProjectArtifactScanner, simulators: SimulatorScanner)
    public func scan(roots: [URL]) async -> FileScanReport
  }
  ```
- Последовательность:
  1. Один `UsageSnapshot` на всё сканирование.
  2. Потом параллельно: дом, проекты, симуляторы.
  3. Docker: `<home>/Library/Containers/com.docker.docker/Data/vms/0/data/Docker.raw`, если файл существует — `allocatedBytes` через `SizeCalculator`, не длина файла.
  4. Элементы: по разделу, затем по группе в порядке `FileGroup.allCases`, затем по размеру по убыванию.
  5. Проверка «используется» не удалась → у всех элементов `selectable = false`, `preselected = false`, бейдж `.inUse`, а в `missingTools` — `"lsof"` или `"ps"`.

- [ ] **Step 1: Падающие тесты** (временный home, `GitFixture` как корень, подставной `SimulatorClient` runner, подставной `UsageSnapshotting`):
  - `combinesAllSources` — элементы всех трёх источников в нужном порядке;
  - `dockerShownByAllocatedSize` — разреженный файл 1 ГБ длины с 4 КБ данных → `allocatedBytes` ≤ 1 МБ;
  - `failedUsageProbeSelectsNothing`.
- [ ] **Step 2:** FAIL. **Step 3:** реализовать. **Step 4:** PASS.
- [ ] **Step 5: Commit** — `git commit -m "feat: scan junk and developer sections together"`

---

### Task 7: Удаление с повторной проверкой

**Files:**
- Create: `Sources/DustpanCore/Files/FileRemover.swift`, `Sources/DustpanCore/Files/FileCleanupExecutor.swift`
- Test: `Tests/DustpanCoreTests/FileRemoverTests.swift`, `FileCleanupExecutorTests.swift`

**Interfaces:**
- Consumes: задачи 1–6, `Trashing`, `TestTrash`, `FreeSpace`.
- Produces:
  ```swift
  public enum FileFailure: Equatable, Sendable { case inUse, gone, changed, outsideRoot, notAllowed, trashFailed(String), truncateFailed(String), simulatorFailed(String?), simulatorNotFreed }
  public struct FileOutcome: Equatable, Sendable { public var trashedTo: URL?; public var freedByTruncate: Int64 }
  public struct FileRemover: Sendable {
    public init(trash: Trashing, simulators: SimulatorClient)
    public func remove(_ item: FileItem, usage: UsageSnapshot) async throws -> FileOutcome
  }
  public struct FileCleanupResult: Equatable, Sendable { public var id: URL; public var title: String; public var outcome: FileOutcome?; public var error: FileFailure?; public var skippedAsNested: Bool }
  public struct FileCleanupReport: Equatable, Sendable { public var results: [FileCleanupResult]; public var freeBefore: Int64; public var freeAfter: Int64; public var trashedBytes: Int64 }
  public struct FileCleanupExecutor: Sendable {
    public init(remover: FileRemover, usage: any UsageSnapshotting, freeSpaceAt: URL)
    /// `alsoRemoved` — пути, которые в этой же очистке уходят целиком (выбранные деревья Worktree): элементы внутри них пропускаются как вложенные.
    public func clean(_ items: [FileItem], alsoRemoved: [URL]) async -> FileCleanupReport
  }
  public func withoutNested(_ paths: [URL]) -> [URL]   // оставляет только самые внешние, граница по компонентам
  ```
- `remove` по шагам; ошибка — без действия:
  ```text
  1. !item.selectable или action == .none                               → notAllowed
  2. lstat(id): нет → gone; симлинк или тип сменился (папка/файл)        → changed
  3. realpath(id) != id                                                 → changed
     id не лежит строго внутри allowedRoot (по компонентам пути)        → outsideRoot
  4. usage.isInUse(id)                                                  → inUse
  5. .trash:     trash.trash(id)           (ошибка → trashFailed)
     .truncate:  open(O_WRONLY|O_NOFOLLOW) + ftruncate(0), файл должен быть обычным (ошибка → truncateFailed); размер до — в freedByTruncate
     .simctlDelete(udid): simulators.delete(udid); затем dataPath должен исчезнуть, иначе simulatorNotFreed
  ```
- Исполнитель:
  1. меряет место;
  2. снимает один свежий `UsageSnapshot`;
  3. строит объединение «самых внешних» из выбранных путей и `alsoRemoved`;
  4. пропускает элементы внутри другого выбранного элемента или внутри `alsoRemoved` (`skippedAsNested = true`, без ошибки);
  5. остальные удаляет по одному, ошибка элемента не останавливает остальные;
  6. меряет место после. Неизмеренная сторона считается неизменной, как в плане 1.

- [ ] **Step 1: Падающие тесты** (`TestTrash`, временный home, подставной `SimulatorClient`):
  - `trashesSelectedFolder`;
  - `truncatesBigLogKeepsFile` — файл существует, размер 0;
  - `truncateRefusesSymlink` — `log/x.log` подменён симлинком на файл вне чекаута → `changed`, цель цела;
  - `replacedBySymlinkIsRefused` — папку после сканирования заменили симлинком → `changed`, цель не тронута;
  - `outsideRootRefused`;
  - `inUseAtCleanRefused` — свежий снимок с путём внутри → `inUse`;
  - `goneIsReported`;
  - `nestedInsideSelectedSkipped` — выбраны `proj/node_modules` и `proj/node_modules/.cache` → удалён только внешний, второй `skippedAsNested`;
  - `insideRemovedWorktreeSkipped` — `alsoRemoved = [proj]`;
  - `simulatorDeletedAndVerified`, `simulatorStillPresentIsNotFreed`;
  - `failureDoesNotStopOthers`;
  - `trashedBytesCountsOnlyTrash` (обнуление и `simctl` — не Корзина).
- [ ] **Step 2:** FAIL. **Step 3:** реализовать. **Step 4:** PASS.
- [ ] **Step 5: Commit** — `git commit -m "feat: remove files with re-check: trash, truncate, simctl"`

---

### Task 8: Карточки Мусор и Разработка в окне

**Files:**
- Create: `Sources/Dustpan/Views/FileCardView.swift`, `Sources/Dustpan/Views/FileGroupRowView.swift`
- Modify: `AppServices.swift`, `AppModel.swift`, `DustpanApp.swift`, `Views/ConfirmCleanSheet.swift`, `Views/CleanupResultView.swift`, `Resources/Localizable.xcstrings`
- Test: `Tests/DustpanTests/AppModelTests.swift`, `Support/Fakes.swift`, `ScreenSnapshotTests.swift`, `__Snapshots__/`

**Interfaces:**
- Consumes: `FileScanService`, `FileCleanupExecutor`, `FileScanReport`, `FileItem` и др. (задачи 1–7).
- Produces (цель `Dustpan`):
  ```swift
  protocol FileScanning: Sendable { func scan(roots: [URL]) async -> FileScanReport }
  protocol FileCleaning: Sendable { func clean(_ items: [FileItem], alsoRemoved: [URL]) async -> FileCleanupReport }
  struct LiveFileScanner: FileScanning     // home = .homeDirectory; staleAfterDays из настроек
  struct LiveFileCleaner: FileCleaning     // FileManagerTrash, InUseProbe
  ```
  В `AppModel`:
  - новые свойства: `fileReport: FileScanReport?`, `fileSelection: Set<URL>`, `pendingFiles: [FileItem]`;
  - функции: `toggleFile(_:)`, `toggleGroup(_ group: FileGroup)` (все выбираемые элементы группы: если выбраны все — снять, иначе выбрать);
  - `CleanupSummary` получает `files: FileCleanupReport?`;
  - `init` получает `fileScanner:` и `fileCleaner:` с живыми значениями по умолчанию.
- Поведение:
  - **Сканирование:** три сканирования параллельно; предвыбор — `preselected`.
  - **Итоги:** `selectedBytes`, `freeableBytes` и `foundBytes` складывают все разделы. Вложенное считается один раз по всем выбранным путям сразу (деревья, файлы) через `withoutNested`. Базы не пути, складываются отдельно.
  - **Подтверждение:** окно нужно, если выбраны базы, деревья с `requiresConfirmation` или симуляторы. Секция «Симуляторы удаляются безвозвратно» — со списком и размерами; фиксированная строка «N сред симуляторов будут удалены безвозвратно» — вне прокрутки, как строка о базах. Если выбраны логи на обнуление, добавляется строка «N логов будут обнулены». Если выбраны только файлы в Корзину, окно не открывается: Корзина обратима.
  - **Порядок:** базы → файлы (`alsoRemoved` = выбранные деревья, которые уходят в Корзину) → деревья. `CleanupSummary` меряет место до первого и после последнего.
  - **Карточки** в порядке спеки: Мусор, Разработка, Worktree, Базы.

    Внутри карточки строки-группы:
    - иконка, название группы, «N выбрано из M», размер, галочка группы (смешанное состояние — `.mixed`);
    - раскрытие показывает элементы с галочками и бейджами.

    Строки без кнопок:
    - Docker — отдельная строка Разработки без галочки: «Docker.raw занимает N. Освободить: `docker system prune`»;
    - заметки «Нужен полный доступ к диску — [Открыть настройки]», «Пропущено: N папок», «Не найдено: xcrun»;
    - при `probeFailed`: «Не удалось проверить, что программы ничего не держат открытым — ничего не отмечено».
  - **Итог:** число убранного в Корзину, «обнулено N логов», «удалено N сред симуляторов», ошибки по элементам с локализованной причиной на каждый `FileFailure`.
- Строки (en + ru, с множественным числом):
  - названия разделов и групп: `Junk`, `Development`, `App caches`, `Container caches`, `User caches`, `Logs`, `Installers`, `Xcode DerivedData`, `Xcode Archives`, `Device Support`, `Simulators`, `Package caches`, `Project dependencies`, `Project junk`, `Project logs`;
  - бейджи: `in use`, `recent`, `apps need it`, `system`, `irreversible`, `will be emptied`;
  - заметки: `Full Disk Access needed to see everything`, `Open Settings`, `%lld folders skipped`, `%@ not found`, `Docker.raw takes %@. To free it: docker system prune`, `Could not check what programs keep open — nothing selected`;
  - подтверждение: `%lld simulators will be deleted permanently`, `%lld logs will be emptied`;
  - итог: `%lld items moved to the Trash`, `%lld logs emptied`, `%lld simulators deleted`, `Could not remove %@: %@`, причины.
- [ ] **Step 1: Падающие тесты** `AppModelTests` с подставными `FileScanning`/`FileCleaning`:
  - `scanRunsThreeSectionsAndPreselects`;
  - `groupToggleSelectsAllSelectable` (занятые не выбираются);
  - `nestedAcrossSectionsCountedOnce` (дерево + его `node_modules`);
  - `trashOnlySelectionCleansWithoutSheet`;
  - `simulatorsAskToConfirm`;
  - `orderDatabasesFilesWorktrees` — журнал вызовов, `alsoRemoved` содержит выбранное дерево;
  - `rescanKeepsFileSelection`.
- [ ] **Step 2:** FAIL. **Step 3:** реализовать. **Step 4:** `swift test`, `scripts/check-localization.sh` — PASS.
- [ ] **Step 5: Снимки** (light/dark × en/ru): `results-junk-dev` (группы свёрнуты и одна раскрыта, Docker, заметка о доступе), `confirm-sheet-simulators`, `result-files`. Записать с `DUSTPAN_RECORD_SNAPSHOTS=1`, открыть каждую PNG и проверить глазами; изменившиеся старые снимки перечислить в отчёте.
- [ ] **Step 6: Commit** — `git commit -m "feat: Junk and Development cards with groups, confirmation and result"`
- Проверку живого приложения делает ведущий после ревью:
  - сканирование настоящей домашней папки — только просмотр, без очистки;
  - очистка — только на синтетическом простаивающем проекте в `DUSTPAN_ROOTS`.

---

### Task 9: Спека, README, итоговая проверка

**Files:**
- Modify: `docs/superpowers/specs/2026-12-14-dustpan-design.md`, `README.md`

- [ ] **Step 1:** В спеке:
  - Раздел «Что отмечено заранее в Мусоре и Разработке» и пункт «Что остаётся строителю» про список путей переписать по реализованному: каталог задачи 2, решения 1–12 этого плана с пометкой *(решение агента, уточнено при реализации)*.
  - В «Общие» уточнить «Занятое не трогать» (рабочая папка, открытые файлы, аргументы процессов; сбой проверки — всё занято).
- [ ] **Step 2:** README: возможности (Мусор, Разработка), что dustpan просит полный доступ к диску и зачем.
- [ ] **Step 3:** Полная проверка:
  - `swift build`;
  - `DUSTPAN_REQUIRE_POSTGRES=1 swift test --enable-code-coverage`;
  - `scripts/check-localization.sh`;
  - `scripts/coverage.sh` — пороги 95/85;
  - `scripts/bundle-app.sh`, `scripts/smoke-launch.sh`.
- [ ] **Step 4: Commit** — `git commit -m "docs: junk and developer rules as implemented"`
