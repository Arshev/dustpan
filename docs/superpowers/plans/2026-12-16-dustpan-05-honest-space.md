# dustpan, план 5: честная цифра места — план реализации

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Цифры dustpan совпадают с тем, что реально освободится. Клоны APFS не завышают размер, сканирование быстрее и не зависает на запросе macOS о данных других приложений. После очистки dustpan предлагает удалить из Корзины только свои файлы и объясняет, когда место держит снимок Time Machine.

**Architecture:**

- **Размер дерева.** `SizeCalculator` переписан на `getattrlistbulk`: один системный вызов на пачку записей вместо `resourceValues` на каждый файл. Полные клоны он узнаёт по `ATTR_CMNEXT_CLONEID` и `ATTR_CMNEXT_CLONE_REFCNT`. Возвращает `TreeSize` — байты и признак «верхняя оценка». Признак доходит до строк и кнопки «Очистить» как «до N».
- **Данные других приложений.** Новый `AppDataProbe` с ограничением по времени проверяет, читаются ли `~/Library/Containers` и `~/Library/Group Containers`. Пока macOS ждёт ответа пользователя, сканеры обходят эти папки и ставят флаг. Шапка объясняет, что делать.
- **Корзина.** `TrashRecorder` сразу после очистки запоминает, что и куда ушло в Корзину: путь, устройство и inode. `TrashPurger` удаляет из Корзины только эти объекты, и только если они не подменены.
- **Снимки.** `TmutilSnapshots` читает `tmutil listlocalsnapshots /`. Чистая функция решает, показывать ли строку про снимок Time Machine.
- **Приложение.** Всё сводит `AppModel`; `CleanupResultView` показывает результат.

**Tech Stack:** Swift 6.4 (Xcode 27.2), SwiftUI, Swift Testing, SwiftPM, Darwin (`getattrlistbulk`, `open`, `lstat`, `statfs`). Сторонних зависимостей нет.

**Spec:** `docs/superpowers/specs/2026-12-14-dustpan-design.md`:
- цель 7;
- раздел «Честная цифра места»: блоки, жёсткие ссылки, клоны APFS, `statfs` до и после, Корзина, снимки Time Machine;
- «Что решено о том, как строим»: полный доступ к диску, «без доступа работает с тем, что видит, и честно показывает, что пропущено»;
- «Экран»: «строка о Корзине и снимках, если они что-то держат».

Уже сделано в планах 1–4 и здесь не повторяется:
- размер по занятым блокам;
- жёсткие ссылки один раз;
- вложенное не дважды (`outermostTotal`);
- `statfs` до и после;
- строка «N в Корзине».

Отложенное из планов 3–4, которое входит сюда:
- быстрый подсчёт размеров;
- зависание всего сканирования на запросе macOS «доступ к данным других приложений».

**Ветка:** `plan-5-honest-space` от `plan-4-apps`. План 5 меняет экран результата и `AppModel`, которые трогал план 4, а PR #4 ещё не влит. После мержа PR #4 ветку переносят на `main`: `git rebase --onto main plan-4-apps plan-5-honest-space`. Push и PR — по команде автора, мерж — только автор.

## Global Constraints

- **Всё из Global Constraints планов 1–4 действует:**
  - macOS 14, Swift 6 strict concurrency, без зависимостей;
  - `Process` без шелла;
  - строки только через `Localizable.xcstrings` (en + ru, множественное число) с `bundle: .module`;
  - только синтетические имена в тестах и примерах;
  - тесты не трогают настоящую Корзину, настоящую домашнюю папку и настоящий `/Applications`;
  - тесты не вызывают `NSWorkspace.recycle`, `terminate` и Spotlight.
- **Тесты не запускают `tmutil` и не открывают `~/Library/Containers`.** Снимки идут через протокол `SnapshotListing`, проверка доступа — через протокол `AppDataProbing` с подставным `opener`.
- **dustpan не удаляет снимки сам.** Он только показывает команду `tmutil deletelocalsnapshots /`.
- **Из Корзины удаляется только то, что dustpan сам туда положил в этой же сессии, и только после окна «навсегда».** Остальное содержимое Корзины не читается и не трогается.
- **Подсчёт размера только читает.** Никаких записей и смены атрибутов, симлинки не проходятся.
- Сеть не используется.
- Покрытие:
  - `scripts/coverage.sh`: Core ≥ 95 %, всего ≥ 85 %;
  - `scripts/check-localization.sh` без ошибок;
  - `scripts/bundle-app.sh` и `scripts/smoke-launch.sh` проходят.

## Решения строителя (rulings)

1. **Клоны APFS — по идентификатору клона, не по `ATTR_CMNEXT_PRIVATESIZE`.** Спека называет `ATTR_CMNEXT_PRIVATESIZE`. Но по `man getattrlist` он считает байты, «не запертые в клоне *или снимке*». Проверено на этой машине: при локальном снимке Time Machine обычный файл, созданный до снимка, даёт `private 0`. Значит, с этим атрибутом почти все размеры показывались бы как ноль, и это неправда: место вернётся, когда система удалит снимок.

   Правило подсчёта для обычного файла с `ATTR_CMNEXT_CLONE_REFCNT > 1`:
   - файлы группируются по `ATTR_CMNEXT_CLONEID`;
   - если в одном измеряемом дереве лежат все `refcnt` членов группы, группа считается один раз;
   - иначе файл даёт 0: его блоки держит клон снаружи.

   Частичные клоны (общая часть блоков после правки файла) не распознаются. Цена:
   - их размер завышен;
   - два выбранных объекта, у которых клоны только друг в друге, считаются по нулю, хотя вместе освободят место;
   - правду в обоих случаях показывает `statfs` после очистки.

   Расхождение со спекой записывается в спеку (задача 7).
2. **Верхняя оценка.** Дерево — верхняя оценка («до N»), если на томе с клонами (`volumeSupportsFileCloningKey == true`) хотя бы для одного обычного файла не пришли `CLONEID` и `CLONE_REFCNT`. На томе без клонов размер точный.

   Признак есть у строк Мусора и Разработки, хвостов, пакетов приложений и деревьев Worktree. Есть он и у кнопки «Очистить», если среди выбранного есть такая оценка. Итоги групп и карточек не меняются: в шапке уже написано «Можно освободить до». Цена: сумма группы без «до» может быть завышена.
3. **Не переходить на другой том.** Подпапка, чей `st_dev` после открытия отличается от корня, не считается и не обходится: смонтированный образ, сетевой том. Цена: тома, смонтированные внутри дерева, не входят в размер. Это совпадает со спекой: «смонтированные образы симуляторов не складываются с файлами образов».
4. **Как обходить дерево.**
   - Корень приводится к `realpath`; каждая подпапка открывается `open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)`.
   - Одновременно открыт один дескриптор: папка читается целиком (все пачки `getattrlistbulk`), закрывается, потом обходятся её подпапки.
   - Опции: `FSOPT_ATTR_CMN_EXTENDED | FSOPT_PACK_INVAL_ATTRS`.
   - Жёсткие ссылки (`ATTR_FILE_LINKCOUNT > 1`) — один раз по `ATTR_CMN_FILEID`, как раньше.
   - Папка, которую нельзя открыть или прочитать (`EACCES`, `EPERM`, `ENOENT` в гонке), пропускается. Нечитаемый корень бросает ошибку, как раньше.
   - Размер записи — `ATTR_FILE_ALLOCSIZE`; сами папки дают 0, как сейчас.
5. **Данные других приложений.**
   - Перед обходом `~/Library/Containers` и `~/Library/Group Containers` сканер спрашивает `AppDataProbing.access(_:)`. Проверка — `opendir` и один `readdir` на отдельном `Thread`, ждём до 2 с.
   - Ответ: `.readable` (в том числе если папки нет); `.denied` (`EPERM`/`EACCES`), идёт по существующему пути «нужен полный доступ к диску»; `.pending` — время вышло.
   - При `.pending` пропускаются:
     - группа «Кэши контейнеров»;
     - размер `Docker.raw`;
     - хвосты в папках `Containers` и `Group Containers`.

     Отчёт получает `appDataPending = true`, а шапка — строку с объяснением.
   - Зависший поток не убивается: он закончится сам, когда пользователь ответит.

   Цена: пока запрос не отвечен, эти хвосты не предлагаются. Это безопасная сторона.
6. **Что запоминается для Корзины.** Объекты, ушедшие в Корзину в этой очистке:
   - деревья Worktree;
   - файлы с действием `.trash`;
   - пакеты приложений;
   - хвосты приложений.

   Запоминаются путь в Корзине, `st_dev`, `st_ino`, размер из сканирования и название. Запись делается сразу после очистки, если `lstat` пути удался и путь — прямой потомок папки Корзины, которую macOS даёт для него: `FileManager.url(for: .trashDirectory, in: .userDomainMask, appropriateFor:)`. Объекты без известного места в Корзине не предлагаются, а считаются в строке «N объектов не найдено в Корзине».

   **Дампы баз не предлагаются к удалению из Корзины**: это единственный путь назад к удалённой базе. Цена: они занимают место, пока пользователь сам не очистит Корзину.
7. **Удаление из Корзины.** Только по кнопке и после окна «навсегда». Перед каждым объектом проверяется:
   - путь всё ещё прямой потомок папки Корзины;
   - `lstat`: тот же `st_dev` и `st_ino`;
   - `realpath` равен пути.

   Если что-то не так — отказ без удаления: `.changed` или `.notInTrash`. `ENOENT` — `.gone`: пользователь сам очистил Корзину или вернул объект, это не ошибка. Удаление — `FileManager.removeItem`, он не идёт по симлинкам. Свободное место меряется до и после. Ошибка одного объекта не останавливает остальные.
8. **Записи живут в памяти** до следующего ручного сканирования или выхода из приложения. Цена: после перезапуска dustpan не помнит, что положил в Корзину.
9. **Снимки Time Machine.** `tmutil listlocalsnapshots /`, таймаут 10 с.
   - В счёт идут строки вида `com.apple.TimeMachine.*.local`. Строка, где есть `dataless` в любом регистре, не считается.
   - Ошибка или таймаут — `nil`, строки о снимке нет.
   - Строку показываем, когда ожидалось освободить сразу не меньше 1 МиБ, освобождено меньше половины ожидаемого, и снимки есть.
   - Ожидаемое сразу — сумма:
     - `freedByTruncate` обнулённых логов;
     - размеры удалённых симуляторов;
     - размеры удалённых баз;
     - размеры объектов, удалённых из Корзины.

     Корзина в эту сумму не входит: про неё отдельная строка.
10. **Порядок после удаления из Корзины.**
    - Отчёт об удалении из Корзины добавляется в ту же сводку.
    - `freeAfter` сводки берётся из него.
    - Ожидаемое сразу растёт на удалённое.
    - Снимки читаются заново.

## Review Focus

1. **Клон внутри дерева и его пара снаружи; пара целиком внутри.** Снаружи → 0 байт, внутри → один раз. Тесты `SizeCalculatorTests.clonePairInsideCountedOnce`, `cloneWithPartnerOutsideCountsZero` (задача 1).
2. **Объект в Корзине подменили:** вернули и положили другой с тем же именем, заменили симлинком. Удаление отказывает. Тесты `TrashPurgerTests.replacedItemIsRefused`, `symlinkInTrashIsRefused` (задача 4).
3. **Пользователь уже очистил Корзину или вернул объект** — «уже нет», не ошибка, остальные удаляются. Тест `TrashPurgerTests.alreadyGoneIsNotAnError` (задача 4).
4. **Запрос macOS висит** — сканирование заканчивается, контейнеры пропущены, флаг стоит. Тесты `AppDataProbeTests.hangingOpenIsPending`, `HomeScannerTests.pendingAppDataSkipsContainerCaches`, `AppScannerTests.pendingAppDataSkipsContainerLeftovers` (задача 3).
5. **`df` почти не изменился при снимке; снимки только `dataless`.** Строка есть в первом случае и нет во втором. Тесты `SnapshotTests.datalessLinesIgnored`, `SnapshotTests.holdsSpaceRule`, `AppModelTests.snapshotLineAfterPoorFree` (задачи 5, 6).

---

### Task 1: Быстрый подсчёт размера с клонами

**Files:**
- Modify: `Sources/DustpanCore/Disk/SizeCalculator.swift` (переписать)
- Create: `Sources/DustpanCore/Disk/BulkDirectoryReader.swift`
- Test: `Tests/DustpanCoreTests/SizeCalculatorTests.swift`, `Tests/DustpanCoreTests/Support/FoundationSizeOracle.swift`, `Tests/DustpanCoreTests/SizeCalculatorBenchTests.swift`

**Interfaces:**
- Produces:
  - `public struct TreeSize: Equatable, Sendable { public var bytes: Int64; public var isUpperBound: Bool }`
  - `SizeCalculator.measure(_ url: URL) throws -> TreeSize`
  - `SizeCalculator.allocatedSize(of:)` остаётся и возвращает `measure(url).bytes`, чтобы старые вызовы работали.
  - Внутренний `struct BulkEntry { name: String; type: fsobj_type_t; fileID: UInt64; linkCount: UInt32; allocated: Int64; cloneID: UInt64?; cloneRefcount: UInt32? }`
  - `BulkDirectoryReader.read(fd: Int32) throws -> [BulkEntry]`: все пачки одной папки.
  - Для тестов: `SizeCalculator(volumeSupportsCloning: (URL) -> Bool)` с живым значением по умолчанию (`volumeSupportsFileCloningKey`) и `SizeCalculator(readEntries:)` для подмены чтения.

- [ ] **Step 1: Перенести старый обход в тесты как эталон.** `FoundationSizeOracle.allocatedSize(of:)` — дословная копия нынешнего `SizeCalculator.allocatedSize`.
- [ ] **Step 2: Написать падающие тесты.** Существующие семь тестов остаются. Новые:
  - `matchesOracleWithoutClones`. Фикстура:
    - вложенные папки;
    - жёсткая ссылка;
    - симлинк на файл и на папку;
    - разреженный файл;
    - файл с ресурсной вилкой (`setxattr` `com.apple.ResourceFork`);
    - сжатый файл (`/usr/bin/ditto --hfsCompression`).

    Ожидание: `measure(root).bytes == FoundationSizeOracle.allocatedSize(of: root)` и `isUpperBound == false`. Файлы пишутся данными, а не копируются: `copyItem` на APFS делает клоны.
  - `clonePairInsideCountedOnce`: файл 4 МиБ и его клон (`clonefile`) в одном дереве → `bytes` равен размеру одного файла.
  - `cloneWithPartnerOutsideCountsZero`: файл 4 МиБ в `root/a`, клон в соседней папке вне `root` → `measure(root).bytes == 0`; `measure(родителя обоих)` → 4 МиБ.
  - `missingCloneAttributesOnCloningVolumeIsUpperBound`: подставной `readEntries` отдаёт файл без `cloneID`/`cloneRefcount`, `volumeSupportsCloning` → true. Ожидание: `isUpperBound == true`, файл посчитан целиком.
  - `missingCloneAttributesOnPlainVolumeIsExact`: то же с `volumeSupportsCloning` → false → `isUpperBound == false`.
  - `deepTreeKeepsOneDescriptorOpen`: дерево глубиной 300 папок считается без ошибки (лимит дескрипторов GUI-приложения — 256).
- [ ] **Step 3: Запустить тесты** — `swift test --filter SizeCalculatorTests`. Ожидание: новые тесты не собираются или падают.
- [ ] **Step 4: Реализовать** `BulkDirectoryReader` и `SizeCalculator.measure` по ruling 1–4.
  - Атрибуты:
    - `ATTR_CMN_NAME | ATTR_CMN_RETURNED_ATTRS | ATTR_CMN_OBJTYPE | ATTR_CMN_FILEID`;
    - `ATTR_FILE_LINKCOUNT | ATTR_FILE_ALLOCSIZE`;
    - в `forkattr`: `ATTR_CMNEXT_CLONEID | ATTR_CMNEXT_CLONE_REFCNT`.
  - Буфер 256 КиБ, разбор по `returned_attrs` записи.
  - Константы в Swift бывают разных целых типов: собрать маски через `attrgroup_t(truncatingIfNeeded:)`.
  - `EINTR` — повторить вызов.
- [ ] **Step 5: Тест скорости (не в CI)** — `SizeCalculatorBenchTests.bulkIsFasterThanOracle`, `.enabled(if: env DUSTPAN_BENCH == "1")`. Дерево из 20 000 файлов в 400 папках; оба способа по 3 раза. Печатает медианы и проверяет, что новый быстрее эталона хотя бы вдвое.
- [ ] **Step 6: Прогнать** `swift test --filter SizeCalculator` и `DUSTPAN_BENCH=1 swift test -c release --filter SizeCalculatorBenchTests`. Ожидание: всё PASS, в выводе две медианы. Медианы записать в отчёт задачи.
- [ ] **Step 7: Полный прогон** `DUSTPAN_REQUIRE_POSTGRES=1 swift test`. Ожидание: PASS, размеры в остальных тестах не изменились.
- [ ] **Step 8: Commit** — `git commit -m "feat: size trees with getattrlistbulk, count full APFS clones once"`

### Task 2: «до N» в строках и на кнопке

**Files:**
- Modify:
  - `Sources/DustpanCore/Files/FileItem.swift`;
  - `Sources/DustpanCore/Worktree/WorktreeScanService.swift` (`WorktreeItem`);
  - `Sources/DustpanCore/Apps/AppItem.swift`.
- Modify (сканеры):
  - `HomeScanner.swift`, `ProjectArtifactScanner.swift`, `SimulatorScanner.swift`, `FileScanService.swift` (`DockerInfo` не трогать);
  - `AppScanner.swift`, `WorktreeScanService.swift`.
- Modify (вид):
  - `Sources/Dustpan/AppModel.swift`;
  - `Views/FileGroupRowView.swift`, `Views/WorktreeRowView.swift`, `Views/AppRowView.swift`, `Views/CleanBarView.swift`;
  - `Resources/Localizable.xcstrings`.
- Test: `HomeScannerTests`, `AppScannerTests`, `AppModelTests`, `ScreenSnapshotTests`.

**Interfaces:**
- Consumes: `SizeCalculator.measure(_:) -> TreeSize` (задача 1).
- Produces:
  - поля `FileItem.sizeIsUpperBound: Bool = false`, `WorktreeItem.sizeIsUpperBound: Bool = false`, `AppItem.bundleSizeIsUpperBound: Bool = false` — параметры `init` с умолчанием в конце;
  - `AppModel.selectedBytesIsUpperBound: Bool`;
  - в цели `Dustpan`: `func formattedBytes(_ bytes: Int64, upperBound: Bool) -> String`.

- [ ] **Step 1: Падающие тесты:**
  - `HomeScannerTests.upperBoundSizeIsCarried`: подставной `SizeCalculator` с `isUpperBound` → у элемента `sizeIsUpperBound`;
  - `AppScannerTests.upperBoundBundleIsCarried`;
  - `AppModelTests.cleanButtonSaysUpToWhenAnySelectedIsUpperBound`: два выбранных файла, один с оценкой → `selectedBytesIsUpperBound == true`; снять его → false.
- [ ] **Step 2: Запустить** — FAIL.
- [ ] **Step 3: Реализовать.**
  - Сканеры зовут `measure` и переносят признак.
  - Строки и кнопка показывают `formattedBytes(_:upperBound:)`.
  - Строка каталога: en `up to %@`, ru `до %@`.
  - Кнопка: «Очистить» + та же форма.
  - Итоги групп и карточек не трогать (ruling 2).
- [ ] **Step 4: Снимок экрана** — `ScreenSnapshotTests.upperBoundRow`: строка Мусора с оценкой, записать `DUSTPAN_RECORD_SNAPSHOTS=1`, затем прогон без записи. Остальные снимки не должны измениться.
- [ ] **Step 5: Прогон** — `DUSTPAN_REQUIRE_POSTGRES=1 swift test` и `scripts/check-localization.sh`. Ожидание: PASS.
- [ ] **Step 6: Commit** — `git commit -m "feat: show sizes that are only an upper bound as up to N"`

### Task 3: Запрос macOS о данных других приложений не держит сканирование

**Files:**
- Create: `Sources/DustpanCore/Disk/AppDataProbe.swift`
- Modify:
  - `Sources/DustpanCore/Files/HomeScanner.swift`, `FileScanService.swift`, `FileItem.swift` (`FileScanReport`);
  - `Sources/DustpanCore/Apps/AppScanner.swift`, `AppItem.swift` (`AppScanReport`);
  - `Sources/Dustpan/AppServices.swift`, `AppModel.swift`, `Views/HeaderView.swift`, `Resources/Localizable.xcstrings`.
- Test: `Tests/DustpanCoreTests/AppDataProbeTests.swift`, `HomeScannerTests`, `FileScanServiceTests`, `AppScannerTests`, `AppModelTests`, `ScreenSnapshotTests`.

**Interfaces:**
- Produces:
  - `public enum AppDataAccess: Equatable, Sendable { case readable, denied, pending }`
  - `public protocol AppDataProbing: Sendable { func access(_ folder: URL) async -> AppDataAccess }`
  - `public struct AppDataProbe: AppDataProbing`:
    - `public static let deadline: Duration = .seconds(2)`;
    - `init(deadline: Duration = deadline, opener: @escaping @Sendable (String) -> Int32 = AppDataProbe.openAndReadOne)`. `opener` возвращает 0 или `errno`.
  - `HomeScanner.scan(usage:appDataPending:)`: `appDataPending: Bool = false`.
  - `FileScanReport.appDataPending: Bool`, `AppScanReport.appDataPending: Bool`; `FileScanService` и `AppScanner` получают `appData: any AppDataProbing` в `init`.
  - `AppModel.appDataPending: Bool` — флаг любого из двух отчётов.

- [ ] **Step 1: Падающие тесты:**
  - `AppDataProbeTests`:
    - `hangingOpenIsPending`: `opener` спит 10 с, `deadline` 0,2 с → `.pending` меньше чем за 1 с;
    - `permissionErrorIsDenied`: `EPERM` → `.denied`;
    - `missingFolderIsReadable`: `ENOENT` → `.readable`;
    - `quickOpenIsReadable`.
  - `HomeScannerTests.pendingAppDataSkipsContainerCaches`: в синтетическом доме есть `Library/Containers/x.y.z/Data/Library/Caches` с данными; `scan(usage:appDataPending: true)` не даёт элементов группы `containerCaches` и не помечает их как пропущенные или недоступные.
  - `FileScanServiceTests.pendingAppDataSetsFlagAndSkipsDocker`: подставной проб `.pending` → `report.appDataPending`, `docker == nil`.
  - `AppScannerTests.pendingAppDataSkipsContainerLeftovers`: хвосты в `Containers/I` и `Group Containers/group.I` не появляются, `appDataPending == true`; хвост в `Caches/I` есть.
  - `AppModelTests.appDataPendingIsShown`.
- [ ] **Step 2: Запустить** — FAIL.
- [ ] **Step 3: Реализовать по ruling 5.**
  - `opener` выполняется на новом `Thread`, не в пуле задач: блокирующий вызов в пуле занял бы его поток навсегда.
  - Ответ приходит через продолжение, которое возобновляется один раз (как `ResumeOnce` в `UsageProbe.swift`), в гонке с `Task.sleep(for: deadline)`.
  - Живой `openAndReadOne`: `opendir`, один `readdir`, `closedir`; вернуть 0 или `errno`.
  - `FileScanService` и `AppScanner` спрашивают оба корня параллельно.
- [ ] **Step 4: Шапка.** При `appDataPending` под строкой свободного места — значок `hand.raised` и текст:
  - en: `macOS is asking whether dustpan may read other apps' data. Answer the prompt, then scan again.`
  - ru: `macOS спрашивает, можно ли dustpan читать данные других приложений. Ответьте на запрос и просканируйте снова.`

  Снимок `ScreenSnapshotTests.appDataPendingHeader` записать и проверить.
- [ ] **Step 5: Прогон** — полный `swift test`, `scripts/check-localization.sh`. Ожидание: PASS.
- [ ] **Step 6: Commit** — `git commit -m "fix: a pending macOS prompt for other apps' data no longer stalls the scan"`

### Task 4: Запись о Корзине и удаление из неё только своего

**Files:**
- Create: `Sources/DustpanCore/Disk/TrashPurger.swift`
- Test: `Tests/DustpanCoreTests/TrashPurgerTests.swift`

**Interfaces:**
- Produces:
  - `public struct TrashRecord: Equatable, Sendable { public var path: URL; public var device: UInt64; public var inode: UInt64; public var bytes: Int64; public var title: String }`
  - `public protocol TrashLocating: Sendable { func trashFolder(for url: URL) -> URL? }`, живой `SystemTrashLocator`.
  - `public enum TrashRecorder { public static func capture(_ trashedTo: URL, bytes: Int64, title: String, trash: any TrashLocating) -> TrashRecord? }`
  - `public enum PurgeFailure: Error, Equatable, Sendable { case gone, changed, notInTrash, removeFailed(String) }`
  - `public struct PurgeResult: Equatable, Sendable { public var record: TrashRecord; public var error: PurgeFailure? }`
  - `public struct TrashPurgeReport: Equatable, Sendable`:
    - поля `results: [PurgeResult]`, `freeBefore: Int64`, `freeAfter: Int64`;
    - `var purgedBytes: Int64` — сумма `bytes` удалённых без ошибки;
    - `var freedBytes: Int64` — `max(0, freeAfter - freeBefore)`.
  - `public protocol TrashPurging: Sendable { func purge(_ records: [TrashRecord]) async -> TrashPurgeReport }`
  - `public struct TrashPurger: TrashPurging { init(trash: any TrashLocating, freeSpaceAt: URL, remove: @escaping @Sendable (URL) throws -> Void = { try FileManager.default.removeItem(at: $0) }) }`

- [ ] **Step 1: Падающие тесты.** Подставной `TrashLocating` указывает на временную папку `.Trash` внутри временного каталога теста.
  - `captureRecordsIdentity`: папка в `.Trash` → запись с `st_dev` и `st_ino` из `lstat`.
  - `captureRefusesPathOutsideTrash`: вне `.Trash` и во вложенной папке `.Trash/a/b` → `nil`.
  - `purgesOnlyRecorded`: в `.Trash` три объекта, записан один → удалён только он, два на месте.
  - `replacedItemIsRefused`: после записи объект удалён и на его место положен другой с тем же именем → `.changed`, новый на месте.
  - `symlinkInTrashIsRefused`: объект заменён симлинком на папку вне Корзины → `.changed`, цель симлинка цела.
  - `alreadyGoneIsNotAnError`: объект исчез → `.gone`, остальные удалены.
  - `removeFailureIsReported`: подставной `remove` бросает ошибку → `.removeFailed`, остальные удалены.
  - `reportsFreeSpaceAround`: `freeBefore` и `freeAfter` не ноль на настоящем временном томе.
- [ ] **Step 2: Запустить** — FAIL.
- [ ] **Step 3: Реализовать по ruling 6–7.**
  - `SystemTrashLocator` — `FileManager.default.url(for: .trashDirectory, in: .userDomainMask, appropriateFor: url, create: false)`, затем `realpath`.
  - «Прямой потомок» — нормализованный родитель пути равен нормализованной папке Корзины.
- [ ] **Step 4: Прогон** — `swift test --filter TrashPurgerTests`, затем полный. Ожидание: PASS.
- [ ] **Step 5: Commit** — `git commit -m "feat: remember what went to the Trash and remove only that, checked by inode"`

### Task 5: Снимки Time Machine

**Files:**
- Create: `Sources/DustpanCore/Disk/Snapshots.swift`
- Test: `Tests/DustpanCoreTests/SnapshotTests.swift`

**Interfaces:**
- Consumes: `CommandRunning`, `ToolLocator`.
- Produces:
  - `public protocol SnapshotListing: Sendable { func timeMachineSnapshots() async -> [String]? }`
  - `public struct TmutilSnapshots: SnapshotListing { init(runner: any CommandRunning, tmutil: URL, timeout: Duration = .seconds(10)) }` — аргументы `["listlocalsnapshots", "/"]`.
  - `public func parseLocalSnapshots(_ output: String) -> [String]`
  - `public func snapshotsMayHoldSpace(freed: Int64, expected: Int64, snapshots: [String]?) -> Bool`
  - `public let deleteSnapshotsCommand = "tmutil deletelocalsnapshots /"`

- [ ] **Step 1: Падающие тесты:**
  - `parsesTimeMachineLines`. Вход:

    ```
    Snapshots for disk /:
    com.apple.TimeMachine.2026-12-16-115742.local
    com.apple.os.update-ABC
    ```

    Ожидание: `["com.apple.TimeMachine.2026-12-16-115742.local"]`.
  - `datalessLinesIgnored`: строка `com.apple.TimeMachine.2026-12-16-120000.local (dataless)` не входит.
  - `holdsSpaceRule`:
    - `(freed: 0, expected: 2 МиБ, ["s"])` → true;
    - `(1,5 МиБ, 2 МиБ, ["s"])` → false;
    - `(0, 512 КиБ, ["s"])` → false;
    - `(0, 2 МиБ, [])` → false;
    - `(0, 2 МиБ, nil)` → false.
  - `failingRunnerGivesNil`: подставной `CommandRunning` с ненулевым кодом и пустым выводом → `nil`.
  - `timeoutGivesNil`: подставной `runner` спит дольше `timeout` → `nil`.
- [ ] **Step 2: Запустить** — FAIL.
- [ ] **Step 3: Реализовать по ruling 9.** Таймаут — существующий `withTimeout` из `UsageProbe.swift`: `tmutil` не блокирует поток, это ожидание процесса.
- [ ] **Step 4: Прогон** — `swift test --filter SnapshotTests`. Ожидание: PASS.
- [ ] **Step 5: Commit** — `git commit -m "feat: list local Time Machine snapshots and decide when they hold freed space"`

### Task 6: `AppModel` — запись Корзины, удаление из неё, снимки

**Files:**
- Modify: `Sources/Dustpan/AppModel.swift`, `Sources/Dustpan/AppServices.swift`
- Test: `Tests/DustpanTests/AppModelTests.swift`

**Interfaces:**
- Consumes: `TrashRecorder`, `TrashPurging`, `TrashLocating` (задача 4); `SnapshotListing`, `snapshotsMayHoldSpace` (задача 5).
- Produces (для задачи 7):
  - `AppModel.trashRecords: [TrashRecord]` (`private(set)`);
  - `AppModel.purgeableBytes: Int64`;
  - `AppModel.isConfirmingPurge: Bool`;
  - `func askToPurgeTrash()`, `func cancelPurge()`, `func purgeTrash() async`.
  - `CleanupSummary` получает:
    - `purge: TrashPurgeReport?`;
    - `expectedImmediateBytes: Int64`;
    - `snapshotsHoldSpace: Bool`;
    - `untrackedTrashCount: Int` — ушло в Корзину без известного места или без записи;
    - `dumpsInTrash: Int`.
  - Новые параметры `init` модели с живыми умолчаниями: `trashLocator: any TrashLocating`, `trashPurger: any TrashPurging`, `snapshots: any SnapshotListing`.

- [ ] **Step 1: Падающие тесты** (подставные чистильщики, локатор на временную `.Trash`, подставной `SnapshotListing`):
  - `cleanupRecordsTrashedItems`: файл `.trash`, дерево, приложение с хвостом ушли в Корзину → 4 записи с размерами из сканирования. Обнулённый лог и симулятор записей не дают. Дамп базы записи не даёт, но `dumpsInTrash == 1`.
  - `unknownTrashPlaceIsCountedNotRecorded`: `trashedTo == nil` → `untrackedTrashCount == 1`, записей нет.
  - `purgeNeedsConfirmation`: `askToPurgeTrash()` → `isConfirmingPurge`; `cancelPurge()` → ничего не удалено.
  - `purgeUpdatesSummary`: после `purgeTrash()`:
    - `summary.purge` есть;
    - `freeAfter` взят из отчёта удаления;
    - `expectedImmediateBytes` вырос на удалённое;
    - удалённые записи исчезли из `trashRecords`, остались только не удалённые;
    - фаза вернулась в `.results`.
  - `manualScanForgetsRecords`: `scan()` → `trashRecords` пуст.
  - `snapshotLineAfterPoorFree`:
    - обнулён лог на 4 МиБ, `freeBefore == freeAfter`, снимки `["s"]` → `snapshotsHoldSpace == true`;
    - те же данные со снимками `[]` → false;
    - только Корзина (ожидаемое сразу 0) → false.
- [ ] **Step 2: Запустить** — FAIL.
- [ ] **Step 3: Реализовать по ruling 6, 8–10.**
  - Записи снимаются в `perform` после всех разделов, до повторного сканирования.
  - Размеры берутся из `cleanedFiles`, `cleanedItems` и выбранных приложений и хвостов.
  - Ожидаемое сразу:
    - `freedByTruncate`;
    - размеры элементов с `.simctlDelete` и результатом;
    - размеры баз без ошибки (из `pendingDatabases` или выбранных на момент очистки).
  - Снимки читаются после очистки и после удаления из Корзины, только если ожидаемое сразу не меньше 1 МиБ.
  - `purgeTrash` возможен только в фазе `.results` и при непустых записях; на время работы фаза `.cleaning`.
- [ ] **Step 4: Прогон** — полный `DUSTPAN_REQUIRE_POSTGRES=1 swift test`. Ожидание: PASS.
- [ ] **Step 5: Commit** — `git commit -m "feat: offer to remove only dustpan's own files from the Trash; explain snapshots"`

### Task 7: Экран результата, строки, документы

**Files:**
- Modify:
  - `Sources/Dustpan/Views/CleanupResultView.swift`;
  - `Sources/Dustpan/DustpanApp.swift` или вид, где сейчас подключено окно подтверждения;
  - `Sources/Dustpan/Resources/Localizable.xcstrings`.
- Modify (документы): `docs/superpowers/specs/2026-12-14-dustpan-design.md` («Честная цифра места», «Что решено о том, как строим»), `README.md`.
- Test: `Tests/DustpanTests/ScreenSnapshotTests.swift`, `LocalizationKeysTests` (если нужен новый ключ).

**Interfaces:**
- Consumes: всё из задачи 6.

- [ ] **Step 1: Строки** en / ru (множественное число в каталоге):
  - кнопка: `Remove these from the Trash (%@)` / `Удалить их из Корзины (%@)`;
  - окно, заголовок: `Delete from the Trash for good?` / `Удалить из Корзины навсегда?`;
  - окно, текст: `%lld items dustpan moved to the Trash will be deleted. Nothing else in the Trash is touched.` / `%lld объектов, которые dustpan переместил в Корзину, будут удалены. Остальное в Корзине останется.`;
  - окно, кнопки: `Delete` / `Удалить` (разрушительная роль) и `Cancel` / `Отмена`;
  - итог: `Removed from the Trash: %@` / `Удалено из Корзины: %@`;
  - `%lld items were no longer in the Trash` / `%lld объектов уже не было в Корзине`;
  - `%lld items could not be removed from the Trash` / `%lld объектов не удалось удалить из Корзины`;
  - `%lld items could not be found in the Trash; empty it in Finder to free their space` / `%lld объектов не найдено в Корзине — чтобы освободить их место, очистите Корзину в Finder`;
  - `Database dumps stay in the Trash: they are the way back to the deleted databases` / `Дампы баз остаются в Корзине: только по ним можно вернуть удалённые базы`;
  - `A local Time Machine snapshot still holds this space. It comes back when macOS deletes the snapshot; to free it now, run:` / `Это место пока держит локальный снимок Time Machine. Оно вернётся, когда macOS удалит снимок; чтобы сразу, выполните:`

  За последней строкой — `deleteSnapshotsCommand` моноширинным, выделяемым текстом (`textSelection(.enabled)`), без перевода.
- [ ] **Step 2: Вид.**
  - Под строкой «N в Корзине» — кнопка удаления из Корзины, если `purgeableBytes > 0`.
  - Окно подтверждения — `.confirmationDialog` или `.alert` по `isConfirmingPurge`.
  - После удаления — строки итога.
  - Строка о снимке — при `snapshotsHoldSpace`.
  - Счётчик освобождённого места перезапускается с новым `freedBytes`.
- [ ] **Step 3: Снимки экрана** — записать и проверить:
  - `ScreenSnapshotTests.resultWithPurgeButton`;
  - `resultAfterPurge` (одна ошибка, один «уже не было»);
  - `resultWithSnapshotLine`;
  - тот же экран на ru.

  Остальные снимки не меняются.
- [ ] **Step 4: Документы.**
  - Спека, «Честная цифра места»:
    - заменить фразу про `ATTR_CMNEXT_PRIVATESIZE` правилом ruling 1 с причиной;
    - дописать: клоны и снимки различаются, на томе без клонов размер точный, «до N» — по ruling 2;
    - Корзина: дампы не предлагаются, проверка по inode, записи до следующего сканирования.
  - Спека, «Что решено о том, как строим»: про запрос «данные других приложений» (ruling 5).
  - README: короткий раздел «Honest numbers» — клоны, Корзина, снимки.
- [ ] **Step 5: Проверки целиком.**
  - `DUSTPAN_REQUIRE_POSTGRES=1 swift test`;
  - `scripts/check-localization.sh`;
  - `scripts/coverage.sh` (Core ≥ 95 %, всего ≥ 85 %);
  - `scripts/bundle-app.sh`;
  - `scripts/smoke-launch.sh`.

  Ожидание: всё проходит; цифры покрытия записать в отчёт.
- [ ] **Step 6: Commit** — `git commit -m "feat: result screen removes dustpan's own files from the Trash and explains snapshots"`, документы — отдельным `git commit -m "docs: honest space rules for clones, the Trash, snapshots and the app data prompt"`
