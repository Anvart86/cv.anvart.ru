#!/usr/bin/env python3
"""Проверка согласованности пары бэкапов перед откатом cv-site.

Откат возвращает `docker-compose.yml` и `Caddyfile` одной версии. Если пара
несогласована, Caddy начинает проксировать домен на сервис, которого в compose
нет (502 на anwar.kz), или откат затирает Caddyfile без живых хостов, которые
добавили позже (n8n, mail). Проверка выполняется локально ДО любой записи на
сервер, поэтому несогласованная версия не успевает ничего сломать.

Проверки:
  1. `reverse_proxy cv-site-en:80` в Caddy-бэкапе требует сервиса `cv-site-en`
     в compose-бэкапе; `reverse_proxy cv-site:80` — сервиса `cv-site`.
  2. Каждый хост из ТЕКУЩЕГО Caddyfile должен быть в Caddy-бэкапе: откат
     вернул бы файл без живого хоста.
  3. Не-CV блоки (все, чьи хосты не входят целиком в набор CV-хостов) должны
     совпадать по нормализованному тексту: блок с теми же хостами, изменённый
     после бэкапа, означает, что откат затрёт правку n8n/mail. CV-блоки не
     сравниваются — их и откатываем.
  4. Весь текст вне CV-блоков (глобальные опции, `https://`-хосты, удалённые
     блоки) должен совпадать: иначе откат затрёт правку n8n/mail/global.
  5. Если в compose-бэкапе есть `cv-agent`, файл `--agent-image` должен быть
     непустым. По умолчанию это предупреждение (легаси-пары 1232/1238/1245
     созданы до фикса), с `--require-agent-snapshot` — ошибка.

Запуск:
  python3 tools/rollback_guard.py \\
      --compose docker-compose.yml.bak-20261208-1245 \\
      --caddy-backup Caddyfile.bak-20261208-1245 \\
      --caddy-current Caddyfile \\
      [--agent-image agent-image.bak-20261208-1245] [--require-agent-snapshot]

Код возврата: 0 — пара согласована (предупреждения возможны), 1 — откат
заблокирован или входной файл не читается, 2 — ошибка аргументов (argparse).
"""
from __future__ import annotations

import argparse
import re
import sys
from pathlib import Path

# Строка хоста Caddy в начале файла: `www.anwar.kz {` или список через запятую.
HOST_RE = re.compile(r"^([A-Za-z0-9.*_-]+(?:\s*,\s*[A-Za-z0-9.*_-]+)*)\s*\{\s*$")
UPSTREAM_RE = re.compile(r"\breverse_proxy\s+([^\s{]+)")

# Upstream Caddy → сервис compose, без которого домен получит 502.
UPSTREAM_SERVICE = {"cv-site-en:80": "cv-site-en", "cv-site:80": "cv-site"}

# Хосты, которые принадлежат cv-site и откатываются вместе с его блоками.
CV_HOSTS = {"cv.anvart.ru", "anwar.kz", "www.anwar.kz", "cv.anwar.kz"}


def read_text(path: Path) -> str:
    try:
        return path.read_text(encoding="utf-8")
    except OSError as error:
        raise SystemExit(f"не удалось прочитать {path}: {error}")


def compose_services(text: str) -> dict[str, dict[str, str]]:
    """Сервисы compose: имя → {'image': тег}. Разбор под `services:` с отступом 2."""
    services: dict[str, dict[str, str]] = {}
    inside = False
    current: str | None = None
    for line in text.splitlines():
        if re.match(r"^services:\s*$", line):
            inside = True
            current = None
            continue
        if not inside:
            continue
        if re.match(r"^\S", line):  # следующий ключ верхнего уровня: volumes, networks…
            inside = False
            current = None
            continue
        service = re.match(r"^  ([A-Za-z0-9_.-]+):\s*$", line)
        if service:
            current = service.group(1)
            services[current] = {}
            continue
        image = re.match(r"^    image:\s*(\S+)\s*$", line)
        if image and current:
            services[current]["image"] = image.group(1).strip("\"'")
    return services


def caddy_blocks(text: str) -> list[dict]:
    """Блоки сайтов Caddy: [{'hosts': [...], 'upstreams': [...], 'lines': [...]}]."""
    blocks: list[dict] = []
    depth = 0
    current: dict | None = None
    for line in text.splitlines():
        if depth == 0:
            match = HOST_RE.match(line)
            if not match:
                continue
            current = {
                "hosts": [host.strip() for host in match.group(1).split(",")],
                "upstreams": [],
                "lines": [],
            }
            blocks.append(current)
        current["lines"].append(line)
        upstream = UPSTREAM_RE.search(line)
        if upstream:
            current["upstreams"].append(upstream.group(1))
        depth += line.count("{") - line.count("}")
        if depth <= 0:
            depth = 0
            current = None
    return blocks


def normalized_block(block: dict) -> str:
    """Текст блока без отступов, пустых строк и комментариев — для сравнения."""
    lines: list[str] = []
    for line in block["lines"]:
        stripped = line.strip()
        if not stripped or stripped.startswith("#"):
            continue
        lines.append(" ".join(stripped.split()))
    return "\n".join(lines)


def block_key(block: dict) -> tuple[str, ...]:
    return tuple(sorted(set(block["hosts"])))


def non_cv_blocks(blocks: list[dict]) -> dict[tuple[str, ...], dict]:
    """Блоки, которые откат CV не должен трогать: n8n, mail и прочее."""
    return {
        block_key(block): block
        for block in blocks
        if not set(block["hosts"]) <= CV_HOSTS
    }


def strip_cv_blocks(text: str) -> str:
    """Текст Caddyfile без блоков визитки: глобальные опции и чужие сайты.

    Удаляется блок целиком, если все его хосты — CV-хосты. Всё остальное
    (глобальные опции, `https://`-хосты, n8n, mail, новые блоки) остаётся.
    """
    kept: list[str] = []
    depth = 0
    inside_cv = False
    for line in text.splitlines():
        if depth == 0:
            match = HOST_RE.match(line)
            inside_cv = bool(match) and set(
                host.strip() for host in match.group(1).split(",")
            ) <= CV_HOSTS
        if not inside_cv:
            kept.append(line)
        depth += line.count("{") - line.count("}")
        if depth <= 0:
            depth = 0
            inside_cv = False
    return "\n".join(kept)


def normalized_text(text: str) -> str:
    """Нормализация текста: без отступов, пустых строк и комментариев."""
    lines: list[str] = []
    for line in text.splitlines():
        stripped = line.strip()
        if not stripped or stripped.startswith("#"):
            continue
        lines.append(" ".join(stripped.split()))
    return "\n".join(lines)


def hosts_of(blocks: list[dict]) -> list[str]:
    seen: list[str] = []
    for block in blocks:
        for host in block["hosts"]:
            if host not in seen:
                seen.append(host)
    return seen


def upstreams_of(blocks: list[dict]) -> list[str]:
    seen: list[str] = []
    for block in blocks:
        for upstream in block["upstreams"]:
            if upstream not in seen:
                seen.append(upstream)
    return seen


def read_snapshot(path: Path | None) -> tuple[str, str]:
    """Состояние снимка агента: (image id или '', человекочитаемое описание)."""
    if path is None:
        return "", "не передан"
    if not path.is_file():
        return "", f"файла {path} нет"
    try:
        value = path.read_text(encoding="utf-8").strip()
    except OSError as error:
        return "", f"не читается: {error}"
    if not value:
        return "", "файл пуст"
    return value, value


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(
        description="Проверить, что бэкапы compose и Caddy составляют рабочую пару."
    )
    parser.add_argument("--compose", type=Path, required=True,
                        help="docker-compose.yml.bak-<версия>")
    parser.add_argument("--caddy-backup", type=Path, required=True,
                        help="Caddyfile.bak-<версия>")
    parser.add_argument("--caddy-current", type=Path, required=True,
                        help="текущий Caddyfile на сервере")
    parser.add_argument("--agent-image", type=Path, default=None,
                        help="agent-image.bak-<версия> (может отсутствовать или быть пустым)")
    parser.add_argument("--require-agent-snapshot", action="store_true",
                        help="пустой снимок агента считать ошибкой, а не предупреждением")
    args = parser.parse_args(argv)

    compose_text = read_text(args.compose)
    backup_text = read_text(args.caddy_backup)
    current_text = read_text(args.caddy_current)

    services = compose_services(compose_text)
    backup_blocks = caddy_blocks(backup_text)
    current_blocks = caddy_blocks(current_text)
    backup_hosts = hosts_of(backup_blocks)
    current_hosts = hosts_of(current_blocks)
    upstreams = upstreams_of(backup_blocks)
    snapshot, snapshot_state = read_snapshot(args.agent_image)

    problems: list[str] = []
    warnings: list[str] = []

    print(f"compose-бэкап: {args.compose}")
    print("  services: " + (", ".join(sorted(services)) or "нет"))
    for name in sorted(services):
        image = services[name].get("image") or "собирается на месте"
        print(f"    {name}: {image}")
    print(f"Caddy-бэкап: {args.caddy_backup}")
    print("  hosts: " + (", ".join(backup_hosts) or "нет"))
    print("  upstreams: " + (", ".join(upstreams) or "нет"))
    print(f"текущий Caddyfile: {args.caddy_current}")
    print("  hosts: " + (", ".join(current_hosts) or "нет"))

    backup_non_cv = non_cv_blocks(backup_blocks)
    current_non_cv = non_cv_blocks(current_blocks)
    print("  не-CV блоки (не откатываются): "
          + (", ".join(", ".join(key) for key in current_non_cv) or "нет"))

    for upstream in sorted(upstreams):
        service = UPSTREAM_SERVICE.get(upstream)
        if service and service not in services:
            problems.append(
                f"Caddy-бэкап проксирует на {upstream}, но сервиса {service} в compose-бэкапе нет"
            )

    missing_hosts = [host for host in current_hosts if host not in backup_hosts]
    for host in missing_hosts:
        problems.append(
            f"хост {host} есть в текущем Caddyfile, но его нет в Caddy-бэкапе: "
            "откат удалит живой сайт"
        )

    for key, current_block in current_non_cv.items():
        backup_block = backup_non_cv.get(key)
        if backup_block is None:
            # Новый не-CV блок: его хосты уже поймала проверка missing_hosts.
            continue
        if normalized_block(current_block) != normalized_block(backup_block):
            problems.append(
                "блок " + ", ".join(key) + " изменён после бэкапа: "
                "откат затрёт правку n8n/mail"
            )

    # Весь текст вне CV-блоков: глобальные опции, https://-хосты, удалённые
    # блоки. Per-block проверки выше дают точное сообщение, эта — страхует
    # всё, что не распозналось как блок.
    if normalized_text(strip_cv_blocks(current_text)) != normalized_text(strip_cv_blocks(backup_text)):
        problems.append(
            "Caddyfile вне блоков визитки изменён после бэкапа: "
            "откат затрёт n8n/mail/global"
        )

    print("снимок образа агента: " + snapshot_state)
    if "cv-agent" in services:
        if snapshot:
            print(f"  для отката cv-agent: {snapshot}")
        else:
            message = (
                "в compose-бэкапе есть cv-agent, но снимка образа нет "
                "(" + snapshot_state + "): агент не будет откачен, останется текущий"
            )
            if args.require_agent_snapshot:
                problems.append(message)
            else:
                warnings.append(message)
    else:
        print("  cv-agent в compose-бэкапе нет — агент не откатывается")

    for warning in warnings:
        print("предупреждение: " + warning, file=sys.stderr)

    if problems:
        for problem in problems:
            print("ошибка: " + problem, file=sys.stderr)
        print("Итог: пара НЕ согласована, откат заблокирован до записи на сервер", file=sys.stderr)
        return 1

    print("Итог: пара согласована, откат можно выполнять")
    return 0


if __name__ == "__main__":
    sys.exit(main())
