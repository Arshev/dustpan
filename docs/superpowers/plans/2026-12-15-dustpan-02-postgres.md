# dustpan, план 2: раздел «Базы (Postgres)» — план реализации

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** dustpan находит локальные серверы Postgres, показывает их базы с размером, связью с деревом или веткой и признаком «сирота», заранее отмечает сирот и удаляет выбранные базы после одного окна «необратимо». Перед удалением базы, в имени которой нет `test`, её дамп уходит в Корзину.

**Architecture:** Новая папка `Sources/DustpanCore/Postgres/`. Слои такие же, как у Worktree в плане 1:
- обнаружение серверов и программ;
- клиент `psql` с той же защитой, что у `GitClient`;
- чистые правила связи имён;
- сервис сканирования;
- удаление с повторной проверкой перед `DROP`;
- исполнитель с замером места.

Список деревьев и веток для связи имён раздел читает сам, через `RepoScanner` и `GitClient`. От сканирования Worktree он не зависит, поэтому оба сканирования идут параллельно. `AppModel` получает второй раздел: свою выборку, карточку, секцию в общем окне подтверждения и в итоге очистки.

**Tech Stack:** Swift 6.4 (Xcode 27.2), SwiftUI, Swift Testing, SwiftPM. Внешние программы — `psql` и `pg_dump` из Postgres.app или Homebrew. В тестах ещё `initdb` и `pg_ctl`. Сторонних зависимостей нет.

**Spec:** `docs/superpowers/specs/2026-12-14-dustpan-design.md`, разделы «Базы Postgres», «Анти-цели», «Что остаётся строителю». План 1 (`docs/superpowers/plans/2026-12-14-dustpan-01-core-worktrees.md`) влит в `main`, его типы и приёмы используются как есть.

**Ветка:** `plan-2-postgres` от `main`. Push и PR — только по команде автора, мерж — только автор.

## Global Constraints

- Всё из Global Constraints плана 1 действует: macOS 14, Swift 6 strict concurrency, без зависимостей, `Process` без шелла, Корзина только подменённая в тестах, строки только через `Localizable.xcstrings` (en + ru) с `bundle: .module`, только синтетические имена в тестах и примерах.
- Базы удаляются `DROP DATABASE` без `FORCE`, подключением от текущего пользователя системы. Пароль dustpan не ищет и не читает: ни `~/.pgpass`, ни `PGPASSWORD`, ни сервисные файлы. Если серверу нужен пароль, раздел так и пишет.
- Не отмечаются и не удаляются: системные базы (`postgres`, `template0`, `template1`, любая `datistemplate` или `NOT datallowconn`), база проекта без суффикса (`api_test`, `api_test2`), базы с подключениями.
- Базы, в имени которых нет `test` (без учёта регистра), перед `DROP` выгружаются `pg_dump -Fc`. Файл уходит в Корзину. Без дампа такая база не удаляется.
- «Последняя активность» базы не показывается.
- Связь база ↔ дерево и ветка показывается как предположение: в интерфейсе стоит «похоже на».
- Сеть не используется. `psql` и `pg_dump` подключаются только к сокетам локальных серверов.
- Тесты не подключаются к серверам пользователя: только к своему временному кластеру `PostgresCluster` (задача 1) с сокетом во временной папке.
- Порог покрытия не меняется: `DustpanCore` ≥ 95 %, всего ≥ 85 % (`scripts/coverage.sh`).

## Решения строителя (rulings)

Спека оставляет эти вопросы строителю или формулирует их неоднозначно. Каждое решение записано здесь, в спеке его отразит задача 9.

1. **Серверы — только по unix-сокетам** `/tmp/.s.PGSQL.<порт>`. Postgres.app и Homebrew по умолчанию кладут сокет туда. Серверы, доступные только по TCP (обычно Docker), не показываются: `DROP` внутри контейнера не освобождает место на диске Mac, пока не ужмётся `Docker.raw`, и честная цифра соврала бы.
2. **Живой считается каждая локальная ветка.** Влитость веток без дерева не вычисляется. Плата за упрощение: не будет отмечена база влитой, но не удалённой ветки. Уборка деревьев из плана 1 удаляет влитые ветки, так что таких мало.
3. **Сопоставление имён.** Разделители — `-`, `/`, `_` и ещё `.`, потому что каталоги деревьев бывают вида `api.ft-212`. Ключ — склейка подряд идущих целых кусков имени ветки или каталога дерева (`feat/ft-267-fix` → `ft267`, `267fix`, …), и в ключе обязательно есть цифра. Номер воркера `parallel_tests` (2…99 в конце) даёт второе прочтение суффикса.
4. **Неоднозначность** спека описывает так: «суффикс можно разобрать двумя способами». Буквально под это подходит любой суффикс на цифру: `ft212` — это и `ft21` с воркером 2. При буквальном чтении ни одна сирота не была бы отмечена. Поэтому:
   - база **связана**, если хоть одно прочтение совпало с ключом живого дерева или ветки;
   - если совпавших владельцев больше одного, связь **неоднозначна** (показывается, не отмечается);
   - **сирота** — только база, у которой не совпало ни одно прочтение.

   Безопасность это не ослабляет: база любой живой ветки при любом прочтении остаётся связанной и не отмечается.
5. **Сирота требует цифру в суффиксе.** Суффикс без цифры (`shop_test_staging`) — «без соглашения об именах»: показывается, но не отмечается.
6. **Неполный список деревьев не даёт сирот.** Если git не найден или хоть один репозиторий не прочитался, сирот нет: такие базы показываются как «связь не проверена» и не отмечаются.
7. **Подтверждение привязано к показанному.** Перед `DROP` база перечитывается.
   - Удаление отказывается, если сменился `oid` (базу пересоздали), появились подключения или прав больше нет.
   - Удаление отказывается, если по свежему списку деревьев и веток у базы появился владелец, которого не было на экране, или она стала базой проекта.
   - Исчезновение владельца удаление не останавливает.
8. **Порядок очистки:** сначала базы, потом деревья. Удаление дерева не может сделать базу «живее», а повторная проверка базы видит то же состояние, что и пользователь.
9. **`pg_dump` выбирается по версии сервера:** самый младший major, который не ниже major сервера. Кандидаты — `Versions/*/bin` Postgres.app и `opt/postgresql@*/bin` Homebrew. `pg_dump` из `PATH` бывает старее сервера: на машине автора `PATH` даёт 14, а один из серверов — 17. Если подходящего нет, база не удаляется, строка показывает, какой версии не хватает.
10. **Место под дамп:** если свободно меньше размера базы, дамп не делается, база не удаляется. Дамп пишется в `~/Library/Caches/io.github.arshev.dustpan/dumps/`, затем уходит в Корзину. Если в Корзину он не ушёл, база не удаляется, файл остаётся на месте, и строка показывает, где он лежит.
11. **Системные базы в списке не показываются.** База проекта и базы без прав на `DROP` (не владелец и не суперпользователь) показываются, но выбрать их нельзя.

## Review Focus

1. **Серверу нужен пароль** (`pg_hba` с `scram-sha-256`): раздел пишет «нужен пароль» у этого сервера, остальные серверы показаны. `.pgpass` и `PGPASSWORD` не читаются. Тест — в задаче 2.
2. **Странные имена баз:** кавычки `'` и `"`, обратный слеш, пробел, `=`, имя с ведущим `-`, кириллица, верхний регистр. Базы видны, и удаляется ровно выбранная. Тесты — в задачах 2 и 7.
3. **`pg_dump` старее сервера** — выбирается подходящий, а если его нет, база остаётся. Тесты — в задачах 1 и 7.
4. **Базу пересоздали или открыли между сканированием и удалением** — отказ, база на месте. Тест — в задаче 7.
5. **Git не найден или репозиторий не читается** — ни одна база не отмечена, раздел говорит почему. Тесты — в задачах 5 и 6.

---

## Файлы

```
Sources/DustpanCore/Postgres/
  PostgresTools.swift              поиск psql/pg_dump с версиями, разбор `--version`
  PostgresServer.swift             PostgresServer (сокет + порт)
  PostgresServerDiscovery.swift    сокеты /tmp/.s.PGSQL.<порт>
  PostgresClient.swift             psql с защитой: версия сервера, список баз, DROP; PostgresError
  PostgresDumper.swift             pg_dump -Fc в файл
  DatabaseNameMatcher.swift        чистые правила: куски, ключи, прочтения, префиксы, статус
  RepoInventory.swift              DatabaseOwner, RepoInventory, RepoInventoryReader
  DatabaseRules.swift              DatabaseBadge, DatabaseVerdict, evaluateDatabase
  DatabaseScanService.swift        DatabaseItem, DatabaseScanReport, сканирование
  DatabaseRemover.swift            повторная проверка, дамп, DROP; DatabaseFailure
  DatabaseCleanupExecutor.swift    DatabaseCleanupResult/Report, замер места
Sources/DustpanCore/Git/GitClient.swift            + localBranches(commonGitDir:)
Sources/Dustpan/
  AppServices.swift                + DatabaseScanning/DatabaseCleaning и живые реализации
  AppModel.swift                   + раздел баз, общий лист подтверждения, CleanupSummary
  DustpanApp.swift                 + карточка баз
  Views/DatabaseCardView.swift     новая
  Views/DatabaseRowView.swift      новая
  Views/ConfirmCleanSheet.swift    бывший ConfirmUnsavedSheet + секция баз
  Views/CleanupResultView.swift    итог по CleanupSummary
  Resources/Localizable.xcstrings
Tests/DustpanCoreTests/
  Support/PostgresCluster.swift    временный кластер для тестов
  PostgresToolsTests.swift, PostgresServerDiscoveryTests.swift, PostgresClientTests.swift,
  PostgresHardeningTests.swift, DatabaseNameMatcherTests.swift, RepoInventoryTests.swift,
  DatabaseRulesTests.swift, DatabaseScanServiceTests.swift, DatabaseRemoverTests.swift,
  DatabaseCleanupExecutorTests.swift
Tests/DustpanTests/  AppModelTests.swift, Support/Fakes.swift, ScreenSnapshotTests.swift, __Snapshots__/
.github/workflows/ci.yml           установка postgresql@17, DUSTPAN_REQUIRE_POSTGRES=1
docs/superpowers/specs/2026-12-14-dustpan-design.md   раздел «Базы Postgres» по реализованному
```

---

### Task 1: Программы Postgres и тестовый кластер

**Files:**
- Create: `Sources/DustpanCore/Postgres/PostgresTools.swift`, `Sources/DustpanCore/Postgres/PostgresServer.swift`, `Tests/DustpanCoreTests/Support/PostgresCluster.swift`, `Tests/DustpanCoreTests/PostgresToolsTests.swift`
- Modify: `.github/workflows/ci.yml`

**Interfaces:**
- Consumes: `CommandRunning`, `ProcessRunner` (план 1).
- Produces:
  ```swift
  public struct PostgresServer: Hashable, Sendable, Comparable {   // сравнение по порту, затем по пути
    public var socketDirectory: URL   // realpath каталога, без завершающего слеша
    public var port: Int
    public init(socketDirectory: URL, port: Int)
  }
  public struct PostgresBinary: Equatable, Sendable { public var url: URL; public var major: Int }
  public func parsePostgresMajor(_ versionOutput: String) -> Int?   // "pg_dump (PostgreSQL) 17.2" → 17; "psql (PostgreSQL) 9.6.24" → 9; "18beta1" → 18
  public struct PostgresTools: Sendable {
    /// Postgres.app Versions/*/bin (кроме симлинка latest), /opt/homebrew/opt/postgresql@*/bin, /usr/local/opt/postgresql@*/bin,
    /// /opt/homebrew/bin, /usr/local/bin — в этом порядке, только существующие.
    public static func defaultSearchDirectories() -> [URL]
    public init(searchDirectories: [URL] = PostgresTools.defaultSearchDirectories(), runner: CommandRunning)
    public func all(_ name: String) async -> [PostgresBinary]          // каждый найденный исполняемый файл с разобранной версией; одинаковые realpath — один раз
    public func psql() async -> PostgresBinary?                        // наибольший major
    public func pgDump(forServerMajor major: Int) async -> PostgresBinary?  // наименьший major ≥ major сервера
  }
  ```
  Тестовый кластер (только в тестах):
  ```swift
  actor PostgresCluster {
    static let shared: PostgresCluster
    static var binariesAvailable: Bool { get }   // initdb и pg_ctl найдены в PostgresTools.defaultSearchDirectories()
    static var required: Bool { get }            // ProcessInfo env DUSTPAN_REQUIRE_POSTGRES == "1"
    func server() async throws -> PostgresServer // запускает один раз на процесс тестов
    func createDatabase(_ name: String) async throws
    func exists(_ name: String) async throws -> Bool
    func holdConnection(to name: String) async throws -> Process   // psql c `SELECT pg_sleep(60)`; тест завершает его сам
    /// Второй кластер: `initdb --auth=scram-sha-256 --pwfile=<файл с синтетическим паролем>`; пароль отдаётся тесту.
    func withPasswordServer<T>(_ body: (PostgresServer, _ password: String) async throws -> T) async throws -> T
  }
  ```
  Трейт для тестов с кластером: `.enabled(if: PostgresCluster.binariesAvailable || PostgresCluster.required)`. С `DUSTPAN_REQUIRE_POSTGRES=1` тесты не пропускаются и падают, если программ нет.
- Кластер:
  - каталог `/tmp/dp-pg-<6 случайных [a-z0-9]>`: путь короткий, потому что путь сокета ограничен 104 байтами;
  - `initdb -D <dir>/data -A trust -U <NSUserName()> -E UTF8 --locale=C --no-instructions`;
  - `pg_ctl -D <dir>/data -l <dir>/log -w -o "-k <dir> -c listen_addresses= -p <порт>" start`, порт случайный 40000…59999, до 5 попыток;
  - остановка через `atexit`: `pg_ctl -m immediate stop` и удаление каталога (путь хранится в глобальной переменной, замыкание без захвата);
  - версия — наибольшая из найденных `initdb`.

- [ ] **Step 1: Падающие тесты**
  - `parsesMajorVersions`: табличный тест по строкам выше и `"garbage"` → `nil`.
  - `picksOldestDumpNotOlderThanServer`: подставной `CommandRunning` отвечает на `--version` по пути. Кандидаты 14, 16, 18:
    - сервер 15 → 16;
    - сервер 18 → 18;
    - сервер 19 → `nil`.
  - `psqlIsNewest`: из 14 и 17 выбран 17.
  - `skipsMissingAndNonExecutable`: каталоги во временной папке, в одном нет файла, в другом файл без `+x`, — не найдены.
  - `sameRealpathCountsOnce`: симлинк на тот же файл в двух каталогах → одна запись.
  - `clusterStarts` (с трейтом): `server()` дважды возвращает один и тот же сервер, `createDatabase("t_probe_<uuid8>")`, затем `exists` → `true`.
- [ ] **Step 2:** `swift test --filter PostgresToolsTests` — FAIL (нет типов).
- [ ] **Step 3:** Реализовать `PostgresServer`, `PostgresTools` и `PostgresCluster`.
- [ ] **Step 4:** `swift test --filter PostgresToolsTests` — PASS локально. На машине автора есть Postgres.app 14–18.
- [ ] **Step 5: CI.** В `ci.yml` перед `Build` добавить шаг `Install PostgreSQL for tests`: `test -x /opt/homebrew/opt/postgresql@17/bin/initdb || brew install postgresql@17`. Шагу `Test` добавить `env: DUSTPAN_REQUIRE_POSTGRES: "1"`. Добавить комментарий в стиле файла: зачем шаг и почему без него тесты кластера только пропускались бы.
- [ ] **Step 6: Commit** — `git commit -m "feat: find psql and pg_dump by version; test cluster"`

---

### Task 2: Серверы и клиент `psql` с защитой

**Files:**
- Create: `Sources/DustpanCore/Postgres/PostgresServerDiscovery.swift`, `Sources/DustpanCore/Postgres/PostgresClient.swift`
- Test: `Tests/DustpanCoreTests/PostgresServerDiscoveryTests.swift`, `PostgresClientTests.swift`, `PostgresHardeningTests.swift`

**Interfaces:**
- Consumes: `CommandRunning`, `PostgresServer`, `PostgresTools`, `PostgresCluster` (задача 1).
- Produces:
  ```swift
  public struct PostgresServerDiscovery: Sendable {
    public init(socketDirectories: [URL] = [URL(filePath: "/tmp", directoryHint: .isDirectory)])
    public func servers() -> [PostgresServer]  // записи `.s.PGSQL.<1…65535>` типа сокет (lstat S_ISSOCK); `.lock` и прочее — нет; по возрастанию
  }
  /// libpq conninfo: каждое значение в одинарных кавычках, `\` → `\\`, `'` → `\'`.
  public func conninfo(_ server: PostgresServer, database: String) -> String

  public enum PostgresError: Error, Equatable {
    case needsPassword                            // stderr содержит "fe_sendauth: no password supplied" или "password authentication failed"
    case connectionFailed(String)                 // код выхода 2, первая строка stderr
    case sql(state: String, message: String)      // "ERROR:  <SQLSTATE>: <текст>" (VERBOSITY=verbose)
    case unparsable                               // вывод не разобрался
  }
  public struct DatabaseRow: Equatable, Sendable {
    public var oid: UInt32; public var name: String
    public var isTemplate: Bool; public var allowsConnections: Bool
    public var size: Int64?          // nil без права CONNECT
    public var connections: Int
    public var canDrop: Bool         // суперпользователь или член роли-владельца
  }
  public struct PostgresClient: Sendable {
    public init(runner: CommandRunning, psql: URL)
    public func serverMajor(_ server: PostgresServer) async throws -> Int         // SHOW server_version_num / 10000
    public func databases(_ server: PostgresServer) async throws -> (rows: [DatabaseRow], skippedNonUTF8: Int)
    public func drop(_ name: String, on server: PostgresServer) async throws    // без FORCE
    public static func quoteIdentifier(_ name: String) -> String                // "…", внутренние " удваиваются
    @TaskLocal static var inheritedEnvironmentForTesting: [String: String]?
  }
  ```
- Каждый запуск `psql` (и `pg_dump` в задаче 7) идёт с одним набором защиты:
  ```text
  аргументы: -X -w -A -t -F , -v ON_ERROR_STOP=1 -v VERBOSITY=verbose --dbname=<conninfo(server, "postgres")> -c <SQL>
  сброс:     все унаследованные переменные с префиксом "PG", плюс PSQLRC (имена из окружения или inheritedEnvironmentForTesting)
  env:       PGPASSFILE=/dev/null  PGSERVICEFILE=/dev/null  PGSYSCONFDIR=/var/empty  PGCONNECT_TIMEOUT=5
             PGAPPNAME=dustpan  PGGSSENCMODE=disable  LC_ALL=C
  только для чтения (serverMajor, databases): PGOPTIONS="-c default_transaction_read_only=on -c statement_timeout=15000"
  ```
  Если база `postgres` отсутствует (`3D000`), запрос повторяется с `template1`.
- Запрос списка. Имя приходит шестнадцатеричным: ни запятые, ни переводы строк в имени не ломают разбор. Имя не в UTF-8 не показывается и считается в `skippedNonUTF8`.
  ```sql
  SELECT d.oid, encode(textsend(d.datname::text), 'hex'), d.datistemplate, d.datallowconn,
         CASE WHEN has_database_privilege(d.oid, 'CONNECT') THEN pg_database_size(d.oid) END,
         (SELECT count(*) FROM pg_stat_activity a WHERE a.datid = d.oid),
         (SELECT rolsuper FROM pg_roles WHERE rolname = current_user) OR pg_has_role(current_user, d.datdba, 'MEMBER')
  FROM pg_database d ORDER BY d.datname
  ```

- [ ] **Step 1: Падающие тесты**
  - Discovery (без кластера):
    - во временном каталоге настоящий сокет `.s.PGSQL.5544` (создать `socket(AF_UNIX)` + `bind` в помощнике теста), обычный файл `.s.PGSQL.5545`, файл `.s.PGSQL.5544.lock` и `.s.PGSQL.99999` → только 5544;
    - каталог через симлинк → `socketDirectory` в виде realpath.
  - `conninfoEscapes`: имя `a'b\c` → `dbname='a\'b\\c'`.
  - `quoteIdentifierDoublesQuotes`: `a"b` → `"a""b"`.
  - Клиент на кластере (трейт задачи 1):
    - `listsDatabasesWithSizeAndConnections`: созданная база есть в `rows`, `size > 0`, `connections == 0`, `canDrop == true`. После `holdConnection` — `connections == 1`.
    - `strangeNamesRoundTrip`: базы `t_<uuid8> 'q"`, `t_<uuid8>\x`, `-t_<uuid8>`, `t_<uuid8>=host`, `т_<uuid8>_База`, `T_<uuid8>_UP` все видны с точным именем. `drop` удаляет каждую, и после каждого удаления остальные на месте.
    - `dropInUseFails`: база с удержанным подключением → `PostgresError.sql(state: "55006", …)`, база на месте.
    - `dropMissingFails`: → `.sql(state: "3D000", …)`.
    - `serverMajorMatchesInitdb`: совпадает с major кластера.
    - `passwordServerSaysNeedsPassword`: `withPasswordServer` → `databases` бросает `.needsPassword`.
  - Защита (`PostgresHardeningTests`). Каждая атака сначала доказывается на голом `psql` через `#require`: без защиты она срабатывает.
    - `psqlrcIsIgnored`: `PSQLRC` указывает на файл с `\! touch <marker>` → после `databases` маркера нет.
    - `pgEnvIsScrubbed`: `PGHOST=/nonexistent`, `PGPORT=1`, `PGDATABASE=nope`, `PGSERVICE=evil`, `PGOPTIONS=-c search_path=x` через `inheritedEnvironmentForTesting` → `databases` работает с сервером из аргумента.
    - `passfileIsNotRead`: файл `.pgpass` с паролем, `PGPASSFILE` указывает на него, сервер с паролем → всё равно `.needsPassword`.
    - `readOnlyScan`: SQL `CREATE DATABASE` через тот же путь, что `databases` (внутренний `query`), → `.sql(state: "25006", …)`.
- [ ] **Step 2:** FAIL. **Step 3:** реализовать. **Step 4:** `swift test --filter 'PostgresServerDiscovery|PostgresClient|PostgresHardening'` — PASS.
- [ ] **Step 5: Commit** — `git commit -m "feat: find local Postgres servers; hardened psql client"`

---

### Task 3: Правила связи имён

**Files:**
- Create: `Sources/DustpanCore/Postgres/DatabaseNameMatcher.swift`, `Sources/DustpanCore/Postgres/RepoInventory.swift` (только типы `DatabaseOwner`, `RepoInventory`; чтение — задача 4)
- Test: `Tests/DustpanCoreTests/DatabaseNameMatcherTests.swift`

**Interfaces:**
- Produces:
  ```swift
  /// Чем может владеть база: живое дерево (с веткой или detached) или локальная ветка без дерева.
  public struct DatabaseOwner: Hashable, Sendable, Comparable {
    public var repoName: String; public var branch: String?; public var worktreePath: URL? }
  public struct RepoInventory: Equatable, Sendable {
    public var repoName: String; public var commonGitDir: URL; public var owners: [DatabaseOwner] }
  public enum DatabaseLinkStatus: Equatable, Sendable {
    case system
    case projectBase                       // api_test, api_test2
    case linked([DatabaseOwner])           // по возрастанию; больше одного — неоднозначно
    case orphan                            // известный префикс, суффикс с цифрой, ни одно прочтение не совпало
    case unlinked                          // без соглашения об именах, или список деревьев неполный
  }
  public enum NameTokens { public static func tokens(_ s: String) -> [String] }   // lowercased, разделители - / _ . , пустые выброшены
  public struct DatabaseNameMatcher: Sendable {
    public init(inventories: [RepoInventory], databaseNames: [String], inventoryComplete: Bool)
    public var knownPrefixes: [[String]] { get }                 // куски префиксов, для заметки в интерфейсе и тестов
    public func status(of name: String, isTemplate: Bool, allowsConnections: Bool) -> DatabaseLinkStatus
  }
  ```
- Алгоритм (решения 3–6):
  ```text
  keys(owner)    = для имени ветки и имени каталога дерева: куски T; все склейки T[a...b], в которых есть цифра
  readings(S)    = {S} ∪ {S без последних k цифр | k ∈ 1…2, отрезанное число w без ведущего нуля, 2 ≤ w ≤ 99,
                        остаток непуст и содержит цифру}
  префикс P (куски) известен, если для какой-то базы D (куски, n ≥ 2) и разреза i ∈ 1..<n:
                   P = D[0..<i], S = склейка D[i...], и readings(S) ∩ keys(owner) ≠ ∅ для какого-то owner
  status(name):
    system       — isTemplate, !allowsConnections, или name ∈ {postgres, template0, template1}
    projectBase  — D == P, или D.count == P.count и D.last == P.last + число 2…99 (для известного P)
    linked(owners) — владельцы, у которых keys ∩ readings(склейка D[i...]) ≠ ∅ хоть для одного разреза i ∈ 1..<n
    orphan       — inventoryComplete, есть известный P — строгий префикс D, склейка D[P.count...] содержит цифру
    unlinked     — всё остальное
  ```
- [ ] **Step 1: Падающие тесты** — табличный `@Test(arguments:)`. Инвентарь `shop`:
  - дерево `…/shop.ft-212` на ветке `feat/ft-212-cart`;
  - ветка без дерева `fix/ft-300`;
  - основное дерево на `main`.

  Базы: `shop_test`, `shop_test2`, `shop_test_ft212`, `shop_test_ft2122`, `shop_test_ft300`, `shop_test_ft404`, `shop_test_ft4043`, `shop_test_staging`, `shop_development_ft212`, `postgres`, `template1`, `other_db`, `misc_42`.

  | имя | ожидание |
  |---|---|
  | `shop_test` | `.projectBase` |
  | `shop_test2` | `.projectBase` |
  | `shop_test_ft212` | `.linked([дерево ft-212])` |
  | `shop_test_ft2122` (воркер 2) | `.linked([дерево ft-212])` |
  | `shop_test_ft300` | `.linked([ветка fix/ft-300])` |
  | `shop_test_ft404` | `.orphan` |
  | `shop_test_ft4043` | `.orphan` |
  | `shop_test_staging` | `.unlinked` (нет цифры) |
  | `shop_development_ft212` | `.linked` (префикс `shop_development` выведен) |
  | `postgres`, `template1` | `.system` |
  | `other_db`, `misc_42` | `.unlinked` (префикс неизвестен) |
  | `SHOP-TEST-FT404` | `.orphan` (регистр и разделители) |

  Отдельные тесты:
  - `ambiguousSuffixLinksBoth`: живые ветки `ft-267` и `ft-2678`, база `shop_test_ft2678` → `.linked` с обоими владельцами.
  - `workerReadingKeepsLiveFeature`: живая только `ft-267`, база `shop_test_ft2678` → `.linked([ft-267])`.
  - `incompleteInventoryHasNoOrphans`: `inventoryComplete: false` → `shop_test_ft404` → `.unlinked`.
  - `noLiveLinkNoPrefix`: без живых деревьев с базами префикс не выводится → все `.unlinked`.
  - `dottedDirectoryName`: каталог `shop.ft-77`, detached → база `shop_test_ft77` связана.
- [ ] **Step 2:** FAIL. **Step 3:** реализовать. **Step 4:** PASS.
- [ ] **Step 5: Commit** — `git commit -m "feat: link database names to worktrees and branches"`

---

### Task 4: Список деревьев и веток для связи

**Files:**
- Modify: `Sources/DustpanCore/Git/GitClient.swift` (метод `localBranches`), `Sources/DustpanCore/Postgres/RepoInventory.swift`
- Test: `Tests/DustpanCoreTests/RepoInventoryTests.swift`

**Interfaces:**
- Consumes: `RepoScanner.scan(roots:)`, `GitClient.worktrees(commonGitDir:)`, `GitFixture` (план 1); типы задачи 3.
- Produces:
  ```swift
  extension GitClient {
    /// Короткие имена `refs/heads/*`: for-each-ref --format=%(refname)%00; не-UTF-8 → GitOutputError.notUTF8.
    public func localBranches(commonGitDir: URL) async throws -> [String]
  }
  public struct RepoInventoryResult: Equatable, Sendable {
    public var inventories: [RepoInventory]; public var failedRepos: [URL]; public var gitMissing: Bool
    public var isComplete: Bool { !gitMissing && failedRepos.isEmpty } }
  public struct RepoInventoryReader: Sendable {
    public init(tools: ToolLocator, runner: CommandRunning, scanner: RepoScanner = RepoScanner())
    public func read(roots: [URL]) async -> RepoInventoryResult
  }
  ```
- Владельцы репозитория:
  - каждое дерево из `worktree list`, включая основное, кроме `isBare` и `isPrunable`: `branch` (без `refs/heads/`), `worktreePath` = путь;
  - каждая локальная ветка, на которой нет дерева: `worktreePath = nil`.

  `repoName` — по правилу `WorktreeItem.repoName` из плана 1: вынести его в общую функцию `repositoryName(commonGitDir:)` в `RepoScanner.swift` и использовать в обоих местах.
- [ ] **Step 1: Падающие тесты** на `GitFixture`:
  - `ownersCoverTreesAndBranchesWithoutTrees`: репозиторий с деревом `ft-1` и веткой `ft-2` без дерева → три владельца (main, ft-1 с путём, ft-2 без пути).
  - `branchWithSlashAndCyrillic`: ветка `feat/ветка-5` — имя точное.
  - `brokenRepoIsReported`: второй репозиторий с испорченным `HEAD` → в `failedRepos`, `isComplete == false`, первый прочитан.
  - `missingGitIsIncomplete`: `ToolLocator` без git → `gitMissing`, `isComplete == false`.
  - `prunableTreeIsNotAnOwner`: каталог дерева удалён вручную → его нет среди владельцев, а ветка осталась владельцем без пути.
- [ ] **Step 2:** FAIL. **Step 3:** реализовать. **Step 4:** PASS, и тесты плана 1 про `repoName` по-прежнему PASS.
- [ ] **Step 5: Commit** — `git commit -m "feat: read worktrees and local branches for database linking"`

---

### Task 5: Правила отметки баз

**Files:**
- Create: `Sources/DustpanCore/Postgres/DatabaseRules.swift`
- Test: `Tests/DustpanCoreTests/DatabaseRulesTests.swift`

**Interfaces:**
- Consumes: `DatabaseRow` (задача 2), `DatabaseLinkStatus` (задача 3).
- Produces:
  ```swift
  public enum DatabaseBadge: Hashable, Sendable {
    case orphan, linked, ambiguous, projectBase, unlinked, inUse, noPermission, sizeUnknown, dumpFirst }
  public struct DatabaseVerdict: Equatable, Sendable {
    public var badges: Set<DatabaseBadge>; public var selectable: Bool; public var preselected: Bool }
  public func evaluateDatabase(_ row: DatabaseRow, status: DatabaseLinkStatus) -> DatabaseVerdict
  public func needsDump(_ name: String) -> Bool    // нет "test" без учёта регистра
  ```
  ```text
  selectable  = status ∉ {system, projectBase} && connections == 0 && canDrop
  preselected = selectable && status == orphan
  badges: orphan/linked/projectBase/unlinked по статусу; ambiguous при linked больше одного владельца;
          inUse при connections > 0; noPermission при !canDrop; sizeUnknown при size == nil; dumpFirst при needsDump
  ```
- [ ] **Step 1: Падающие тесты** — табличный:
  - сирота свободна → выбрана;
  - сирота с подключением → не выбирается, `.inUse`;
  - сирота без прав → не выбирается, `.noPermission`;
  - связанная → выбирается, не выбрана;
  - неоднозначная → `.ambiguous`, не выбрана;
  - `projectBase` → не выбирается;
  - `unlinked` → выбирается, не выбрана;
  - `size == nil` → `.sizeUnknown`;
  - `shop_development_ft9` → `.dumpFirst`, а `Shop_TEST_ft9` → нет.

  Отдельный тест `systemNeverSelectable`.
- [ ] **Step 2:** FAIL. **Step 3:** реализовать. **Step 4:** PASS.
- [ ] **Step 5: Commit** — `git commit -m "feat: database selection rules"`

---

### Task 6: Сканирование раздела баз

**Files:**
- Create: `Sources/DustpanCore/Postgres/DatabaseScanService.swift`
- Test: `Tests/DustpanCoreTests/DatabaseScanServiceTests.swift`

**Interfaces:**
- Consumes: задачи 1–5.
- Produces:
  ```swift
  public struct DatabaseItem: Identifiable, Equatable, Sendable {
    public struct ID: Hashable, Sendable { public var server: PostgresServer; public var oid: UInt32 }
    public var id: ID; public var name: String; public var serverMajor: Int
    public var size: Int64          // 0, если неизвестен
    public var row: DatabaseRow; public var status: DatabaseLinkStatus; public var verdict: DatabaseVerdict }
  public enum ServerState: Equatable, Sendable { case ok(major: Int), needsPassword, failed(String) }
  public struct DatabaseScanReport: Equatable, Sendable {
    public var items: [DatabaseItem]                       // без system; по серверу, затем по имени
    public var servers: [PostgresServer: ServerState]
    public var missingTool: String?                        // "psql", если не найден; тогда servers и items пусты
    public var inventoryComplete: Bool                     // false → в интерфейсе «связь не проверена»
    public var skippedNonUTF8: Int }
  public struct DatabaseScanService: Sendable {
    public init(discovery: PostgresServerDiscovery, tools: PostgresTools, runner: CommandRunning,
                inventory: @escaping @Sendable () async -> RepoInventoryResult)
    public func scan() async -> DatabaseScanReport
  }
  ```
- Порядок работы:
  1. найти `psql`;
  2. найти серверы;
  3. параллельно (не больше 4 сразу) получить `serverMajor` и `databases` каждого сервера;
  4. вместе с этим прочитать инвентарь;
  5. построить один `DatabaseNameMatcher` по именам баз со всех серверов, потому что префикс — соглашение проекта, а не сервера;
  6. вычислить статус и вердикт каждой базы.

  `PostgresError.needsPassword` даёт `.needsPassword`, другая ошибка — `.failed(первая строка)`. Отказ одного сервера не останавливает остальные.
- [ ] **Step 1: Падающие тесты** на кластере и `GitFixture`:
  - `orphanIsPreselectedLinkedIsNot`. Репозиторий с деревом `ft-11`, базы `t<uuid8>_test_ft11`, `t<uuid8>_test_ft99` и `t<uuid8>_test`. Ожидание:
    - `ft99` — сирота, выбрана;
    - `ft11` — связана;
    - база без суффикса — `projectBase`.

    Остальные базы кластера тест не проверяет: фильтр по префиксу `t<uuid8>`.
  - `incompleteInventoryPreselectsNothing`: инвентарь с `failedRepos` → ни одна база теста не выбрана, `inventoryComplete == false`.
  - `missingPsql`: пустые каталоги поиска → `missingTool == "psql"`, пустые списки.
  - `oneServerFailingKeepsOthers`: discovery видит сокет кластера и поддельный сокет без сервера (обычный сокет, к которому никто не подключается, во временном каталоге) → первый `.ok`, второй `.failed`, базы первого на месте.
  - `passwordServer`: `withPasswordServer` → `.needsPassword`.
- [ ] **Step 2:** FAIL. **Step 3:** реализовать. **Step 4:** PASS.
- [ ] **Step 5: Commit** — `git commit -m "feat: scan Postgres databases with orphan analysis"`

---

### Task 7: Удаление базы с дампом и повторной проверкой

**Files:**
- Create: `Sources/DustpanCore/Postgres/PostgresDumper.swift`, `DatabaseRemover.swift`, `DatabaseCleanupExecutor.swift`
- Test: `Tests/DustpanCoreTests/DatabaseRemoverTests.swift`, `DatabaseCleanupExecutorTests.swift`

**Interfaces:**
- Consumes: задачи 1–6, `Trashing`, `TestTrash`, `FreeSpace` (план 1).
- Produces:
  ```swift
  public struct PostgresDumper: Sendable {
    public init(runner: CommandRunning)
    /// pg_dump -Fc -w --no-password -f <file> --dbname=<conninfo(server, name)>, с защитой задачи 2 (без PGOPTIONS только-чтение не нужен: pg_dump читает сам).
    public func dump(_ name: String, on server: PostgresServer, using pgDump: URL, to file: URL) async throws
  }
  public enum DatabaseFailure: Equatable, Sendable {
    case inUse, gone, changedSinceConfirmation, notAllowed, noPermission, needsPassword
    case dumpToolMissing(serverMajor: Int), notEnoughSpaceForDump
    case dumpFailed(String?), dumpNotTrashed(path: String), failed(String?) }
  public struct DatabaseRemovalOutcome: Equatable, Sendable { public var dumpTrashedTo: URL?; public var dumpBytes: Int64 }
  public struct DatabaseRemover: Sendable {
    public init(client: PostgresClient, tools: PostgresTools, dumper: PostgresDumper, trash: Trashing,
                dumpDirectory: URL, freeSpace: @escaping @Sendable () -> Int64?, now: @escaping @Sendable () -> Date)
    /// `fresh` — matcher, построенный перед очисткой по свежему инвентарю и свежим именам (решение 7).
    public func remove(_ item: DatabaseItem, fresh: DatabaseNameMatcher) async throws -> DatabaseRemovalOutcome
  }
  public struct DatabaseCleanupResult: Equatable, Sendable {
    public var id: DatabaseItem.ID; public var name: String; public var outcome: DatabaseRemovalOutcome?; public var error: DatabaseFailure? }
  public struct DatabaseCleanupReport: Equatable, Sendable {
    public var results: [DatabaseCleanupResult]; public var freeBefore: Int64; public var freeAfter: Int64; public var dumpsTrashedBytes: Int64 }
  public struct DatabaseCleanupExecutor: Sendable {
    public init(remover: DatabaseRemover, client: PostgresClient, discovery: PostgresServerDiscovery,
                inventory: @escaping @Sendable () async -> RepoInventoryResult, freeSpaceAt: URL)
    public func clean(_ items: [DatabaseItem]) async -> DatabaseCleanupReport   // по одному в данном порядке; ошибка не останавливает остальные
  }
  ```
- `remove`, по шагам. Ошибка на любом шаге означает, что `DROP` не выполняется.
  ```text
  1. rows = client.databases(server); строка с тем же name:
       нет → gone; oid другой → changedSinceConfirmation; connections > 0 → inUse; !canDrop → noPermission
  2. s = fresh.status(of: name, …):
       system / projectBase → notAllowed
       linked(o) где o ⊄ владельцев из item.status (orphan/unlinked = пустое множество) → changedSinceConfirmation
  3. если needsDump(name):
       pg_dump = tools.pgDump(forServerMajor: item.serverMajor) ?? → dumpToolMissing
       freeSpace() < row.size (или size неизвестен) → notEnoughSpaceForDump
       файл <dumpDirectory>/<имя: [A-Za-z0-9._-], остальное "_">-<yyyyMMdd-HHmmss>.dump; ошибка pg_dump → dumpFailed(первая строка), частичный файл удалить
       trash(file) не удался → dumpNotTrashed(path:)
  4. client.drop: 55006 → inUse, 3D000 → gone, 42501 → noPermission, needsPassword → needsPassword, иное → failed(сообщение)
  ```
- Исполнитель:
  1. меряет `FreeSpace` до;
  2. один раз читает инвентарь и имена баз со всех серверов из `discovery`, как при сканировании: префиксы выводятся из тех же имён;
  3. строит `fresh` с `inventoryComplete` из свежего инвентаря;
  4. удаляет базы по одной;
  5. меряет место после. Неизмеренная сторона считается неизменной, как в `CleanupExecutor`.
- [ ] **Step 1: Падающие тесты** на кластере, `TestTrash` и временном `dumpDirectory`:
  - `dropsOrphanTestDatabaseWithoutDump`: база `t<uuid8>_test_ft9` → удалена, `dumpTrashedTo == nil`.
  - `dumpsNonTestDatabaseToTrashFirst`: база `t<uuid8>_dev_ft9` с таблицей и строкой → удалена. Дамп лежит в `TestTrash`, его размер > 0, `pg_restore --list` по нему перечисляет таблицу.
  - `recreatedDatabaseIsRefused`: снять `DatabaseItem`, удалить базу и создать заново с тем же именем → `changedSinceConfirmation`, база на месте.
  - `connectionAfterScanIsRefused`: `holdConnection` после сканирования → `inUse`, база на месте.
  - `newOwnerAfterScanIsRefused`: сирота по сканированию, затем в `GitFixture` создана ветка `ft-9`, `fresh` по новому инвентарю → `changedSinceConfirmation`.
  - `lostOwnerDoesNotBlock`: связанная с веткой `ft-9`, ветку удалили → удалена.
  - `noSuitableDumpTool`: `PostgresTools` с каталогом, где только `pg_dump` с версией ниже сервера (подставной runner для `--version`) → `dumpToolMissing(serverMajor:)`, база на месте.
  - `notEnoughSpace`: `freeSpace` возвращает 1 → `notEnoughSpaceForDump`, база на месте, дампа нет.
  - `trashFailureKeepsDatabase`: `TestTrash`, который бросает ошибку → `dumpNotTrashed(path:)`, файл есть по пути, база на месте.
  - `strangeNameDropsExactlyThat`: базы `t<uuid8>_test_ft9` и `t<uuid8>_test_ft9"; DROP DATABASE x; --` → удаляется только вторая, первая на месте.
  - Исполнитель:
    - `executorContinuesAfterFailure`: две базы, одна занята → у занятой `inUse`, вторая удалена;
    - `executorReportsDumpBytes`: `dumpsTrashedBytes` равен сумме `dumpBytes`.
- [ ] **Step 2:** FAIL. **Step 3:** реализовать. **Step 4:** `swift test --filter 'DatabaseRemover|DatabaseCleanupExecutor'` — PASS.
- [ ] **Step 5: Commit** — `git commit -m "feat: drop databases with dump, re-check and honest report"`

---

### Task 8: Раздел баз в окне

**Files:**
- Create: `Sources/Dustpan/Views/DatabaseCardView.swift`, `DatabaseRowView.swift`
- Rename: `Views/ConfirmUnsavedSheet.swift` → `Views/ConfirmCleanSheet.swift` (тип `ConfirmCleanSheet`)
- Modify: `AppServices.swift`, `AppModel.swift`, `DustpanApp.swift`, `Views/CleanupResultView.swift`, `Views/HeaderView.swift`, `Resources/Localizable.xcstrings`
- Test: `Tests/DustpanTests/AppModelTests.swift`, `Support/Fakes.swift`, `ScreenSnapshotTests.swift`, `LocalizationKeysTests.swift` (если перечисляет ключи), `__Snapshots__/`

**Interfaces:**
- Consumes: `DatabaseScanReport`, `DatabaseItem`, `DatabaseCleanupReport` и живые типы задач 4–7.
- Produces (цель `Dustpan`):
  ```swift
  protocol DatabaseScanning: Sendable { func scan(roots: [URL]) async -> DatabaseScanReport }
  protocol DatabaseCleaning: Sendable { func clean(_ items: [DatabaseItem], roots: [URL]) async -> DatabaseCleanupReport }
  struct LiveDatabaseScanner: DatabaseScanning      // PostgresServerDiscovery(), PostgresTools(runner:), RepoInventoryReader
  struct LiveDatabaseCleaner: DatabaseCleaning      // dumpDirectory ~/Library/Caches/io.github.arshev.dustpan/dumps, FileManagerTrash
  // Оба берут каталоги сокетов из DUSTPAN_PG_SOCKET_DIRS (через ":", только для отладки, как DUSTPAN_ROOTS),
  // иначе /tmp. Окружение передаётся так же, как в AppModel(environment:).
  /// Итог одной очистки по обоим разделам: место меряется до первого и после последнего.
  struct CleanupSummary: Equatable {
    var databases: DatabaseCleanupReport?; var worktrees: CleanupReport?
    var freeBefore: Int64; var freeAfter: Int64; var freedBytes: Int64 { max(0, freeAfter - freeBefore) }
    var trashedBytes: Int64 }   // деревья + дампы
  ```
  В `AppModel`:
  - `databaseReport: DatabaseScanReport?`, `databaseSelection: Set<DatabaseItem.ID>`, `pendingDatabases: [DatabaseItem]`;
  - `cleanupReport: CleanupReport?` заменяется на `cleanupSummary: CleanupSummary?`;
  - `init` получает `databaseScanner:` и `databaseCleaner:` с живыми значениями по умолчанию.
- Поведение:
  - `scan()` запускает оба сканирования параллельно (`async let`). Предвыбор баз — `verdict.preselected`.
  - `toggleDatabase(_:)` не выбирает невыбираемое.
  - `selectedBytes`, `freeableBytes` и `foundBytes` в шапке складывают оба раздела. Для `freeableBytes` берутся базы с `selectable`.
  - `clean()`: если выбрана хоть одна база или дерево с `requiresConfirmation`, открывается общий `ConfirmCleanSheet`.
  - `confirmClean()`: сначала `databaseCleaner.clean`, потом `cleaner.clean` для деревьев (решение 8), затем `CleanupSummary` и пересканирование обоих разделов с сохранением выбора.
  - `cancelClean()` ничего не удаляет.
- Экран:
  - **Карточка «Базы (Postgres)»** под карточкой Worktree, в том же стиле. Иконка `cylinder.split.1x2`. В шапке — число выбранных и размер найденного.
  - **Строка:** галочка, имя базы, под ним серым «Postgres 17 · 5434» и связь. Связь выглядит так:
    - «похоже на shop / ft-212» — для дерева: имя репозитория / имя каталога;
    - «похоже на ветку fix/ft-300»;
    - «похоже на: ft-267, ft-2678» — при неоднозначности.

    Справа — размер или «—» и значки: «сирота», «база проекта», «без соглашения об именах», «используется», «нет прав», «дамп в Корзину».
  - **Заметки под карточкой:**
    - «psql не найден — установите Postgres.app или Homebrew postgresql»;
    - «<сервер>: нужен пароль — dustpan не подбирает пароли»;
    - «<сервер>: <ошибка>»;
    - «Связь не проверена: git не найден или репозиторий не прочитан» при `!inventoryComplete`;
    - «Связь угадана по имени базы» — всегда, когда есть строки;
    - «N баз с именем не в UTF-8 не показаны».

    Если серверов нет: «Локальных серверов Postgres не найдено».
  - **`ConfirmCleanSheet`:**
    - секция деревьев, как была;
    - ниже секция «Базы удаляются безвозвратно» с оранжевым значком: список выбранных баз с размерами и сервером, у баз с `dumpFirst` — «дамп в Корзину», итог «Всего N ГБ»;
    - заголовок для смеси — «Check before deleting»;
    - кнопки «Удалить» и «Отмена».
  - **`CleanupResultView`** берёт `CleanupSummary`:
    - счётчик освобождённого по `freedBytes`, строка о Корзине по `trashedBytes`;
    - по базам: «Дамп <имя> — в Корзине» и «Не удалось удалить базу <имя>: <причина>»;
    - причина — локализованная строка на каждый случай `DatabaseFailure`, для `dumpToolMissing` с версией, для `dumpNotTrashed` с путём;
    - правило заголовка (всё / часть / ничего) — по обоим разделам вместе.
- Строки (en + ru, с формами множественного числа там, где есть число):
  - заголовки и подписи: `Databases (Postgres)`, `%lld selected` (уже есть — переиспользовать), `Postgres %lld · %lld`, `looks like %@ / %@`, `looks like branch %@`, `looks like: %@`;
  - значки: `orphan`, `project database`, `no naming convention`, `in use`, `no permission`, `dump to Trash`;
  - заметки: `psql not found — install Postgres.app or Homebrew postgresql`, `%@: password required — dustpan does not guess passwords`, `Links not checked: git not found or a repository could not be read`, `Links are guessed from database names`, `No local Postgres servers found`, `%lld databases with non-UTF-8 names are not shown`;
  - подтверждение: `Databases are deleted permanently`, `Total %@`, `Delete`;
  - итог: `Dump of %@ is in the Trash`, `Could not delete database %@: %@` и причины.
- [ ] **Step 1: Падающие тесты** `AppModelTests` с подставными `DatabaseScanning`/`DatabaseCleaning` в `Fakes.swift`:
  - `scanRunsBothSectionsAndPreselectsOrphans`;
  - `databaseSelectionAddsToTotals` (`selectedBytes`, `freeableBytes`);
  - `selectingDatabaseAlwaysAsksToConfirm` (`pendingDatabases` не пуст, cleaner не вызван);
  - `cancelRemovesNothing`;
  - `confirmCleansDatabasesThenWorktrees`: фейки пишут порядок вызовов в общий журнал → `["databases", "worktrees"]`;
  - `summaryMeasuresAcrossBoth`: `freeBefore` из отчёта баз, `freeAfter` из отчёта деревьев;
  - `cannotToggleUnselectable`;
  - `rescanKeepsDatabaseSelection`.
- [ ] **Step 2:** FAIL. **Step 3:** реализовать модель, сервисы, виды, строки. **Step 4:** `swift test` — PASS, `scripts/check-localization.sh` — код 0.
- [ ] **Step 5: Снимки.** Новые снимки в `ScreenSnapshotTests` (light/dark × en/ru):
  - `resultsWithDatabases`: сирота, связанная, неоднозначная, используется, база проекта, нужен пароль у второго сервера;
  - `confirmationSheetWithDatabases`: дерево с несохранённым и две базы, одна с дампом;
  - `cleanupWithDatabaseFailure`.

  Записать с `DUSTPAN_RECORD_SNAPSHOTS=1` на машине автора и просмотреть каждую PNG глазами: обрезанный текст, перенос, тёмная тема. Затем без флага — PASS. Старые снимки, которые изменились из-за новой карточки, перезаписать осознанно и перечислить в отчёте.
- [ ] **Step 6: Проверка глазами на живом приложении.** Только на тестовом кластере, не на серверах автора:
  - поднять кластер из задачи 1 (скрипт в scratchpad) с базами `demo_test`, `demo_test_ft12`, `demo_test_ft77`, `demo_dev_ft77`;
  - сделать синтетический репозиторий `demo` с деревом `ft-12`;
  - запустить `build/dustpan.app` с `DUSTPAN_ROOTS=<папка>` и `DUSTPAN_PG_SOCKET_DIRS=<каталог сокета кластера>`: с ней приложение не смотрит в `/tmp` и не видит серверы автора;
  - проверить, что `ft77` отмечены, `ft12` нет;
  - удалить с подтверждением: база `demo_dev_ft77` должна оказаться дампом в Корзине.

  Снимки до и после показать автору. Дамп после проверки удалить из Корзины, явно по имени.
- [ ] **Step 7: Commit** — `git commit -m "feat: Postgres section in the window with confirmation and result"`

---

### Task 9: Спека, README, итоговая проверка

**Files:**
- Modify: `docs/superpowers/specs/2026-12-14-dustpan-design.md` (раздел «Базы Postgres»), `README.md`

- [ ] **Step 1:** В спеке переписать раздел «Базы Postgres» по реализованному: решения 1–11 этого плана с пометкой *(решение агента, уточнено при реализации)*. Отдельно — абзац о неоднозначном суффиксе (решение 4) с примером `ft2678`.
- [ ] **Step 2:** В README в список возможностей добавить базы Postgres, в «Development» — что тестам нужен Postgres (Postgres.app или `brew install postgresql@17`), иначе тесты кластера пропускаются, а `DUSTPAN_REQUIRE_POSTGRES=1` делает их обязательными.
- [ ] **Step 3:** Полная проверка:
  - `swift build`;
  - `DUSTPAN_REQUIRE_POSTGRES=1 swift test --enable-code-coverage`;
  - `scripts/check-localization.sh`;
  - `scripts/coverage.sh` — пороги 95/85 выдержаны;
  - `scripts/bundle-app.sh` и `scripts/smoke-launch.sh`.

  После прогона на машине не должно остаться процессов `postgres` из `/tmp/dp-pg-*` и самих каталогов: `pgrep -fl dp-pg` пусто, `ls -d /tmp/dp-pg-*` пусто.
- [ ] **Step 4: Commit** — `git commit -m "docs: Postgres rules as implemented"`
