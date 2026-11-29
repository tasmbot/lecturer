"""
Единая точка конфигурации.

Раньше константы (DEFAULT_WHISPER_DEVICE и т.п.) были раскиданы по ячейкам
ноутбука в непредсказуемом порядке выполнения, из-за чего падал NameError.
Теперь всё собрано в одном месте и читается один раз при импорте.

Значения по умолчанию можно переопределить через переменные окружения
или файл .env в корне проекта (см. .env.example).
"""

from __future__ import annotations

import os
from dataclasses import dataclass, field
from pathlib import Path

try:
    from dotenv import load_dotenv

    # Frozen apps use an explicit per-user file outside the read-only bundle.
    # CLI keeps the existing repository .env behavior; environment overrides win.
    config_file = os.environ.get("LECTURER_ENV_FILE")
    if config_file:
        load_dotenv(Path(config_file).expanduser())
    else:
        load_dotenv()
except ImportError:
    # python-dotenv не обязателен: если его нет, просто читаем os.environ
    pass


def _env(name: str, default: str) -> str:
    return os.environ.get(name, default)


def _env_int(name: str, default: int) -> int:
    return int(os.environ.get(name, default))


def _env_float(name: str, default: float) -> float:
    return float(os.environ.get(name, default))


def _env_bool(name: str, default: bool) -> bool:
    val = os.environ.get(name)
    if val is None:
        return default
    return val.strip().lower() in ("1", "true", "yes", "on")


def _env_int_tuple(name: str, default: tuple[int, ...]) -> tuple[int, ...]:
    """Read a comma-separated, zero-based channel list from the environment."""

    raw = os.environ.get(name)
    if raw is None:
        return default
    try:
        return tuple(int(value.strip()) for value in raw.split(",") if value.strip())
    except ValueError as exc:
        raise ValueError(f"{name} must contain comma-separated integers") from exc


@dataclass(frozen=True)
class AudioConfig:
    capture_backend: str = _env("LECTURER_CAPTURE_BACKEND", "blackhole")
    # Источник звука по умолчанию (если --source не передан и автодетект не сработал)
    source_mode: str = _env("LECTURER_AUDIO_SOURCE", "screen")

    # Capture devices. Output routing is configured separately below: a
    # Multi-Output Device is an output and must never be opened as InputStream.
    screen_device_name: str = _env("LECTURER_SCREEN_DEVICE", "BlackHole 2ch")
    mic_device_name: str = _env("LECTURER_MIC_DEVICE", "MacBook Pro Microphone")
    aggregate_device_name: str = _env("LECTURER_AGGREGATE_DEVICE", "Lecturer Aggregate")

    # Multi-Output Devices used only for playback. They must contain BlackHole
    # plus the physical headphones/speakers so meeting audio reaches both.
    screen_output_device_name: str = _env(
        "LECTURER_SCREEN_OUTPUT_DEVICE", "Lecturer - Screen"
    )
    airpods_output_device_name: str = _env(
        "LECTURER_AIRPODS_OUTPUT_DEVICE", "Lecturer - AirPods"
    )

    # Channel layout of Lecturer Aggregate, zero-based. In the current Audio
    # MIDI Setup channel 0 is MacBook mic and channels 1,2 are BlackHole L/R.
    aggregate_mic_channels: tuple[int, ...] = field(
        default_factory=lambda: _env_int_tuple("LECTURER_MIC_CHANNELS", (0,))
    )
    aggregate_system_channels: tuple[int, ...] = field(
        default_factory=lambda: _env_int_tuple("LECTURER_SYSTEM_CHANNELS", (1, 2))
    )
    mic_gain: float = _env_float("LECTURER_MIC_GAIN", 1.0)
    system_gain: float = _env_float("LECTURER_SYSTEM_GAIN", 1.0)

    # 0 means: use the device native sample rate reported by CoreAudio. Audio
    # is resampled to sample_rate immediately before VAD/Whisper.
    capture_sample_rate: int = _env_int("LECTURER_CAPTURE_SAMPLE_RATE", 0)
    sample_rate: int = _env_int("LECTURER_SAMPLE_RATE", 16000)
    save_source_audio: bool = _env_bool("LECTURER_SAVE_SOURCE_AUDIO", False)

    # Таблица маппинга: подстрока имени системного устройства -> "mode:device_name"
    # Ключи проверяются по вхождению (регистронезависимо), длинные — первыми.
    # Значение: "mode:sounddevice_name" или просто "mode".
    device_mode_map: dict = field(default_factory=lambda: {
        "Lecturer - Screen":        "screen:BlackHole 2ch",
        "Lecturer Aggregate":       "both:Lecturer Aggregate",
        # Lecturer - AirPods is output-only. Capture from the aggregate input.
        "Lecturer - AirPods":       "both:Lecturer Aggregate",
        # Direct AirPods output is detected so CLI can explain that BlackHole
        # is bypassed and ask for the Lecturer multi-output profile.
        "AirPods":                  "both:Lecturer Aggregate",
        "BlackHole":                "screen:BlackHole 2ch",
    })


@dataclass(frozen=True)
class WhisperConfig:
    model_path: str = _env("LECTURER_WHISPER_MODEL_PATH", "~/Models/faster-whisper-small")
    device: str = _env("LECTURER_WHISPER_DEVICE", "cpu")
    compute_type: str = _env("LECTURER_WHISPER_COMPUTE_TYPE", "int8")
    language: str = _env("LECTURER_WHISPER_LANGUAGE", "ru")
    beam_size: int = _env_int("LECTURER_WHISPER_BEAM_SIZE", 1)
    temperature: float = _env_float("LECTURER_WHISPER_TEMPERATURE", 0.0)

    # Параметры сегментации речи (VAD на основе громкости)
    block_duration: float = _env_float("LECTURER_BLOCK_DURATION", 0.1)
    max_segment_duration: float = _env_float("LECTURER_MAX_SEGMENT_DURATION", 8.0)
    min_speech_duration: float = _env_float("LECTURER_MIN_SPEECH_DURATION", 0.3)
    silence_duration: float = _env_float("LECTURER_SILENCE_DURATION", 0.7)
    silence_threshold: float = _env_float("LECTURER_SILENCE_THRESHOLD", 0.01)
    
    # Авто-стоп: если не было речи столько секунд — запись останавливается.
    # 0 = выключено.
    auto_stop_silence_sec: float = _env_float("LECTURER_AUTO_STOP_SILENCE_SEC", 1200.0)


@dataclass(frozen=True)
class OllamaConfig:
    url: str = _env("LECTURER_OLLAMA_URL", "http://localhost:11434/api/generate")
    model_name: str = _env("LECTURER_OLLAMA_MODEL", "qwen3.5:4b-mlx")
    temperature: float = _env_float("LECTURER_OLLAMA_TEMPERATURE", 0.0)
    think: bool = _env_bool("LECTURER_OLLAMA_THINK", False)
    timeout: int = _env_int("LECTURER_OLLAMA_TIMEOUT", 180)
    max_retries: int = _env_int("LECTURER_OLLAMA_MAX_RETRIES", 2)

    chunk_size: int = _env_int("LECTURER_CHUNK_SIZE", 12000)
    chunk_overlap: int = _env_int("LECTURER_CHUNK_OVERLAP", 500)

    # Печатать токены суммаризации в консоль по мере генерации (как было в
    # исходном ноутбуке) — удобно видеть прогресс, особенно на длинных чанках.
    stream_output: bool = _env_bool("LECTURER_OLLAMA_STREAM_OUTPUT", True)


@dataclass(frozen=True)
class AnytypeConfig:
    enabled: bool = _env_bool("LECTURER_ANYTYPE_ENABLED", True)
    api_key: str = _env("ANYTYPE_API_KEY", "")
    space_id: str = _env("ANYTYPE_SPACE_ID", "")
    api_version: str = _env("ANYTYPE_API_VERSION", "2025-11-08")
    api_base_url: str = _env("ANYTYPE_API_BASE_URL", "")
    # "page" работает всегда из коробки. "lecture_note" — кастомный тип,
    # который нужно один раз создать в приложении Anytype (Settings -> Types).
    type_key: str = _env("ANYTYPE_TYPE_KEY", "page")

    # Ключи (key, не название!) созданных вами свойств типа Lecture Note.
    # ВАЖНО: Anytype генерирует key автоматически из названия свойства при
    # создании — эти значения могут не совпасть с вашими один в один.
    # Проверить реальные ключи: GET /v1/spaces/{space_id}/properties
    # (или через MCP-инструмент API-list-properties) и поправить в .env.
    prop_source_type: str = _env("ANYTYPE_PROP_SOURCE_TYPE", "source_type")
    prop_audio_source: str = _env("ANYTYPE_PROP_AUDIO_SOURCE", "audio_source")
    prop_duration: str = _env("ANYTYPE_PROP_DURATION", "duration")
    prop_recorded_at: str = _env("ANYTYPE_PROP_RECORDED_AT", "recorded_at")
    prop_transcript: str = _env("ANYTYPE_PROP_TRANSCRIPT", "transcript")

    # Прикреплять ли сырой transcript.md как файл в свойство "Transcript"
    # (требует лишний запрос на загрузку файла — можно выключить).
    attach_transcript_file: bool = _env_bool("LECTURER_ANYTYPE_ATTACH_TRANSCRIPT", True)
    # Базовый URL локального Anytype API. Если пусто — автоопределение
    # по стандартным портам (127.0.0.1:31007, 31009).
    api_base_url: str = _env("ANYTYPE_API_BASE_URL", "")

    # ID шаблона для создания объектов типа lecture_note.
    # Узнать: python -m lecturer list-templates
    template_id: str = _env("ANYTYPE_TEMPLATE_ID", "")

    # Куда девать болтливые stderr-логи процесса `npx @anyproto/anytype-mcp`
    # (он при старте печатает полный реестр инструментов) — по умолчанию в
    # файл рядом с сессией, а не в терминал.
    quiet_mcp_logs: bool = _env_bool("LECTURER_ANYTYPE_QUIET_MCP_LOGS", False)


@dataclass(frozen=True)
class SessionConfig:
    # Где хранить сессии (аудио, транскрипт, конспект, метаданные)
    sessions_root: Path = field(
        default_factory=lambda: Path(_env("LECTURER_SESSIONS_ROOT", "~/Lectures/sessions")).expanduser()
    )
    # Куда пишется pid текущей запущенной сессии — используется командой stop
    pid_dir: Path = field(default_factory=lambda: Path(_env("LECTURER_STATE_DIR", "~/.lecturer")).expanduser())

    # Плоская папка с копиями transcript/summary всех сессий с датой в
    # имени файла — удобно смотреть/грепать всё сразу, не заходя в
    # подпапки сессий. Копии, не замена — оригиналы остаются в session.root.
    archive_dir: Path = field(
        default_factory=lambda: Path(_env("LECTURER_ARCHIVE_DIR", "~/Lectures/archive")).expanduser()
    )


@dataclass(frozen=True)
class Settings:
    audio: AudioConfig = field(default_factory=AudioConfig)
    whisper: WhisperConfig = field(default_factory=WhisperConfig)
    ollama: OllamaConfig = field(default_factory=OllamaConfig)
    anytype: AnytypeConfig = field(default_factory=AnytypeConfig)
    session: SessionConfig = field(default_factory=SessionConfig)


settings = Settings()
