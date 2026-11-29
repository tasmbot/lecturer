# lecturer

Локальный пайплайн транскрибации и суммаризации записей экрана и микрофона на macOS.
Поддерживает лекции, рабочие встречи, любые видео со звуком.

```
Multi-Output → BlackHole ─┐
                          ├→ system/mic stems → mono mix
Микрофон ─────────────────┘
    │
    ▼
faster-whisper-small          — транскрибация в реальном времени с таймкодами
    │
    ▼
qwen3.5:4b (Ollama)           — суммаризация транскрипта в Markdown-конспект
    │
    ▼
Anytype (локально)            — создание объекта типа Lecture Note со свойствами
```

Работает полностью офлайн — ни транскрибация, ни суммаризация не требуют интернета.
Anytype тоже локальный. Единственное внешнее соединение — npm при первом запуске
MCP-сервера (кешируется).

---

## Требования

- macOS 12+
- Python 3.10+
- [Homebrew](https://brew.sh)
- [Ollama](https://ollama.ai) с моделью `qwen3.5:4b-mlx`
- [Anytype](https://anytype.io) (десктопное приложение)
- Node.js 18+ (для MCP-сервера Anytype)

---

## Установка

### 1. Homebrew и внешние зависимости

```bash
# Homebrew (если не установлен)
/bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)"

# BlackHole — виртуальное аудиоустройство для захвата системного звука
brew install blackhole-2ch

# Node.js — нужен для MCP-сервера Anytype
brew install node

# Ollama — локальный LLM-сервер
brew install ollama

# Скачать модель суммаризации
ollama pull qwen3.5:4b-mlx
```

### 2. Клонирование репозитория

```bash
git clone https://github.com/tasmbot/lecturer.git
cd lecturer
```

### 3. Запуск setup.sh

Скрипт создаёт виртуальное окружение, устанавливает зависимости, делает
`bin/lecturer` исполняемым и копирует `.env.example` → `.env`:

```bash
./setup.sh
```

После завершения скрипт выведет итоговый статус — в том числе предупреждения
если Ollama или BlackHole не найдены.

### 4. Скачивание модели Whisper

```bash
source .venv/bin/activate
python3 -c "
from huggingface_hub import snapshot_download
snapshot_download(
    repo_id='guillaumekln/faster-whisper-small',
    local_dir='$HOME/Models/faster-whisper-small'
)
"
```

Доступные модели по убыванию скорости / возрастанию качества:
`tiny` → `base` → `small` → `medium` → `large-v3`.
Для русского языка `small` даёт приемлемое качество при обработке быстрее реального времени.

### 5. Настройка конфигурации

Откройте `.env` (создан автоматически на шаге 3) и заполните обязательные поля:

```env
LECTURER_WHISPER_MODEL_PATH=~/Models/faster-whisper-small
LECTURER_WHISPER_LANGUAGE=ru

ANYTYPE_API_KEY=your_key_here
ANYTYPE_SPACE_ID=your_space_id_here
```

Как получить `ANYTYPE_API_KEY` и `ANYTYPE_SPACE_ID` — см. раздел [Настройка Anytype](#настройка-anytype).

---

## Настройка захвата звука

### Нативный захват (приложение 0.5+, macOS 14.2+)

Приложение по умолчанию использует CoreAudio Process Tap: системное аудио и
физический микрофон захватываются через временное приватное устройство на одной
частоте. BlackHole и ручной выбор `Lecturer - AirPods` / `Lecturer - Screen` не
нужны. Выбирайте обычные AirPods или динамики для прослушивания.

При первом запуске разрешите «Запись экрана и системного аудио» (используется
только аудио) и микрофон для Lecturer в настройках конфиденциальности macOS.
Если macOS просит перезапустить приложение после выдачи разрешения, завершите
Lecturer и запустите его снова. Записи без этого разрешения могут содержать
только ваш голос — обязательно проверьте оба источника на коротком примере.

В «Настройки → Захват аудио» можно выбрать резервный BlackHole. Для macOS 13 / 14.0
используйте именно его. CLI сохраняет прежний backend по умолчанию; нативный
режим выбирается `LECTURER_CAPTURE_BACKEND=native`, а переменная
`LECTURER_NATIVE_HELPER` должна указывать на `Contents/Helpers/LecturerCapture`.

Микрофон задаётся именем физического устройства (например `MacBook Pro Microphone`)
или значением `default`. Для встреч в AirPods рекомендуется микрофон MacBook:
выбор микрофона AirPods может ухудшить качество Bluetooth-воспроизведения.

Начиная с версии 0.6 можно надевать и снимать AirPods во время записи. При смене
выхода или системного микрофона (`default`) захват пересоздаётся автоматически;
модель Whisper, текущий транскрипт и папка сессии остаются прежними. Панель на
короткое время показывает «Переподключаю аудио…», затем возвращается к записи.
Таймер не сбрасывается. Если меняется частота устройства (48 ↔ 44,1 кГц), поток
приводится к исходной частоте сессии.

Звук во время физического переключения восстановить невозможно: этот пропуск
заполняется тишиной, чтобы сохранить таймкоды и синхронизацию WAV (если сохранение
включено). Пропуск не запускает автостоп по тишине. Повторные попытки запуска
ограничены 20 секундами; «Остановить» работает и во время переподключения.
Если вручную выбран внешний микрофон и он отключён, подключите его обратно или
выберите доступный микрофон для следующей записи. При невосстановимой ошибке
уже распознанный текст сохраняется в папке сессии.

Проверка версии 0.6: выберите обычный выход «AirPods» или «Динамики MacBook Pro»,
в настройках Lecturer — нативный захват и физический микрофон. Запишите короткий
фрагмент воспроизводимой речи и свой голос. В транскрипте должны быть оба
источника. При желании временно включите WAV и прослушайте каналы отдельно.
Не удаляйте BlackHole до проверки — он остаётся резервным способом.

Во время тестовой записи переключитесь с AirPods на динамики и обратно,
продолжая говорить. Дождитесь восстановления после каждого перехода. После
остановки должен получиться один транскрипт и один конспект со всеми фрагментами,
кроме коротких пропусков переключения. Повторите проверку в режиме «Системный звук».

Версия 0.5.1 исправляет ошибку `Unexpected CoreAudio stream layout` с AirPods:
описания потоков могут сообщать 44,1 кГц для микрофона и 48 кГц для наушников,
хотя CoreAudio уже синхронизирует фактические буферы. Проверяется число кадров
в callback, а не равенство частот в описаниях устройств. Ошибки формата теперь
включают раскладку потоков, чтобы проблемы было проще диагностировать.

### Резервный захват через BlackHole

Lecturer разделяет **вывод** и **запись** звука:

- Multi-Output Device отправляет звук одновременно в BlackHole и наушники;
- Aggregate Device предоставляет приложению отдельные каналы BlackHole и микрофона;
- при включённом сохранении `audio_sources.wav` содержит системный звук слева и микрофон справа;
- Whisper получает mono-mix двух источников.

Не выбирайте обычные AirPods как системный output: в этом случае звук встречи
обходит BlackHole. Для встреч в наушниках должен быть выбран `Lecturer - AirPods`.

### Режим `screen` — только системный звук

Нужен BlackHole (установлен на шаге 1). Один раз настройте Multi-Output Device,
чтобы звук шёл одновременно в колонки и в BlackHole:

1. Откройте **Audio MIDI Setup.app** (Finder → Программы → Утилиты)
2. Нажмите `+` внизу слева → **Create Multi-Output Device**
3. Поставьте галочки напротив **BlackHole 2ch** и вашего динамика/наушников
4. Для колонок назовите устройство `Lecturer - Screen`, для наушников —
   `Lecturer - AirPods`
5. В **Системных настройках → Звук → Выход** выберите нужное устройство Lecturer

Теперь звук идёт и в наушники, и через BlackHole в пайплайн.

### Режим `mic` — только микрофон

Ничего дополнительно настраивать не нужно. Проверьте имя устройства:

```bash
./bin/lecturer audio-doctor
```

И при необходимости поправьте в `.env`:

```env
LECTURER_MIC_DEVICE=MacBook Pro Microphone
```

### Режим `both` — экран + микрофон одновременно

Нужен Aggregate Device — объединяет BlackHole и микрофон в одно устройство:

1. В **Audio MIDI Setup.app** нажмите `+` → **Create Aggregate Device**
2. Поставьте галочки напротив **BlackHole 2ch** и микрофона MacBook
3. Назовите устройство и укажите это имя в `.env`:

```env
LECTURER_AGGREGATE_DEVICE=Lecturer Aggregate
```

В рекомендуемой раскладке микрофон — канал 0, а BlackHole — каналы 1 и 2.
Если порядок другой, укажите его явно:

```env
LECTURER_MIC_CHANNELS=0
LECTURER_SYSTEM_CHANNELS=1,2
```

Для всех устройств желательно выбрать одну частоту (обычно 48 кГц) и включить
Drift Correction для устройств, не являющихся Clock Source. Lecturer по
умолчанию захватывает нативную частоту и сам ресемплирует в 16 кГц.

Микрофон AirPods использовать можно, но macOS при этом обычно переключает
Bluetooth в телефонный профиль и ухудшает качество воспроизведения. Поэтому
рекомендуется использовать AirPods для вывода, а микрофон MacBook — для голоса.

---

## Настройка Anytype

### Получение API-ключа

1. Откройте Anytype → Settings → **API**
2. Создайте новый ключ, скопируйте в `.env` как `ANYTYPE_API_KEY`
3. Скопируйте ID пространства в `ANYTYPE_SPACE_ID`

### Быстрый старт — тип Page

По умолчанию (`ANYTYPE_TYPE_KEY=page`) конспект создаётся как обычная страница.
Работает сразу без дополнительной настройки.

### Кастомный тип Lecture Note (рекомендуется)

Позволяет автоматически заполнять структурированные свойства: тип записи, источник
звука, длительность, дату, файл транскрипта.

**Шаг 1.** Создайте тип в Anytype: Settings → Types → New Type → назовите `Lecture Note`.

**Шаг 2.** Добавьте свойства:

| Название      | Формат       | Опции (для мультивыбора)               |
|---------------|--------------|----------------------------------------|
| Source Type   | Multi-select | `lecture`, `meeting`, `video`, `other` |
| Audio Source  | Multi-select | `screen`, `mic`, `screen+mic`          |
| Duration      | Number       | —                                      |
| Recorded at   | Date         | —                                      |
| Transcript    | Files        | —                                      |

> Названия опций мультивыбора должны совпадать с тем, что шлёт пайплайн (строчные буквы).

**Шаг 3.** Проверьте реальные ключи свойств — Anytype генерирует их автоматически
и они могут отличаться от названий:

```bash
./bin/lecturer list-tags
```

При расхождении поправьте в `.env`:

```env
ANYTYPE_PROP_SOURCE_TYPE=source_type
ANYTYPE_PROP_AUDIO_SOURCE=audio_source
ANYTYPE_PROP_DURATION=duration
ANYTYPE_PROP_RECORDED_AT=recorded_at
ANYTYPE_PROP_TRANSCRIPT=transcript
```

**Шаг 4.** Включите кастомный тип:

```env
ANYTYPE_TYPE_KEY=lecture_note
```

### Шаблон (опционально)

Если хотите, чтобы конспект создавался по заранее настроенному шаблону
(с нужным расположением свойств, заголовков и т.п.):

1. В Anytype: откройте тип Lecture Note → Templates → New Template, настройте
2. Узнайте ID шаблона:

```bash
./bin/lecturer list-templates
```

3. Добавьте в `.env`:

```env
ANYTYPE_TEMPLATE_ID=bafyrei...
```

---

## Запуск

### Приложение в строке меню

Для сборки требуются macOS 13+, Xcode Command Line Tools (`xcode-select --install`)
и `.venv` с зависимостями проекта. Из корня checkout:

```bash
.venv/bin/python -m pip install -r macos/requirements-build.txt
bash macos/build.sh --standalone
open dist/Lecturer.app
```

В строке меню появится иконка волны. Нажмите её, выберите источник и нажмите
«Начать запись». Кнопка «Остановить» завершает запись и запускает оставшуюся
обработку; панель показывает этапы суммаризации и экспорта. Последний конспект,
папка записи и журнал доступны из панели. Источник запоминается между запусками.
Ошибки и предупреждения показываются прямо в панели; журнал находится в
`~/Library/Logs/Lecturer/worker.log`. Во время обработки выход блокируется.

В нативном режиме оставляйте обычные AirPods или динамики. Только при выборе
backend BlackHole нужен выход `Lecturer - Screen` / `Lecturer - AirPods`.

По умолчанию сборка автономная: Python и зависимости упакованы внутрь `.app`.
Его можно скопировать в Applications и использовать без checkout, `.venv` и
системного Python. Модель Whisper, Ollama с моделью суммаризации и Anytype
устанавливаются отдельно; BlackHole нужен только для резервного режима. Сборка создаётся для архитектуры
текущего Mac. Подпись ad-hoc: это локальная сборка, не notarized-дистрибутив для
других компьютеров. После пересборки macOS может повторно запросить разрешения.

При первом запуске автономной версии создаётся файл
`~/Library/Application Support/Lecturer/.env` (доступ только владельцу).
Откройте «Настройки… → Импортировать .env…» и выберите `.env` из прежнего checkout:
так перенесутся пути, Ollama и ключи Anytype. Секреты не включаются в сборку.
Поля настроек приложения по-прежнему имеют приоритет над `.env`.

Для быстрой разработки есть `bash macos/build.sh --local`: эта версия использует
Python из checkout. Сам checkout не перемещайте, пока используете локальную сборку.
Временные сборочные файлы и предыдущий `.app` остаются в `dist-build-*` и не
коммитятся. Новая иконка — блокнот со звуковой волной, исходник в `macos/Icon.swift`.

#### Настройки, уведомления и автозапуск (этап 2)

Сохранение исходного аудио по умолчанию выключено. Включить его можно
переключателем «Сохранять аудио записи (WAV)». Транскрибация работает в обоих
режимах. Переключатель приложения имеет приоритет даже над импортированным
`LECTURER_SAVE_SOURCE_AUDIO=true`; для CLI опция задаётся в `.env`.
Существующие WAV не удаляются. Аудиопоток при выключенной опции обрабатывается
в памяти; в папку сессии записываются транскрипт, конспект и метаданные.

В панели нажмите «Настройки…». Можно задать микрофон для режима `mic`, папку
сессий, путь к модели Whisper, язык, усиление источников и включение экспорта.
Пустое поле наследует `.env`; заполненное поле переопределяет его только для
записей, запущенных из приложения. CLI продолжает использовать `.env`.
Изменения сохраняются сразу и применяются к следующей записи; во время записи
и обработки поля блокируются. Усиление указывается через точку (`1.0`).
Секреты Anytype остаются в `.env`, который можно открыть кнопкой из настроек.
Папка архива копий конспектов по-прежнему задаётся `LECTURER_ARCHIVE_DIR` в `.env`.

«Уведомлять о результате» запрашивает разрешение macOS и включает уведомления
о завершении, предупреждении или ошибке. Нажатие уведомления открывает конспект,
папку сессии (если конспекта нет) или журнал. Кнопка «Тест» позволяет проверить
доставку без записи. Если разрешение ранее отклонено, включите уведомления для
Lecturer в Системных настройках macOS → Уведомления; учитывайте режим Фокусирования.

Значок отправителя уведомлений выбирает macOS по регистрации приложения.
Если после обновления он остался пустым, закройте все копии Lecturer, замените
приложение в Applications и запускайте только установленную копию. У старых
уведомлений может оставаться прежний значок — проверяйте новым уведомлением
«Тест». При необходимости обновите регистрацию без очистки системных кэшей:

```bash
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f /Applications/Lecturer.app
```

Для автозапуска сначала закройте Lecturer, скопируйте собранный `.app` в
`/Applications` или `~/Applications`, запустите установленную копию, затем включите
«Открывать при входе в macOS». Не запускайте одновременно копии из `dist` и
Applications. Если macOS требует подтверждения, откройте Основные → Объекты входа.
Отключение переключателя отменяет регистрацию автозапуска. Перед перемещением
или удалением установленной копии отключите его. Автозапуск не начинает запись.

После обновления из `dev` пересоберите `.app` и замените установленную копию,
предварительно закрыв её. Сохраняйте прежний путь установки. Для автономной
сборки checkout после установки не требуется.

Проверка этапа 2:

1. В настройках выберите временную папку сессий, выключите Anytype и сделайте
   короткую запись микрофона. Проверьте, что файлы появились в выбранной папке.
2. Перезапустите приложение: значения должны сохраниться. Очистите поле папки,
   выберите «Из .env» для Anytype, чтобы восстановить поведение CLI.
3. Включите уведомления, разрешите их в macOS и нажмите «Тест». Проверьте также
   уведомление после завершения настоящей записи.
4. Из установленной копии включите автозапуск, выйдите и снова войдите в macOS:
   иконка должна появиться без начала записи. Затем проверьте отключение опции.

Проверка вручную:

1. Запустите `.app`, выберите «Микрофон», скажите несколько предложений и
   остановите запись. Дождитесь завершения; откройте конспект и папку записи.
2. Выберите «Системный звук + микрофон», системный выход Lecturer и повторите
   проверку с воспроизведением речи и собственным голосом.
3. Выберите обычный выход (мимо BlackHole) и режим системного звука: панель должна
   показать объяснение ошибки и позволить повторный старт.
4. Во время записи нажмите «Выход»: приложение должно предложить сначала
   завершить обработку. После обработки закройте и откройте его: источник и
   последний конспект должны сохраниться.

### Командная строка

Убедитесь, что Ollama запущена перед стартом:

```bash
ollama serve &
```

**Старт записи:**

```bash
./bin/lecturer start --source screen     # системный звук
./bin/lecturer start --source mic        # микрофон
./bin/lecturer start --source both       # экран + микрофон
./bin/lecturer start --source both --output-profile airpods
```

Если `--source` не указан, режим определяется по активному output. Перед стартом
Lecturer проверяет, что системный звук действительно направлен в BlackHole.

Запись идёт до Ctrl+C или до авто-стопа (20 минут тишины по умолчанию).
После остановки пайплайн автоматически суммаризирует транскрипт и создаёт
объект в Anytype.

**Стоп (из другого окна терминала):**

```bash
./bin/lecturer stop
```

---

## Запуск через быструю команду macOS (AppleScript)

Удобнее всего запускать через **Script Menu** в строке меню macOS или через
горячую клавишу.

### Настройка Script Menu

1. Откройте **Script Editor.app**
2. Меню Script Editor → Settings → General → включите **Show Script Menu in menu bar**
3. Скрипты из `~/Library/Scripts/` появятся в меню 📜 в строке меню

### Скрипт старта записи

Создайте файл `~/Library/Scripts/Lecturer Start.scpt`:

```applescript
set projectPath to "/путь/к/lecturer"

do shell script projectPath & "/bin/lecturer start --source screen > /tmp/lecturer.log 2>&1 &"

display notification "Запись началась" with title "Lecturer" subtitle "Источник: экран"
```

### Скрипт остановки

Создайте файл `~/Library/Scripts/Lecturer Stop.scpt`:

```applescript
set projectPath to "/путь/к/lecturer"

do shell script projectPath & "/bin/lecturer stop"

display notification "Запись остановлена" with title "Lecturer" subtitle "Суммаризация запущена..."
```

`bin/lecturer` сам находит venv внутри проекта — активировать окружение
вручную или указывать полный путь к Python не нужно.

### Назначение горячих клавиш

System Settings → Keyboard → Keyboard Shortcuts → Services → найдите скрипты
в разделе General и назначьте клавиши, например `⌃⌥R` для старта и `⌃⌥S` для стопа.

---

## Результаты

После каждой сессии создаётся папка `~/Lectures/sessions/<дата>/`:

```
2026-09-20_14-00-00/
  transcript_2026-09-20_14-00-00.md   — транскрипт с таймкодами
  summary_2026-09-20_14-00-00.md       — Markdown-конспект
  meta.json                             — метрики сессии
  anytype_mcp.log                       — лог экспорта
```

Копии всех файлов также появляются в `~/Lectures/archive/` — плоская папка
со всеми сессиями, удобна для поиска и анализа.

### Структура meta.json

```json
{
  "source_mode": "screen",
  "started_at": "2026-09-20T14:00:00Z",
  "finished_at": "2026-09-20T14:32:00Z",
  "transcription": {
    "duration_sec": 1800.0,
    "segments_count": 42,
    "transcript_chars": 8500,
    "words_per_minute": 112.3,
    "real_time_sec": 95.2,
    "rtf": 0.053,
    "auto_stopped": false
  },
  "summarization": {
    "chunks_count": 1,
    "duration_sec": 34.7,
    "transcript_chars": 8500,
    "summary_chars": 2100,
    "compression_ratio": 0.247
  },
  "export": {
    "duration_sec": 3.1,
    "anytype_object_id": "bafyrei..."
  }
}
```

`rtf` — real-time factor: отношение времени транскрибации к длине записи.
`rtf < 1` означает, что Whisper успевает быстрее реального времени.

Агрегированная статистика по всем сессиям пишется в `~/Lectures/archive/stats.jsonl`
(одна строка JSON на сессию).

---

## Вспомогательные команды

```bash
# Устройства, каналы, частоты и ошибки маршрутизации
./bin/lecturer audio-doctor

# Пять секунд показывать уровни system/mic без запуска Whisper
./bin/lecturer audio-doctor --source both --monitor 5

# Сквозной тест Multi-Output → BlackHole → Aggregate (будет слышен тихий тон)
./bin/lecturer audio-doctor --source both --loopback screen

# Список свойств Anytype-пространства с форматами
./bin/lecturer list-tags

# Теги конкретного multi_select свойства
./bin/lecturer list-tags source_type
./bin/lecturer list-tags audio_source

# Список шаблонов типа Lecture Note
./bin/lecturer list-templates

# Тест суммаризации + экспорта без записи (встроенный тестовый текст)
./bin/lecturer test-export

# Тест на своём транскрипте, без отправки в Anytype
./bin/lecturer test-export --transcript-file ~/path/to/transcript.md --skip-anytype

# Тест с явными значениями свойств
./bin/lecturer test-export --source both --duration 1800
```

---

## Все переменные окружения

| Переменная | По умолчанию | Описание |
|---|---|---|
| `LECTURER_AUDIO_SOURCE` | `screen` | Источник звука: `screen` / `mic` / `both` |
| `LECTURER_SCREEN_DEVICE` | `BlackHole 2ch` | Имя устройства для системного звука |
| `LECTURER_MIC_DEVICE` | `MacBook Pro Microphone` | Имя микрофона |
| `LECTURER_AGGREGATE_DEVICE` | `Lecturer Aggregate` | Имя Aggregate Device для режима `both` |
| `LECTURER_SCREEN_OUTPUT_DEVICE` | `Lecturer - Screen` | Multi-Output для колонок + BlackHole |
| `LECTURER_AIRPODS_OUTPUT_DEVICE` | `Lecturer - AirPods` | Multi-Output для AirPods + BlackHole |
| `LECTURER_MIC_CHANNELS` | `0` | Каналы микрофона в Aggregate (с нуля) |
| `LECTURER_SYSTEM_CHANNELS` | `1,2` | Каналы BlackHole в Aggregate (с нуля) |
| `LECTURER_MIC_GAIN` | `1.0` | Усиление микрофона перед смешиванием |
| `LECTURER_SYSTEM_GAIN` | `1.0` | Усиление системного звука перед смешиванием |
| `LECTURER_CAPTURE_SAMPLE_RATE` | `0` | Частота захвата; `0` = нативная устройства |
| `LECTURER_SAMPLE_RATE` | `16000` | Частота mono-mix для Whisper и stereo WAV |
| `LECTURER_SAVE_SOURCE_AUDIO` | `false` | Сохранять `audio_sources.wav` (system L, mic R); приложение использует свой переключатель |
| `LECTURER_WHISPER_MODEL_PATH` | `~/Models/faster-whisper-small` | Путь к модели Whisper |
| `LECTURER_WHISPER_DEVICE` | `cpu` | Устройство: `cpu` или `cuda` |
| `LECTURER_WHISPER_LANGUAGE` | `ru` | Язык транскрибации |
| `LECTURER_SILENCE_THRESHOLD` | `0.01` | Порог громкости для определения речи |
| `LECTURER_AUTO_STOP_SILENCE_SEC` | `1200.0` | Авто-стоп после N секунд тишины (0 = выкл) |
| `LECTURER_OLLAMA_URL` | `http://localhost:11434/api/generate` | URL Ollama API |
| `LECTURER_OLLAMA_MODEL` | `qwen3.5:4b-mlx` | Модель суммаризации |
| `LECTURER_OLLAMA_TIMEOUT` | `180` | Таймаут запроса к Ollama (сек) |
| `LECTURER_OLLAMA_STREAM_OUTPUT` | `true` | Стриминг токенов в консоль |
| `LECTURER_ANYTYPE_ENABLED` | `true` | Включить экспорт в Anytype |
| `ANYTYPE_API_KEY` | — | API-ключ Anytype |
| `ANYTYPE_SPACE_ID` | — | ID пространства Anytype |
| `ANYTYPE_TYPE_KEY` | `page` | Тип объекта: `page` или `lecture_note` |
| `ANYTYPE_TEMPLATE_ID` | — | ID шаблона (пусто = без шаблона) |
| `ANYTYPE_API_BASE_URL` | — | URL локального API (авто если пусто) |
| `ANYTYPE_PROP_SOURCE_TYPE` | `source_type` | Ключ свойства Source Type |
| `ANYTYPE_PROP_AUDIO_SOURCE` | `audio_source` | Ключ свойства Audio Source |
| `ANYTYPE_PROP_DURATION` | `duration` | Ключ свойства Duration |
| `ANYTYPE_PROP_RECORDED_AT` | `recorded_at` | Ключ свойства Recorded at |
| `ANYTYPE_PROP_TRANSCRIPT` | `transcript` | Ключ свойства Transcript |
| `LECTURER_ANYTYPE_ATTACH_TRANSCRIPT` | `true` | Прикреплять файл транскрипта |
| `LECTURER_ANYTYPE_QUIET_MCP_LOGS` | `true` | Писать логи MCP в файл, не в терминал |
| `LECTURER_SESSIONS_ROOT` | `~/Lectures/sessions` | Папка сессий |
| `LECTURER_ARCHIVE_DIR` | `~/Lectures/archive` | Папка архива |

---

## Структура проекта

```
lecturer/
  config.py                      — все настройки, читает .env
  session.py                     — папка сессии, метрики, pid-файл
  orchestrator.py                — связывает все этапы в один прогон
  cli.py                         — start / stop / audio-doctor / export helpers
  audio/
    capture.py                   — capture plans и проверка CoreAudio
    device_detector.py           — активные input/output macOS
    diagnostics.py               — audio-doctor и монитор уровней
    mixer.py                     — маршрутизация, mix и ресемплинг
  transcribe/
    whisper_engine.py            — потоковая транскрибация, авто-стоп
  summarize/
    chunking.py                  — разбивка длинного текста на чанки
    ollama_client.py             — клиент Ollama, стриминг, суммаризация
  export/
    anytype_client.py            — MCP-экспорт, загрузка файла, свойства
bin/
  lecturer                       — лаунчер (находит venv автоматически)
setup.sh                         — установка одной командой
tests/
  test_audio_capture.py
  test_audio_mixer.py
  test_device_detector.py
  test_chunking.py
  test_prompts.py
```

---

## Тесты

Чистые функции маршрутизации, микширования и обработки текста тестируются без
подключения к аудиоустройствам:

```bash
pytest -q
```

---

## Известные ограничения

**VAD по громкости (RMS).** Детектор речи работает по порогу громкости — простой
и быстрый, но может ложно срабатывать на фоновый шум. Если авто-стоп не работает
при тишине — поднимите `LECTURER_SILENCE_THRESHOLD` (например до `0.03`–`0.05`).

**Диаризация (кто говорит) не реализована.** Для встреч с несколькими участниками
все реплики идут в транскрипт без разделения по спикерам. Планируемое улучшение
на основе `pyannote.audio` — потребует ~1.6 GB дополнительной памяти и увеличит
время обработки 30-минутной записи примерно втрое.

**Только русский язык по умолчанию.** Сменить: `LECTURER_WHISPER_LANGUAGE=en`.
Whisper поддерживает мультиязычный режим (`language=` пусто), но он медленнее.
