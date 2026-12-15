# dustpan, план 4: раздел «Приложения» — план реализации

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** dustpan показывает установленные приложения с размером, датой последнего открытия и их файлами в `~/Library`. Выбранное приложение уходит в Корзину через Finder (`NSWorkspace.recycle`, он сам спросит пароль администратора) вместе с выбранными «хвостами». Запущенное приложение сначала просим закрыть.

**Architecture:** Новая папка `Sources/DustpanCore/Apps/`:

- **Чтение пакета** `AppBundleReader`: `Info.plist` и идентификаторы встроенных расширений и помощников.
- **Сопоставление хвостов** `LeftoverMatcher`: чистая функция от листинга папок `~/Library` и известных приложений к кандидатам. Только точные имена: по идентификаторам и, осторожнее, по имени приложения.
- **Сканер** `AppScanner`: корни `/Applications` и `~/Applications`, исключения, размеры, «используется» и «запущено».
- **Удаление** `AppRemover` и `AppCleanupExecutor`: пакет — повторная проверка и затем Корзина через протокол `AppRecycling`. Хвосты идут через существующий `FileRemover` и только после того, как сам пакет ушёл в Корзину.

AppKit (`NSWorkspace`, `NSRunningApplication`, иконки, Spotlight) живёт только в цели `Dustpan`, за протоколами из ядра. `AppModel` получает четвёртую выборку и карточку «Приложения» между Разработкой и Worktree.

**Tech Stack:** Swift 6.4 (Xcode 27.2), SwiftUI, AppKit (только цель `Dustpan`), Swift Testing, SwiftPM. Сторонних зависимостей нет.

**Spec:** `docs/superpowers/specs/2026-12-14-dustpan-design.md`:
- цель 4;
- «Правила безопасности → Общие»: Корзина, «занятое не трогать», «цель удаления — сам объект», `NSWorkspace.recycle`, «запущенное просим закрыть», «не удаляет себя и системные из `/System`»;
- «Честная цифра места» (вложенное не дважды);
- «Экран»: Приложения — отдельный режим карточки, выбор показывает хвосты.

**Ветка:** `plan-4-apps` от `plan-3-junk-caches`: план 4 использует `UsageSnapshot`, `FileRemover`, `FileItem` и `outermostTotal` из плана 3, а PR #3 ещё не влит. После мержа PR #3 ветку переносят на `main` (`git rebase --onto main plan-3-junk-caches plan-4-apps`). Push и PR — по команде автора, мерж — только автор.

## Global Constraints

- Всё из Global Constraints планов 1–3 действует:
  - macOS 14, Swift 6 strict concurrency, без зависимостей;
  - `Process` без шелла;
  - строки только через `Localizable.xcstrings` (en + ru, множественное число) с `bundle: .module`;
  - только синтетические имена в тестах и примерах;
  - тесты не трогают настоящую Корзину, настоящую домашнюю папку и настоящий `/Applications`.
- **Тесты никогда не вызывают** `NSWorkspace.recycle`, `NSRunningApplication.terminate` и не читают список запущенных приложений: всё это идёт через протоколы с подставными реализациями.
- Программа ничего не удаляет сама. **Приложения не отмечаются заранее никогда**: удалить программу решает только пользователь.
- Пакет приложения — только `NSWorkspace.recycle` (Корзина), хвосты — только Корзина через `FileRemover`. Окна «необратимо» для приложений нет: всё обратимо.
- **Занятое не трогать.** Пакет и хвост «используются» по общему снимку плана 3 (`UsageSnapshot`). Запущенное приложение выбрать нельзя. Если снимок не удался, ничего не выбирается.
- **Цель удаления — сам объект.** Перед действием путь приводится к `realpath`, должен совпасть с показанным и лежать строго внутри своего корня. Симлинк не удаляется и не считается.
- dustpan не показывает себя (`io.github.arshev.dustpan` или путь `Bundle.main`) и ничего с тома только для чтения (запечатанный системный том, `/System/Applications`). `/Applications/Safari.app` — симлинк в системный том, его отсекает ruling 1.
- Сеть не используется.

## Решения строителя (rulings)

1. **Где искать приложения.** Только верхний уровень `/Applications` и `~/Applications`, только папки `*.app`, которые:
   - не симлинки, и между корнем и пакетом нет симлинка (канонический путь равен лексическому, как R3 плана 3);
   - лежат на томе, доступном на запись (`volumeIsReadOnlyKey == false`).

   В подпапки (`/Applications/Adobe …/`) не заходим: у таких наборов свой деинсталлятор, и удаление одного `.app` их ломает. Цена: приложения в подпапках не предлагаются.
2. **Не показываются:**
   - dustpan сам;
   - пакеты без `Contents/Info.plist`, которое читается как словарь;
   - всё с тома только для чтения.

   Приложения Apple на томе с записью (GarageBand, Pages, Xcode) показываются и удаляются как любые.
3. **Идентификаторы приложения** — `CFBundleIdentifier` пакета плюс идентификаторы встроенных пакетов на один уровень:
   - `Contents/PlugIns/*.appex`;
   - `Contents/Library/LoginItems/*.app`;
   - `Contents/Library/LaunchServices/*` — имя файла помощника и есть его идентификатор, `Info.plist` не читается;
   - `Contents/XPCServices/*.xpc`.

   Совпадение по префиксу `B.` не используется: чужое приложение `com.vendor.app.pro` попало бы в хвосты `com.vendor.app`. Встроенные идентификаторы точны.
4. **Хвосты по идентификатору** (`I` — любой из идентификаторов п. 3) в `~/Library`, отмечены вместе с приложением:
   - `Application Support/I`, `Caches/I`, `Logs/I`, `HTTPStorages/I`, `HTTPStorages/I.binarycookies`, `WebKit/I`, `Cookies/I.binarycookies`;
   - `Containers/I`, `Application Scripts/I`;
   - `Preferences/I.plist`, `Preferences/ByHost/I.<любое>.plist`;
   - `Saved Application State/I.savedState`.

   Сравнение имён — как видит нечувствительный к регистру APFS: та же свёртка, что R4 плана 3 (`NFD(fold(NFD))`); идентификаторы бывают `com.Vendor.App`, а папка — `com.vendor.app`.
5. **Хвосты по имени** `N` — имя файла пакета без `.app` и `CFBundleName`, длиной от 3 символов: `Application Support/N`, `Caches/N`, `Logs/N`. Отмечены, только если это имя не принадлежит другому приложению. Чужим считается любое приложение верхнего уровня `/Applications`, `~/Applications` и `/System/Applications`, включая исключённые из списка. Иначе строка показывается без отметки с пометкой «может принадлежать другому приложению». Цена: хвосты двух приложений с одинаковым именем не отмечаются.
6. **Показываются без отметки** (пометка «может быть общим»):
   - `Group Containers/X`, где `X` равно `group.I` или `<префикс>.I`; префикс — 10 символов `A–Z0–9`, идентификатор команды;
   - `LaunchAgents/I.plist`.

   Общие контейнеры групп делят приложения одного разработчика, а агент входа может быть загружен: удаление файла его не выгружает до выхода из системы.
7. **Хвосты вне `~/Library`** (`~/.vscode`, `~/.config/…`) не ищутся: имена там не связаны с идентификатором. Цена: часть хвостов остаётся.
8. **Хвосты уже удалённых приложений** («сироты» в `~/Library`) — не в этом плане.
9. **Запущено.** Приложение запущено, если в `RunningAppsListing` есть процесс с тем же каноническим `bundleURL` или с тем же `CFBundleIdentifier`. Такое приложение нельзя выбрать. У строки — кнопка «Закрыть»: вежливый `terminate()`, затем повторное сканирование. `forceTerminate` не используется никогда. Независимо от этого пакет и хвост проверяются по `UsageSnapshot`: помощник из пакета или открытый файл хвоста тоже делают объект «используется».
10. **Выбор.** Галочка приложения выбирает пакет и отмеченные хвосты (п. 4 и п. 5 без чужого имени). Остальные хвосты выбираются своей галочкой. Галочки хвостов доступны, только когда выбрано приложение. Снятие галочки приложения снимает и его хвосты: хвосты без приложения не удаляются (п. 11).
11. **Порядок для одного приложения:** сначала пакет, потом его выбранные хвосты. Если пакет не ушёл в Корзину, хвосты не трогаются: результат «приложение не удалено — его файлы оставлены». Иначе пользователь, отменивший запрос пароля, остался бы с приложением без настроек.
12. **Повторная проверка пакета** перед `recycle` (свежий снимок и свежий список запущенных):
    - `lstat` — папка, не симлинк;
    - `realpath` равен показанному;
    - родитель — ровно тот корень, где пакет был найден;
    - `CFBundleIdentifier` пакета прежний;
    - не используется, не запущен.

    Любое расхождение — отказ, без `recycle`.
13. **Пересечение с Мусором.** `~/Library/Caches/I` — одновременно элемент группы «Кэши приложений» и хвост. Порядок очистки: базы → файлы → приложения → деревья. Хвост, путь которого уже ушёл в Корзину на шаге файлов (или лежит внутри такого), не удаляется отдельно и не считается ошибкой: «ушёл вместе с Мусором», как вложенные в плане 3. В итогах вложенное считается один раз: пакеты и хвосты идут в тот же `outermostTotal`, что файлы и деревья.
14. **Цифры в шапке.** Приложения не входят ни в «найдено», ни в «можно освободить до»: иначе одна установленная Xcode обещает 10+ ГБ уборки. Они входят только в «Очистить N» — по выбранному. Карточка показывает «N приложений» и, если что-то выбрано, размер выбранного.
15. **Дата последнего открытия** — `kMDItemLastUsedDate` из Spotlight через протокол `LastUsedReading`. Только показ: «открывалось 40 дн. назад», «не открывалось». Spotlight бывает выключен, тогда даты нет. На отметку дата не влияет.
16. **Пароль администратора.** Если родитель пакета недоступен на запись текущему пользователю (`access(W_OK)`), у строки пометка «попросит пароль». Finder спросит сам. Отмена запроса — ошибка пакета (п. 11), не падение.
17. **Сортировка** — по размеру пакета с хвостами, по убыванию, затем по имени.

## Review Focus

1. **Два приложения с одинаковым именем** (или имя приложения совпадает с папкой другого) — хвост по имени не отмечается. Тест: `LeftoverMatcherTests.nameClaimedByAnotherAppIsNotPreselected` (задача 2).
2. **Приложение подменили между сканированием и очисткой** (другой `CFBundleIdentifier` по тому же пути, пакет заменён симлинком, папка корня заменена симлинком) — отказ без `recycle`. Тесты `AppRemoverTests.replacedBundleIsRefused`, `symlinkedBundleIsRefused`, `symlinkedRootIsRefused` (задача 4).
3. **Приложение запустили после сканирования** — отказ «запущено», хвосты не тронуты. Тест `AppRemoverTests.launchedAfterScanIsRefused` (задача 4).
4. **Отмена запроса пароля / ошибка `recycle`** — хвосты не тронуты. Тест `AppCleanupExecutorTests.recycleFailureKeepsLeftovers` (задача 4).
5. **Хвост выбран и в Мусоре** — удаляется один раз, считается один раз, без ошибки. Тесты `AppCleanupExecutorTests.leftoverAlreadyTrashedByFilesIsSkipped` (задача 4) и `AppModelTests.appLeftoverAndJunkCountedOnce` (задача 5).

## Файлы

```
Sources/DustpanCore/Apps/
  AppItem.swift              — AppItem, AppLeftover, AppScanReport, AppBadge
  AppBundleReader.swift      — Info.plist, встроенные идентификаторы
  LeftoverMatcher.swift      — кандидаты в ~/Library по идентификаторам и имени
  AppScanner.swift           — корни, исключения, размеры, запущено/используется
  AppRemover.swift           — повторная проверка, AppRecycling, хвосты через FileRemover
  AppCleanupExecutor.swift   — порядок, вложенное, отчёт
Sources/DustpanCore/Files/FileItem.swift   — FileSection.apps, FileGroup.appLeftovers
Sources/Dustpan/
  AppServices.swift          — LiveAppScanner, LiveAppCleaner, WorkspaceRecycler, WorkspaceRunningApps,
                               SpotlightLastUsed, quit
  AppModel.swift             — appReport, appSelection, порядок очистки, итоги
  DustpanApp.swift           — карточка между Разработкой и Worktree
  Views/AppsCardView.swift, Views/AppRowView.swift
  Views/CleanupResultView.swift, Resources/Localizable.xcstrings
Tests/DustpanCoreTests/
  AppBundleReaderTests.swift, LeftoverMatcherTests.swift, AppScannerTests.swift,
  AppRemoverTests.swift, AppCleanupExecutorTests.swift
  Support/AppFixture.swift   — синтетические пакеты .app во временной папке
Tests/DustpanTests/AppModelTests.swift, Support/Fakes.swift, ScreenSnapshotTests.swift, __Snapshots__/
```

---

### Task 1: Модель и чтение пакета

**Files:**
- Create: `Sources/DustpanCore/Apps/AppItem.swift`, `Sources/DustpanCore/Apps/AppBundleReader.swift`, `Tests/DustpanCoreTests/Support/AppFixture.swift`
- Modify: `Sources/DustpanCore/Files/FileItem.swift`
- Test: `Tests/DustpanCoreTests/AppBundleReaderTests.swift`

**Interfaces:**
- Consumes: `FileItem`, `FileBadge`, `FileAction` (план 3).
- Produces:
  ```swift
  // FileItem.swift
  public enum FileSection { case junk, developer, apps }
  public enum FileGroup { …; case appLeftovers }   // section == .apps

  public struct AppBundleInfo: Equatable, Sendable {
      public var bundleID: String?          // CFBundleIdentifier
      public var name: String               // CFBundleDisplayName ?? CFBundleName ?? имя файла без .app
      public var bundleName: String?        // CFBundleName
      public var fileName: String           // имя папки без .app
      public var version: String?           // CFBundleShortVersionString
      public var embeddedIDs: [String]      // п. 3 rulings, без повторов, в порядке обхода
  }
  public enum AppBundleReader {
      /// nil, если Contents/Info.plist нет, не обычный файл или не словарь.
      public static func read(_ app: URL) -> AppBundleInfo?
  }

  public enum AppBadge: Hashable, Sendable { case running, inUse, needsAdmin }
  public enum LeftoverBadge: Hashable, Sendable { case mayBeShared, nameMayBelongToAnotherApp }

  public struct AppLeftover: Identifiable, Equatable, Sendable {
      public var item: FileItem             // group .appLeftovers, action .trash, allowedRoot = ~/Library (канонический)
      public var badges: Set<LeftoverBadge>
      public var preselected: Bool          // выбирается вместе с приложением
      public var id: URL { item.id }
  }
  public struct AppItem: Identifiable, Equatable, Sendable {
      public var id: URL                    // realpath пакета
      public var root: URL                  // корень, где найден (канонический)
      public var info: AppBundleInfo
      public var bundleSize: Int64
      public var leftovers: [AppLeftover]
      public var lastUsed: Date?
      public var badges: Set<AppBadge>
      public var selectable: Bool           // false: запущено, используется, снимок не удался
      public var totalSize: Int64           // bundleSize + выбираемые хвосты
  }
  public struct AppScanReport: Equatable, Sendable {
      public var items: [AppItem]
      public var skipped: [URL]             // нечитаемые корни и пакеты
      public var probeFailed: Bool
  }
  ```
- Встроенные пакеты читаются без следования по симлинкам: симлинк в `PlugIns` пропускается. Плохой `Info.plist` встроенного пакета пропускается молча.

- [ ] **Step 1: Фикстура** `AppFixture.makeApp(in: URL, fileName: String, bundleID: String?, name: String?, version: String?, plugins: [String] = [], loginItems: [String] = [], launchServices: [String] = [], xpc: [String] = [], payloadBytes: Int = 0) throws -> URL` — синтетический пакет: `Contents/Info.plist` (XML), встроенные пакеты со своими `Info.plist`, файл-заполнитель нужного размера в `Contents/MacOS/`.
- [ ] **Step 2: Падающие тесты** `AppBundleReaderTests`:
  - `readsIdentifierNameAndVersion` — `com.example.sample`, `Sample`, `1.2`;
  - `nameFallsBackToBundleNameThenFileName`;
  - `collectsEmbeddedIdentifiers` — плагин, помощник входа, `LaunchServices/com.example.sample.helper`, xpc; порядок и без повторов;
  - `missingOrBrokenInfoPlistGivesNil` — нет файла, не словарь, `Info.plist` — симлинк;
  - `symlinkedPluginIsIgnored`;
  - `brokenEmbeddedPlistIsSkipped`.
- [ ] **Step 3:** `swift test --filter AppBundleReaderTests` — FAIL (нет типов).
- [ ] **Step 4:** реализовать. `FileGroup.appLeftovers` никогда не выдаёт `FileScanService`; исправить все `switch` по `FileSection`/`FileGroup`. `FileCardView` раздел `.apps` не показывает.
- [ ] **Step 5:** `swift test` — PASS (весь набор: новые случаи `switch` не сломали старые снимки).
- [ ] **Step 6: Commit** — `git commit -m "feat: app model and bundle reader"`

---

### Task 2: Сопоставление хвостов

**Files:**
- Create: `Sources/DustpanCore/Apps/LeftoverMatcher.swift`
- Test: `Tests/DustpanCoreTests/LeftoverMatcherTests.swift`

**Interfaces:**
- Consumes: `AppBundleInfo`, `LeftoverBadge`; свёртка имён R4 плана 3 — `ProjectArtifactScanner.folded(_:)`: перенести её в общую `func apfsFolded(_ name: String) -> String` в `Files/` и вызывать оттуда в обоих местах.
- Produces:
  ```swift
  public struct LeftoverCandidate: Equatable, Sendable {
      public var relativePath: String          // от ~/Library: "Caches/com.example.sample"
      public var preselected: Bool
      public var badges: Set<LeftoverBadge>
  }
  public struct LibraryListing: Sendable {
      /// Имена записей (не рекурсивно) в папках ~/Library, которые читает матчер; отсутствующая папка — пустой список.
      public var entries: [String: [String]]   // ключ — "Caches", "Preferences", "Preferences/ByHost", …
  }
  public enum LeftoverMatcher {
      /// `otherNames` — имена (файл без .app и CFBundleName) всех ДРУГИХ приложений из /Applications,
      /// ~/Applications и /System/Applications, включая исключённые из списка.
      public static func candidates(for app: AppBundleInfo, in listing: LibraryListing,
                                    otherNames: Set<String>) -> [LeftoverCandidate]
  }
  ```
- Правила — rulings 4–6, точными именами. Результат упорядочен по `relativePath`, без повторов (одна запись, совпавшая и по идентификатору, и по имени, — один кандидат с отметкой по идентификатору).

- [ ] **Step 1: Падающие тесты** `LeftoverMatcherTests` (все имена синтетические):
  - `matchesEveryIdentifierLocation` — для `com.example.sample` находит все места п. 4, включая `Preferences/ByHost/com.example.sample.0A1B2C3D.plist`, всё `preselected`;
  - `embeddedIdentifiersMatchToo` — `Containers/com.example.sample.share` от плагина;
  - `prefixOfAnotherIdentifierDoesNotMatch` — `Caches/com.example.sample.pro` не кандидат;
  - `caseAndNormalizationFolded` — `Caches/COM.Example.Sample` совпадает; имя в NFC и NFD совпадает;
  - `nameMatchesOnlyThreeFolders` — `Application Support/Sample`, `Caches/Sample`, `Logs/Sample`; `Preferences/Sample.plist` не кандидат;
  - `nameClaimedByAnotherAppIsNotPreselected` — `otherNames` содержит `sample`: кандидат есть, не отмечен, бейдж `nameMayBelongToAnotherApp`;
  - `shortNameIsIgnored` — имя `Go` хвостов по имени не даёт;
  - `groupContainersAndLaunchAgentsShownNotPreselected` — `Group Containers/ABCDE12345.com.example.sample`, `Group Containers/group.com.example.sample`, `LaunchAgents/com.example.sample.plist`: не отмечены, `mayBeShared`; `Group Containers/abc.com.example.sample` (не 10 символов `A–Z0–9`) — не кандидат;
  - `noBundleIDGivesOnlyNameMatches`;
  - `sameEntryByIdAndNameIsOneCandidate`.
- [ ] **Step 2:** FAIL. **Step 3:** реализовать. **Step 4:** `swift test --filter LeftoverMatcherTests` — PASS.
- [ ] **Step 5: Commit** — `git commit -m "feat: match app leftovers in Library by exact identifiers and names"`

---

### Task 3: Сканер приложений

**Files:**
- Create: `Sources/DustpanCore/Apps/AppScanner.swift`
- Test: `Tests/DustpanCoreTests/AppScannerTests.swift`

**Interfaces:**
- Consumes: `AppBundleReader`, `LeftoverMatcher`, `UsageSnapshot`, `SizeCalculator`, `canonicalURL`, `isStrictlyInside`.
- Produces:
  ```swift
  public struct RunningApp: Equatable, Sendable {
      public var bundleURL: URL?
      public var bundleID: String?
      public var processID: Int32
  }
  public protocol RunningAppsListing: Sendable { func running() async -> [RunningApp] }
  public protocol LastUsedReading: Sendable { func lastUsed(_ app: URL) -> Date? }

  public struct AppScanner: Sendable {
      public init(roots: [URL],                 // [/Applications, ~/Applications]
                  otherAppRoots: [URL],         // + /System/Applications: только для имён (п. 5)
                  library: URL,                 // ~/Library
                  excludedBundleIDs: Set<String>, excludedPaths: Set<URL>,   // dustpan сам
                  isReadOnlyVolume: @Sendable (URL) -> Bool,
                  running: any RunningAppsListing, lastUsed: any LastUsedReading,
                  sizer: SizeCalculator = SizeCalculator())
      public func scan(usage: UsageSnapshot) async -> AppScanReport
  }
  ```
- Поведение:
  - rulings 1, 2, 9, 14, 16, 17;
  - корень, который нельзя прочитать, — в `skipped`; отсутствующий корень — не пропуск;
  - `library` канонизируется; если между домашней папкой и `~/Library` есть симлинк, хвосты не ищутся вовсе (R3 плана 3);
  - хвост, который нельзя прочитать для размера, показывается с размером 0;
  - хвост-симлинк не кандидат;
  - хвост «используется» по снимку — не выбирается, `preselected = false`, бейдж `inUse` у его `FileItem`;
  - при `usage.probeFailed` ничего не выбирается (`selectable = false` у приложений и хвостов, `probeFailed = true` в отчёте);
  - пакеты сканируются параллельно, не больше 4 одновременно; порядок — ruling 17.

- [ ] **Step 1: Падающие тесты** `AppScannerTests` — корни, `~/Library` и «чужие» корни во временной папке, подставные `RunningAppsListing` и `LastUsedReading`:
  - `findsTopLevelAppsWithSizeAndLeftovers`;
  - `skipsNestedFoldersSymlinksAndNonApps` — `Vendor/Inner.app`, симлинк `Link.app`, папка `Notes` без `.app`;
  - `symlinkedRootGivesNothing` — корень — симлинк на папку с приложениями: приложений нет;
  - `excludesDustpanItselfAndReadOnlyVolume`;
  - `runningAppIsNotSelectable` — совпадение по `bundleURL` и, отдельно, только по `bundleID`;
  - `bundleInUseIsNotSelectable` — путь из снимка внутри пакета;
  - `leftoverInUseIsNotSelectable`;
  - `probeFailureSelectsNothing`;
  - `otherAppNamesComeFromAllRoots` — приложение в «чужом» корне с тем же именем снимает отметку с хвоста по имени;
  - `symlinkedLibraryGivesNoLeftovers`;
  - `needsAdminWhenRootNotWritable` — корень с правами `0555` (вернуть права в `defer`);
  - `orderedBySizeThenName`;
  - `totalSizeCountsBundleAndSelectableLeftovers`.
- [ ] **Step 2:** FAIL. **Step 3:** реализовать. **Step 4:** `swift test --filter AppScannerTests` — PASS.
- [ ] **Step 5: Commit** — `git commit -m "feat: scan installed apps with leftovers, running and in-use checks"`

---

### Task 4: Удаление приложений

**Files:**
- Create: `Sources/DustpanCore/Apps/AppRemover.swift`, `Sources/DustpanCore/Apps/AppCleanupExecutor.swift`
- Test: `Tests/DustpanCoreTests/AppRemoverTests.swift`, `Tests/DustpanCoreTests/AppCleanupExecutorTests.swift`

**Interfaces:**
- Consumes: `AppItem`, `AppBundleReader`, `RunningAppsListing`, `FileRemover`, `FileFailure`, `UsageSnapshotting`, `FreeSpace`, `TestTrash`.
- Produces:
  ```swift
  public protocol AppRecycling: Sendable {
      /// Moves the bundle to the Trash (Finder asks for an admin password when needed). Returns where it went.
      func recycle(_ app: URL) async throws -> URL?
  }
  public enum AppFailure: Error, Equatable, Sendable {
      case running, inUse, gone, changed, outsideRoot, notAllowed
      case recycleFailed(String)
  }
  public struct AppRemover: Sendable {
      public init(recycler: any AppRecycling, running: any RunningAppsListing)
      /// Только пакет; ruling 12. Бросает AppFailure, при любой ошибке ничего не сделано.
      public func removeBundle(_ app: AppItem, usage: UsageSnapshot) async throws -> URL?
  }

  public struct AppCleanupResult: Equatable, Sendable {
      public var id: URL
      public var name: String
      public var trashedTo: URL?
      public var error: AppFailure?
      /// Хвосты: результат каждого выбранного, в том же виде, что у файлов.
      public var leftovers: [FileCleanupResult]
  }
  public struct AppCleanupReport: Equatable, Sendable {
      public var results: [AppCleanupResult]
      public var freeBefore: Int64, freeAfter: Int64
      public var trashedBytes: Int64          // пакеты и хвосты, ушедшие в Корзину
  }
  public struct AppCleanupExecutor: Sendable {
      public init(remover: AppRemover, files: FileRemover, usage: any UsageSnapshotting, freeSpaceAt: URL)
      /// `leftovers[app.id]` — выбранные хвосты приложения; `alsoRemoved` — пути, ушедшие на шаге файлов.
      public func clean(_ apps: [AppItem], leftovers: [URL: [AppLeftover]], alsoRemoved: [URL]) async -> AppCleanupReport
  }
  ```
- Поведение:
  - один свежий снимок на весь прогон;
  - для каждого приложения: пакет (ruling 12), затем — только если пакет ушёл — его хвосты через `FileRemover.remove` в порядке «внешние раньше внутренних»;
  - хвост, равный пути из `alsoRemoved` или лежащий внутри него, — `skippedAsNested`, без вызова `FileRemover`;
  - если пакет не ушёл, каждый хвост получает `FileCleanupResult` с `skippedAsNested = false`, `error = nil`, `outcome = nil` — интерфейс пишет «файлы оставлены»;
  - ошибка одного приложения не останавливает другие.

- [ ] **Step 1: Падающие тесты** `AppRemoverTests` — синтетические пакеты во временном корне, подставные `AppRecycling` (журнал вызовов) и `RunningAppsListing`:
  - `recyclesCheckedBundle`;
  - `replacedBundleIsRefused` — после сканирования `Info.plist` переписан с другим идентификатором;
  - `symlinkedBundleIsRefused` — пакет заменён симлинком на копию;
  - `symlinkedRootIsRefused` — корень заменён симлинком;
  - `movedOutOfRootIsRefused` — `AppItem.root` не родитель;
  - `launchedAfterScanIsRefused`;
  - `bundleInUseIsRefused`;
  - `goneBundleIsGone`;
  - `notSelectableIsNotAllowed`;
  - `recycleErrorIsReported`.

  Во всех случаях отказа журнал `recycle` пуст.
- [ ] **Step 2: Падающие тесты** `AppCleanupExecutorTests` (`TestTrash` для хвостов):
  - `bundleThenLeftovers` — порядок вызовов;
  - `recycleFailureKeepsLeftovers` — хвосты на месте, `FileRemover` не вызывался;
  - `leftoverAlreadyTrashedByFilesIsSkipped` — `alsoRemoved` содержит `~/Library/Caches/com.example.sample`;
  - `leftoverInsideTrashedOuterIsSkipped` — `Containers/X` и вложенный в него путь из `alsoRemoved`;
  - `oneFailureDoesNotStopOthers`;
  - `trashedBytesCountsBundleAndLeftovers`.
- [ ] **Step 3:** FAIL. **Step 4:** реализовать. **Step 5:** `swift test --filter 'AppRemoverTests|AppCleanupExecutorTests'` — PASS.
- [ ] **Step 6: Commit** — `git commit -m "feat: remove apps with rechecks, leftovers only after the bundle"`

---

### Task 5: Карточка «Приложения» в окне

**Files:**
- Create: `Sources/Dustpan/Views/AppsCardView.swift`, `Sources/Dustpan/Views/AppRowView.swift`
- Modify: `AppServices.swift`, `AppModel.swift`, `DustpanApp.swift`, `Views/CleanupResultView.swift`, `Resources/Localizable.xcstrings`
- Test: `Tests/DustpanTests/AppModelTests.swift`, `Support/Fakes.swift`, `ScreenSnapshotTests.swift`, `__Snapshots__/`

**Interfaces:**
- Consumes: `AppScanner`, `AppCleanupExecutor` и типы задач 1–4.
- Produces (цель `Dustpan`):
  ```swift
  protocol AppScanning: Sendable { func scan() async -> AppScanReport }
  protocol AppCleaning: Sendable {
      func clean(_ apps: [AppItem], leftovers: [URL: [AppLeftover]], alsoRemoved: [URL]) async -> AppCleanupReport
  }
  protocol AppQuitting: Sendable { func quit(_ app: AppItem) async }   // terminate(), без force
  struct LiveAppScanner: AppScanning        // корни, InUseProbe, WorkspaceRunningApps, SpotlightLastUsed
  struct LiveAppCleaner: AppCleaning        // WorkspaceRecycler (NSWorkspace.recycle), FileManagerTrash
  struct WorkspaceRunningApps: RunningAppsListing
  struct SpotlightLastUsed: LastUsedReading // NSMetadataItem(url:), атрибут kMDItemLastUsedDate
  struct WorkspaceQuitter: AppQuitting
  ```
  В `AppModel`:
  - `appReport: AppScanReport?`, `appSelection: Set<URL>` (пакеты), `appLeftoverSelection: Set<URL>`;
  - `toggleApp(_:)` — ruling 10; `toggleLeftover(_:)` — только при выбранном приложении; `quitApp(_:)` — `AppQuitting`, затем повторное сканирование приложений;
  - `init` получает `appScanner:`, `appCleaner:`, `appQuitter:` с живыми значениями по умолчанию.
- Поведение:
  - **Сканирование:** четыре раздела параллельно. Предвыбора у приложений нет. Повторное сканирование после очистки сохраняет выбор пересечением, как у файлов.
  - **Итоги:** ruling 14. `selectedBytes` складывает пакеты и хвосты вместе с деревьями и файлами в одном `outermostTotal`.
  - **Очистка:** окна подтверждения для приложений нет. Порядок: базы → файлы → приложения (`alsoRemoved` = файлы, ушедшие на шаге файлов, плюс выбранные деревья, уходящие в Корзину) → деревья. `CleanupSummary` получает `apps: AppCleanupReport?`.
  - **Карточка** между Разработкой и Worktree:
    - заголовок: «Приложения», «N приложений», размер выбранного (если выбрано);
    - строка приложения: иконка (`NSWorkspace.shared.icon(forFile:)`), имя, версия, размер пакета и «+ хвосты N», «открывалось N дн. назад» / «не открывалось», бейджи, галочка;
    - бейдж «запущено» с кнопкой «Закрыть»; «используется»; «попросит пароль»;
    - раскрытие — хвосты: путь от `~/Library`, размер, бейджи «может быть общим», «имя может принадлежать другому приложению», галочки (неактивны без выбранного приложения);
    - заметки: «Пропущено: N папок»; при `probeFailed` — та же строка, что в Мусоре.
  - **Итог:** «N приложений перемещено в Корзину»; «приложение не удалено — его файлы оставлены»; ошибки по приложениям с локализованной причиной на каждый `AppFailure`.
- Строки (en + ru, с множественным числом):
  - `Apps`, `%lld apps`, `%@ selected`, `+ %lld leftovers`, `Opened %lld days ago`, `Never opened`, `Version %@`;
  - бейджи: `running`, `in use`, `asks for a password`, `may be shared`, `may belong to another app`;
  - `Quit`;
  - итог: `%lld apps moved to the Trash`, `%@ was not removed — its files were kept`, `Could not remove %@: %@`, причины (`running`, `in use`, `gone`, `changed since the scan`, `outside its folder`, `not allowed`, `Finder: %@`).

- [ ] **Step 1: Падающие тесты** `AppModelTests` с подставными `AppScanning`/`AppCleaning`/`AppQuitting`:
  - `scanRunsFourSectionsAndPreselectsNoApps`;
  - `toggleAppSelectsBundleAndPreselectedLeftovers` — хвосты с `nameMayBelongToAnotherApp` и `mayBeShared` не выбраны;
  - `untoggleAppClearsItsLeftovers`;
  - `leftoverToggleNeedsSelectedApp`;
  - `runningAppCannotBeSelected`;
  - `appsNotInFoundOrFreeable`;
  - `appLeftoverAndJunkCountedOnce` — `~/Library/Caches/com.example.sample` выбран и в Мусоре, и как хвост;
  - `appsCleanWithoutSheet`;
  - `orderDatabasesFilesAppsWorktrees` — журнал вызовов; `alsoRemoved` у приложений содержит убранный файл и выбранное дерево;
  - `quitThenRescan`.
- [ ] **Step 2:** FAIL. **Step 3:** реализовать. **Step 4:** `swift test`, `scripts/check-localization.sh` — PASS.
- [ ] **Step 5: Снимки** (light/dark × en/ru), иконки — подставной `NSImage` из SF Symbols, не настоящие приложения:
  - `results-apps` — свёрнутые строки, одна раскрыта с хвостами всех видов, бейджи «запущено» с «Закрыть» и «попросит пароль»;
  - `result-apps` — удалённое приложение, «файлы оставлены», ошибка.

  Записать с `DUSTPAN_RECORD_SNAPSHOTS=1`, открыть каждую PNG и проверить глазами; изменившиеся старые снимки перечислить в отчёте.
- [ ] **Step 6: Commit** — `git commit -m "feat: Apps card with leftovers, quit and cleanup result"`
- Проверку живого приложения делает ведущий после ревью:
  - сканирование настоящих `/Applications` и `~/Library` — только просмотр, без очистки;
  - удаление — только синтетического `~/Applications/DustpanSample.app` (`io.github.arshev.dustpan.sample`) с синтетическими хвостами в `~/Library/Caches` и `~/Library/Preferences`; потом проверить, что они в Корзине, а чужое не тронуто.

---

### Task 6: Спека, README, итоговая проверка

**Files:**
- Modify: `docs/superpowers/specs/2026-12-14-dustpan-design.md`, `README.md`

- [ ] **Step 1: Спека.** В «Правила безопасности» добавить подраздел «Приложения» — кратко rulings 1–17 как реализованное поведение, с пометкой *(решение агента, уточнено при реализации)*. В «Порядок очистки» — приложения между файлами и деревьями. В «Экран» — что карточка показывает.
- [ ] **Step 2: README** — раздел «Приложения»: что удаляется, что нет (подпапки `/Applications`, хвосты вне `~/Library`, системный том), что приложение просит закрыть и что Finder может спросить пароль.
- [ ] **Step 3: Итоговая проверка:**
  - `swift build`;
  - `DUSTPAN_REQUIRE_POSTGRES=1 swift test` — всё зелёное;
  - `scripts/check-localization.sh` — exit 0;
  - `scripts/coverage.sh` — Core ≥ 95 %, всего ≥ 85 %;
  - `scripts/bundle-app.sh` и `scripts/smoke-launch.sh` — ok.
- [ ] **Step 4: Commit** — `git commit -m "docs: apps section in spec and README"`
