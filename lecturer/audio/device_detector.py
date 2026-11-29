"""
Автоматическое определение режима записи по текущим системным устройствам.

Логика:
1. SwitchAudioSource -c -t output  -> имя активного output-устройства
2. SwitchAudioSource -c -t input   -> имя активного input-устройства
3. По таблице маппинга (config.py) определяем AudioSourceMode и имена
   конкретных sounddevice-устройств для захвата.

Почему SwitchAudioSource, а не osascript / sounddevice:
  osascript умеет только громкость, не имя устройства.
  sounddevice.query_devices() показывает дефолтное устройство по индексу,
  но имя не всегда совпадает с тем что видно в System Settings.
  SwitchAudioSource -c возвращает точное display-имя — ровно то,
  что пользователь видит в Audio MIDI Setup.
"""

from __future__ import annotations

import logging
import shutil
import subprocess

logger = logging.getLogger(__name__)


def _run(cmd: list[str]) -> str | None:
    try:
        result = subprocess.run(cmd, capture_output=True, text=True, timeout=5)
        if result.returncode != 0:
            logger.debug(
                "Команда %s вернула %s: %s", cmd, result.returncode, result.stderr
            )
            return None
        # Ignore control characters occasionally printed by CoreAudio helpers.
        value = "".join(char for char in result.stdout if char.isprintable()).strip()
        return value or None
    except Exception as e:
        logger.debug("Команда %s упала: %s", cmd, e)
        return None


def get_active_output_device() -> str | None:
    """Имя текущего output-устройства macOS."""
    if shutil.which("SwitchAudioSource"):
        name = _run(["SwitchAudioSource", "-c", "-t", "output"])
        if name:
            return name
    return _default_device_name("output")


def get_active_input_device() -> str | None:
    """Имя текущего input-устройства macOS."""
    if shutil.which("SwitchAudioSource"):
        name = _run(["SwitchAudioSource", "-c", "-t", "input"])
        if name:
            return name
    return _default_device_name("input")


def _default_device_name(kind: str) -> str | None:
    """PortAudio/CoreAudio defaults also work in bundles without Homebrew."""
    import sounddevice as sd

    try:
        return sd.query_devices(kind=kind)["name"]
    except Exception as exc:
        logger.debug("Default %s device unavailable: %s", kind, exc)
        return None


def detect_source_mode(
    device_map: dict[str, str],
    fallback_mode: str = "mic",
    fallback_device: str = "default",
) -> tuple[str, str]:
    """
    Определяет режим записи и имя sounddevice-устройства по активным
    системным устройствам и таблице маппинга из конфига.

    Возвращает: (mode, device_name)
    mode — одно из: screen | mic | both

    Алгоритм:
    1. Берём имена активных output и input устройств
    2. Ищем первое совпадение в device_map (проверка по вхождению строки,
       регистронезависимо, более длинные ключи проверяются первыми)
    3. Если совпадение не найдено — возвращаем fallback 'mic'
    """

    output_dev = get_active_output_device()
    input_dev = get_active_input_device()

    logger.info("Системные устройства: output=%r, input=%r", output_dev, input_dev)

    if output_dev is None:
        logger.warning(
            "Не удалось определить output-устройство — использую fallback '%s'.",
            fallback_mode,
        )
        return fallback_mode, fallback_device

    # Сортируем ключи по убыванию длины — более специфичные совпадения
    # (например "Lecturer Aggregate") побеждают над общими ("Lecturer").
    sorted_keys = sorted(device_map.keys(), key=len, reverse=True)

    for key in sorted_keys:
        if key.lower() in output_dev.lower():
            mode, device_name = _parse_map_value(device_map[key], output_dev, input_dev)
            logger.info("Определён режим: %s (устройство: %s)", mode, device_name)
            return mode, device_name

    # Не нашли output в таблице — смотрим на input
    logger.warning(
        "Output-устройство %r не найдено в таблице маппинга. "
        "Попробую использовать input-устройство.",
        output_dev,
    )
    if input_dev:
        for key in sorted_keys:
            if key.lower() in input_dev.lower():
                mode, device_name = _parse_map_value(
                    device_map[key], output_dev, input_dev
                )
                logger.info(
                    "Определён режим по input: %s (устройство: %s)", mode, device_name
                )
                return mode, device_name

    logger.warning(
        "Устройство не распознано, fallback: режим '%s', устройство '%s'.",
        fallback_mode,
        fallback_device,
    )
    return fallback_mode, fallback_device


def _parse_map_value(
    value: str,
    output_dev: str | None,
    input_dev: str | None,
) -> tuple[str, str]:
    """
    Значение в device_map: "<mode>:<device_name>" или просто "<mode>".
    Если device_name не указан явно — подставляем имя активного устройства.
    """
    if ":" in value:
        mode, device_name = value.split(":", 1)
        return mode.strip(), device_name.strip()
    mode = value.strip()
    # device_name по умолчанию: для input-режимов берём input, иначе output
    if mode == "mic":
        return mode, input_dev or "default"
    return mode, output_dev or "default"


def _find_device(name: str | None, device_map: dict) -> str | None:
    if name is None:
        return None
    sorted_keys = sorted(device_map.keys(), key=len, reverse=True)
    for key in sorted_keys:
        if key.lower() in name.lower():
            value = device_map[key]
            if ":" in value:
                return value.split(":", 1)[1].strip()
    return name
