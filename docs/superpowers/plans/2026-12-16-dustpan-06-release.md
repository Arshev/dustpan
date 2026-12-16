# dustpan, план 6: выпуск — план реализации

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** У dustpan есть иконка, номер версии и один скрипт выпуска. Скрипт собирает универсальное приложение, подписывает его Developer ID автора, нотаризует, проверяет и создаёт черновик релиза в GitHub Releases. Публикует черновик сам автор.

**Architecture:**

- **Иконка.** Генератор `scripts/make-icon.swift` рисует её своими путями SwiftUI и собирает `Sources/Dustpan/Resources/AppIcon.icns` через `iconutil`. Готовый `.icns` лежит в репозитории, скрипт сборки кладёт его в бандл.
- **Версия.** Единый источник — файл `VERSION`. Номер сборки — число коммитов в `HEAD`.
- **Выпуск.** `scripts/release.sh` проходит шаги по порядку, и любой сбой останавливает его до черновика:
  1. предпроверки;
  2. тесты;
  3. сборка;
  4. подпись с hardened runtime;
  5. нотаризация через профиль `notarytool` из связки ключей автора;
  6. скрепка (`stapler`);
  7. проверка Gatekeeper;
  8. zip и SHA-256;
  9. `gh release create --draft`.

  Внешние программы вызываются через переменные (`CODESIGN`, `NOTARYTOOL`…). Поэтому `scripts/test-release.sh` проверяет весь сценарий на заглушках, без сертификата и сети, и это идёт в CI.

**Tech Stack:** bash, Swift-скрипт (SwiftUI `ImageRenderer`, AppKit), `iconutil`, `codesign`, `xcrun notarytool`, `xcrun stapler`, `spctl`, `lipo`, `ditto`, `shasum`, `gh`. Сторонних зависимостей нет.

**Spec:** `docs/superpowers/specs/2026-12-14-dustpan-design.md`:
- «Что решено о том, как строим»: «Без песочницы, распространение вне App Store: подпись Developer ID и нотаризация, выкладка в GitHub Releases»; «Минимальная macOS — 14 Sonoma»; «Универсальная сборка: Apple Silicon и Intel»;
- «Что остаётся строителю»: иконка приложения; «Автообновление (Sparkle) и формула Homebrew — после первой рабочей версии».

**Решения автора (2026-12-16):**
- аккаунт Apple Developer с Developer ID есть;
- выпуск собирается и подписывается локально, скриптом на Mac автора;
- секреты в GitHub не уходят.

**Ветка:** `plan-6-release` от `main` (планы 1–5 влиты). Push и PR — по команде автора, мерж — только автор.

## Global Constraints

- Всё из Global Constraints планов 1–5 действует: macOS 14, Swift 6, без зависимостей, строки через каталог, синтетические имена в примерах.
- **Агент не трогает секреты и не публикует.**
  - Сертификат Developer ID, профиль `notarytool` и вход `gh` настраивает и использует только автор.
  - Агент запускает `scripts/release.sh` только с `--dry-run`, а он не вызывает `notarytool`, `stapler`, `spctl` и `gh` и подписывает ad-hoc (`-`).
  - Полный выпуск и публикацию черновика делает автор.
- **Скрипт не печатает и не сохраняет секреты.** Он знает только имена:
  - `DUSTPAN_SIGN_IDENTITY` — имя сертификата, например `Developer ID Application: Example Name (TEAMID1234)`;
  - `DUSTPAN_NOTARY_PROFILE` — имя профиля `notarytool` в связке ключей, по умолчанию `dustpan-notary`.

  Пароли и ключи хранит связка ключей. Скрипт не принимает их ни аргументами, ни переменными.
- **Скрипт не создаёт и не пушит теги.** Тег `v<VERSION>` появляется, когда автор публикует черновик (`gh release create --draft --target <sha>`).
- **Иконку рисуем своими путями.** SF Symbols в иконке нельзя: так требует их лицензия Apple.
- Без Sparkle и Homebrew: по спеке это после первой версии.
- Проверки как раньше:
  - `DUSTPAN_REQUIRE_POSTGRES=1 swift test`;
  - `scripts/check-localization.sh`;
  - `scripts/coverage.sh` (Core ≥ 95 %, всего ≥ 85 %);
  - `scripts/bundle-app.sh`;
  - `scripts/smoke-launch.sh`;
  - плюс новый `scripts/test-release.sh`.

## Решения строителя (rulings)

1. **Версия.**
   - В файле `VERSION` одна строка `MAJOR.MINOR.PATCH`, первая версия `0.1.0`.
   - `CFBundleShortVersionString` — из `VERSION`.
   - `CFBundleVersion` — `git rev-list --count HEAD`; вне git — `0`.
   - Строка вне формата `^[0-9]+\.[0-9]+\.[0-9]+$` — ошибка сборки.
2. **Иконка.**
   - Скруглённый квадрат по сетке macOS: поле 824 из 1024, радиус 185. Градиент от тёмно-синего `#1F3A93` к бирюзовому `#2BB3C0`.
   - На нём белый совок своими путями: лоток-трапеция и ручка. Над совком три искры-ромба.
   - Размеры `.iconset`: 16, 32, 128, 256, 512 в @1x и @2x.
   - Генератор запускается вручную (`swift scripts/make-icon.swift`). Результат проверяют глазами и коммитят. В сборке генератор не участвует.

   Цена: дизайн — решение строителя. Автор правит цвета или формы в генераторе, перезапускает его, и снимок иконки меняется.
3. **Подпись.**
   - Команда: `codesign --force --options runtime --timestamp --sign "$DUSTPAN_SIGN_IDENTITY" build/dustpan.app`.
   - Вложенных исполняемых файлов нет: ресурсный бандл `dustpan_Dustpan.bundle` содержит только данные. Поэтому `--deep` не используется: Apple его не рекомендует.
   - Entitlements не нужны: песочницы нет, JIT нет. Запуск `git`, `psql`, `lsof`, `xcrun` через `Process` hardened runtime разрешает.
   - После подписи: `codesign --verify --strict --verbose=2`, затем `smoke-launch` на подписанном бандле.
4. **Нотаризация.**
   - Отправляется архив, сделанный `ditto -c -k --keepParent build/dustpan.app build/dustpan-notarize.zip`.
   - Команда: `xcrun notarytool submit … --keychain-profile "$DUSTPAN_NOTARY_PROFILE" --wait --output-format json`.
   - Статус не `Accepted` — остановка. Скрипт печатает id отправки и команду `xcrun notarytool log <id> --keychain-profile …`. Черновика нет.
   - Затем `xcrun stapler staple build/dustpan.app` и проверка `spctl --assess --type execute --verbose=4 build/dustpan.app`: в выводе должно быть `source=Notarized Developer ID`.
5. **Что выкладывается.**
   - `build/release/dustpan-<VERSION>.zip`: `ditto -c -k --keepParent` из скреплённого приложения.
   - Рядом `dustpan-<VERSION>.zip.sha256` в формате `shasum -a 256`.
   - DMG не делаем: zip проще, Finder открывает его сам. Цена: нет окна «перетащите в Программы», об этом говорит README.
6. **Предпроверки.** Любой отказ — выход с кодом 1 и одной строкой причины:
   - рабочее дерево чистое, включая неотслеживаемые файлы вне `build/`;
   - текущая ветка `main`, и `HEAD` равен `origin/main` после `git fetch origin main`;
   - `VERSION` в верном формате;
   - релиза или тега `v<VERSION>` ещё нет (`gh release view`, `git ls-remote --tags`);
   - в `CHANGELOG.md` есть раздел `## <VERSION>`, его текст — тело черновика;
   - без `--dry-run`: `DUSTPAN_SIGN_IDENTITY` задан, и `security find-identity -v -p codesigning` его находит.

   С `--dry-run` скрипт не делает `fetch` и не обращается к `gh`.
7. **Тесты перед сборкой.**
   - `DUSTPAN_REQUIRE_POSTGRES=1 swift test`, `scripts/check-localization.sh`, `scripts/coverage.sh`.
   - Флаг `--skip-tests` только для отладки скрипта; черновик с ним не создаётся.
   - Цена: выпуск идёт минуты.
8. **Универсальность.** После сборки `lipo -archs` бинарника должен содержать `arm64` и `x86_64`, иначе остановка.
9. **Черновик.**
   - Команда: `gh release create "v$VERSION" build/release/dustpan-$VERSION.zip build/release/dustpan-$VERSION.zip.sha256 --draft --target "$(git rev-parse HEAD)" --title "dustpan $VERSION" --notes-file <раздел CHANGELOG>`.
   - Скрипт печатает ссылку на черновик и напоминает, что публикует автор.
10. **Заглушки для тестов.**
    - Каждая внешняя программа берётся из переменной с умолчанием: `CODESIGN`, `NOTARYTOOL` (команда целиком, по умолчанию `xcrun notarytool`), `STAPLER`, `SPCTL`, `GH`, `LIPO`, `SECURITY`, `GIT`, `SWIFT`.
    - Скриптовые шаги — `TEST_CMD`, `BUNDLE_CMD`, `SMOKE_CMD`.
    - `test-release.sh` подставляет заглушки, которые пишут вызов в журнал и отвечают заданным текстом и кодом. Тест сверяет журнал и код выхода.

## Review Focus

1. **Нотаризация вернула `Invalid`** — черновика нет, `gh` не вызывался, напечатана команда журнала. Тест `test-release.sh: notary_rejected_stops_before_draft` (задача 3).
2. **Грязное дерево, не `main` или отставание от `origin/main`** — отказ до сборки. Тесты `dirty_tree_refused`, `not_main_refused`, `behind_origin_refused` (задача 3).
3. **Сертификата нет или имя опечатано** — понятный отказ до сборки, без попытки подписать. Тест `identity_missing_refused` (задача 3).
4. **Версия уже выпущена или нет раздела в CHANGELOG** — отказ. Тесты `existing_release_refused`, `changelog_section_missing_refused` (задача 3).
5. **Сборка вышла только под одну архитектуру** — остановка до подписи. Тест `single_arch_refused` (задача 3).

---

### Task 1: Версия из файла `VERSION`

**Files:**
- Create: `VERSION` (`0.1.0`).
- Modify: `scripts/bundle-app.sh`.
- Create: `scripts/test-bundle-version.sh`.
- Modify: `.github/workflows/ci.yml` (шаг после «Bundle app»).

**Interfaces:**
- Produces: `bundle-app.sh` подставляет `CFBundleShortVersionString` и `CFBundleVersion` по ruling 1. Переменная `DUSTPAN_VERSION_FILE` (по умолчанию `VERSION`) нужна только для теста.

- [ ] **Step 1: Падающий тест** `scripts/test-bundle-version.sh`, без сборки Swift: вынести генерацию `Info.plist` в функцию `write_info_plist <app> <version> <build>` в `scripts/lib/bundle.sh` и проверить её. Случаи:
  - `0.1.0` и `42` → `plutil -extract CFBundleShortVersionString raw` даёт `0.1.0`, а `CFBundleVersion` даёт `42`;
  - чтение `VERSION`: `0.1`, `v0.1.0`, пустой файл → выход 1 с сообщением `VERSION must be MAJOR.MINOR.PATCH`;
  - пробел или перевод строки в конце `0.1.0` допустим.
- [ ] **Step 2: Запустить** `scripts/test-bundle-version.sh` — FAIL.
- [ ] **Step 3: Реализовать.** `scripts/lib/bundle.sh` с функциями `read_version <file>` и `write_info_plist`. `bundle-app.sh` берёт номер сборки из `git rev-list --count HEAD`, а вне git — `0`.
- [ ] **Step 4: Прогнать** `scripts/test-bundle-version.sh`, `scripts/bundle-app.sh`, затем `plutil -p build/dustpan.app/Contents/Info.plist`: видно `0.1.0` и число коммитов. Ещё `scripts/smoke-launch.sh`. CI запускает `scripts/test-bundle-version.sh`.
- [ ] **Step 5: Commit** — `git commit -m "build: version from the VERSION file, build number from the commit count"`

### Task 2: Иконка приложения

**Files:**
- Create: `scripts/make-icon.swift`, `Sources/Dustpan/Resources/AppIcon.icns`.
- Modify: `scripts/lib/bundle.sh` (`CFBundleIconFile` = `AppIcon`), `scripts/bundle-app.sh` (копирует `.icns` в `Contents/Resources/`).
- Modify: `Package.swift` — если SwiftPM ругается на необработанный ресурс `AppIcon.icns`, исключить его через `exclude:`. Иконка нужна бандлу, а не ресурсному бандлу модуля.
- Test: `Tests/DustpanTests/AppIconTests.swift`.

**Interfaces:**
- Produces: `Sources/Dustpan/Resources/AppIcon.icns`, ключ `CFBundleIconFile` в `Info.plist`.

- [ ] **Step 1: Падающий тест** `AppIconTests.iconHasEveryMacSize`: `NSImage(contentsOf: <путь к AppIcon.icns в репозитории>)`.
  - Есть представления с пикселями 16, 32, 64, 128, 256, 512, 1024.
  - Угловой пиксель 1024-представления прозрачный: поле по сетке macOS.
  - Центральный пиксель непрозрачный.
- [ ] **Step 2: Запустить** `swift test --filter AppIconTests` — FAIL, файла нет.
- [ ] **Step 3: Генератор** `scripts/make-icon.swift` по ruling 2.
  - SwiftUI `Canvas` или `Path`, `ImageRenderer` с `scale` для каждого размера.
  - PNG в `build/AppIcon.iconset/icon_<n>x<n>[@2x].png`, затем `iconutil -c icns build/AppIcon.iconset -o Sources/Dustpan/Resources/AppIcon.icns`.
  - Никаких SF Symbols и шрифтов: только пути.
- [ ] **Step 4: Запустить генератор и посмотреть** 1024 PNG глазами: совок и искры читаются, на 16 px силуэт не распадается. Сохранить PNG 1024 и 32 в отчёт задачи.
- [ ] **Step 5: Встроить в бандл**, затем `scripts/bundle-app.sh` и `plutil -extract CFBundleIconFile raw` → `AppIcon`. `scripts/smoke-launch.sh`.
- [ ] **Step 6: Прогон** — `swift test --filter AppIconTests` и полный `DUSTPAN_REQUIRE_POSTGRES=1 swift test`.
- [ ] **Step 7: Commit** — `git commit -m "feat: app icon drawn from our own paths"`

### Task 3: Скрипт выпуска и его тест на заглушках

**Files:**
- Create: `scripts/release.sh`, `scripts/test-release.sh`, `scripts/test-support/stub.sh` (общая заглушка).
- Modify: `.github/workflows/ci.yml` (шаг `scripts/test-release.sh`).

**Interfaces:**
- Consumes: `scripts/lib/bundle.sh` (`read_version`), `scripts/bundle-app.sh`, `scripts/smoke-launch.sh`.
- Produces: `scripts/release.sh [--dry-run] [--skip-tests]`. Коды выхода: 0 — успех; 1 — отказ предпроверки или шага; 2 — неверные аргументы.

- [ ] **Step 1: Заглушка.** `scripts/test-support/stub.sh`:
  - пишет `имя аргументы…` в `$STUB_LOG`;
  - печатает содержимое `$STUB_DIR/<имя>.out`, если файл есть;
  - выходит с кодом из `$STUB_DIR/<имя>.status`, по умолчанию 0.
  - Тест делает для каждой программы симлинк на заглушку и задаёт переменные из ruling 10.
- [ ] **Step 2: Падающие тесты** `scripts/test-release.sh`. Каждый случай во временном git-репозитории (`git init`, коммит, ветка `main`, локальный `origin` как bare-репозиторий):
  - `happy_path_creates_draft`: журнал содержит по порядку `TEST_CMD`, `BUNDLE_CMD`, `lipo`, `codesign --force --options runtime --timestamp --sign <identity>`, `codesign --verify`, `SMOKE_CMD`, `notarytool submit … --keychain-profile dustpan-notary --wait`, `stapler staple`, `spctl --assess`, `gh release create v0.1.0 … --draft --target <sha>`. Выход 0, есть zip и `.sha256`, и `shasum -c` его принимает.
  - `dry_run_never_notarizes_or_publishes`: в журнале нет `notarytool`, `stapler`, `spctl`, `gh` и `git fetch`; подпись `--sign -`. Выход 0.
  - `dirty_tree_refused`, `not_main_refused`, `behind_origin_refused`: выход 1; в журнале нет `BUNDLE_CMD`.
  - `identity_missing_refused`: `security` не находит имя → выход 1 до сборки.
  - `existing_release_refused`: `gh release view` выходит с 0 → выход 1.
  - `changelog_section_missing_refused`.
  - `single_arch_refused`: `lipo` отвечает `arm64` → выход 1 до подписи.
  - `notary_rejected_stops_before_draft`: `notarytool` отвечает `{"id":"abc","status":"Invalid"}` → выход 1. Напечатана команда `xcrun notarytool log abc --keychain-profile dustpan-notary`, `gh release create` не вызывался.
  - `spctl_not_notarized_refused`: в выводе нет `source=Notarized Developer ID` → выход 1, черновика нет.
  - `secrets_never_in_arguments`: ни одна строка журнала не содержит `password` и `--apple-id`.
- [ ] **Step 3: Запустить** `scripts/test-release.sh` — FAIL.
- [ ] **Step 4: Реализовать** `scripts/release.sh` по ruling 3–10.
  - `set -euo pipefail`, каждый шаг — функция с одной строкой «▸ шаг».
  - Статус нотаризации читать из JSON через `plutil -extract status raw -` (без `jq`: зависимость).
  - Временные файлы — в `build/release/`.
- [ ] **Step 5: Прогон** — `scripts/test-release.sh`; `shellcheck scripts/*.sh scripts/lib/*.sh scripts/test-support/*.sh`, если shellcheck установлен (иначе отметить в отчёте); настоящий `scripts/release.sh --dry-run` в чистом дереве на `main`-подобной ветке. Для последнего допустимо `--skip-tests`, если полный прогон уже был. Ожидание: `build/release/dustpan-0.1.0.zip` с ad-hoc-подписанным приложением.
- [ ] **Step 6: Commit** — `git commit -m "feat: release script that signs, notarizes and drafts a GitHub release; tested on stubs"`

### Task 4: Документы выпуска

**Files:**
- Create: `CHANGELOG.md`, `RELEASING.md`.
- Modify: `README.md` (раздел `## Install`), `docs/superpowers/specs/2026-12-14-dustpan-design.md` («Что решено о том, как строим»: как устроен выпуск).

- [ ] **Step 1: `CHANGELOG.md`.** Раздел `## 0.1.0` — первая версия: что умеет dustpan по разделам, коротко, как в README. Формат: `## <версия>`, затем список.
- [ ] **Step 2: `RELEASING.md`** — для автора, по-английски, как README.
  - Один раз:
    - создать сертификат `Developer ID Application` и установить в связку ключей;
    - `xcrun notarytool store-credentials dustpan-notary --apple-id <you> --team-id <TEAMID>` — пароль приложения спросит сама команда;
    - `gh auth login`;
    - `export DUSTPAN_SIGN_IDENTITY="Developer ID Application: …"`.
  - Каждый выпуск:
    - поднять `VERSION`;
    - дописать раздел в `CHANGELOG.md`;
    - коммит, PR, мерж в `main`;
    - `scripts/release.sh --dry-run`, потом `scripts/release.sh`;
    - открыть черновик, проверить и опубликовать.
  - Что делать, если нотаризация отказала: команда журнала.
- [ ] **Step 3: README `## Install`.**
  - Скачать `dustpan-<версия>.zip` из Releases, распаковать, перетащить в «Программы».
  - Проверить SHA-256 (`shasum -a 256 -c`).
  - При первом запуске — зачем нужен полный доступ к диску и где его дать.
  - Требования: macOS 14+, Apple Silicon или Intel.
- [ ] **Step 4: Спека.** В «Что решено о том, как строим» — абзац о выпуске:
  - локальный скрипт;
  - профиль `notarytool` и сертификат в связке ключей автора;
  - черновик в GitHub, публикует автор;
  - zip вместо DMG;
  - версия из `VERSION`.
- [ ] **Step 5: Проверки** — `scripts/check-localization.sh` и полный `swift test` (документы код не меняют, но прогон обязателен перед PR).
- [ ] **Step 6: Commit** — `git commit -m "docs: install, release process and the first changelog entry"`

## После плана (делает автор, не агент)

1. Мерж PR плана 6.
2. Один раз — настройки из `RELEASING.md`.
3. `scripts/release.sh` на своём Mac, проверка черновика, публикация.
