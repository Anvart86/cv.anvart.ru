#!/usr/bin/env python3
"""Тесты tools/rollback_guard.py. Запуск: python3 tools/test_rollback_guard.py -v.

Каждая проверка запускает guard отдельным процессом: важно поведение CLI
(коды возврата и сообщения), а не внутренние функции.
"""
from __future__ import annotations

import subprocess
import sys
import tempfile
import textwrap
import unittest
from pathlib import Path

GUARD = Path(__file__).resolve().parent / "rollback_guard.py"

COMPOSE_FULL = """\
services:
  cv-site:
    image: cv-site:20261208-1245
    build:
      context: ./releases/20261208-1245/site
      dockerfile: Dockerfile
    container_name: cv-site
  cv-site-en:
    image: cv-site-en:20261208-1245
    container_name: cv-site-en
  cv-agent:
    profiles: ["agent"]
    build:
      context: ./agent
    container_name: cv-agent
volumes:
  cv_agent_data:
"""

# Пара 20261208-1238: Caddy уже проксирует anwar.kz на cv-site-en, compose — без него.
COMPOSE_1238 = """\
services:
  cv-site:
    image: cv-site:8304975-r2
    container_name: cv-site
  cv-agent:
    profiles: ["agent"]
    build:
      context: ./agent
"""

CADDY_FULL = """\
n8n.anvart.ru {
    reverse_proxy n8n:5678
}

cv.anvart.ru {
    handle /api/agent* {
        reverse_proxy cv-agent:8080
    }
    handle {
        reverse_proxy cv-site:80
    }
}

mail.anwar.kz {
    respond "mail" 200
}

anwar.kz, www.anwar.kz {
    handle /api/agent* {
        reverse_proxy cv-agent:8080
    }
    handle {
        reverse_proxy cv-site-en:80
    }
}

cv.anwar.kz {
    redir https://anwar.kz{uri} permanent
}
"""


class GuardTest(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)

    def write(self, name: str, text: str) -> Path:
        path = self.root / name
        path.write_text(textwrap.dedent(text), encoding="utf-8")
        return path

    def run_guard(self, *args: str) -> subprocess.CompletedProcess:
        return subprocess.run(
            [sys.executable, str(GUARD), *args],
            capture_output=True, text=True, timeout=30,
        )

    def args(self, compose: Path, caddy: Path, current: Path,
             agent: Path | None = None, extra: tuple[str, ...] = ()) -> list[str]:
        argv = ["--compose", str(compose), "--caddy-backup", str(caddy),
                "--caddy-current", str(current)]
        if agent is not None:
            argv += ["--agent-image", str(agent)]
        return argv + list(extra)

    def test_consistent_pair_is_allowed(self) -> None:
        compose = self.write("compose.yml", COMPOSE_FULL)
        caddy = self.write("Caddyfile.bak", CADDY_FULL)
        current = self.write("Caddyfile", CADDY_FULL)
        agent = self.write("agent-image", "sha256:" + "a" * 64)
        done = self.run_guard(*self.args(compose, caddy, current, agent))
        self.assertEqual(done.returncode, 0, done.stderr + done.stdout)
        self.assertIn("Итог: пара согласована", done.stdout)
        self.assertIn("cv-site-en:80", done.stdout)
        self.assertIn("n8n.anvart.ru", done.stdout)
        self.assertIn("sha256:" + "a" * 64, done.stdout)

    def test_1238_pair_is_blocked(self) -> None:
        """Caddy 1238 уже на cv-site-en, compose 1238 без него — 502 после отката."""
        compose = self.write("compose-1238.yml", COMPOSE_1238)
        caddy = self.write("Caddyfile.bak-1238", CADDY_FULL)
        current = self.write("Caddyfile", CADDY_FULL)
        done = self.run_guard(*self.args(compose, caddy, current))
        self.assertEqual(done.returncode, 1, done.stderr + done.stdout)
        self.assertIn("cv-site-en", done.stderr)
        self.assertIn("НЕ согласована", done.stderr)

    def test_host_missing_from_backup_is_blocked(self) -> None:
        compose = self.write("compose.yml", COMPOSE_FULL)
        caddy = self.write("Caddyfile.bak", CADDY_FULL.replace("n8n.anvart.ru {\n"
                                                               "    reverse_proxy n8n:5678\n}\n\n", ""))
        current = self.write("Caddyfile", CADDY_FULL)
        done = self.run_guard(*self.args(compose, caddy, current))
        self.assertEqual(done.returncode, 1, done.stderr + done.stdout)
        self.assertIn("n8n.anvart.ru", done.stderr)
        self.assertIn("откат удалит живой сайт", done.stderr)

    def test_non_cv_block_change_is_blocked(self) -> None:
        """Правку маршрута n8n после бэкапа откат не должен затирать."""
        compose = self.write("compose.yml", COMPOSE_FULL)
        caddy = self.write("Caddyfile.bak", CADDY_FULL)
        current = self.write("Caddyfile", CADDY_FULL.replace("reverse_proxy n8n:5678",
                                                             "reverse_proxy n8n:9999"))
        done = self.run_guard(*self.args(compose, caddy, current))
        self.assertEqual(done.returncode, 1, done.stderr + done.stdout)
        self.assertIn("n8n.anvart.ru", done.stderr)
        self.assertIn("затрёт правку n8n/mail", done.stderr)

    def test_global_option_change_is_blocked(self) -> None:
        """Глобальные опции Caddy не распознаются как блок и не должны теряться."""
        compose = self.write("compose.yml", COMPOSE_FULL)
        caddy = self.write("Caddyfile.bak", CADDY_FULL)
        current = self.write("Caddyfile", "{\n    email admin@example.com\n}\n\n" + CADDY_FULL)
        done = self.run_guard(*self.args(compose, caddy, current))
        self.assertEqual(done.returncode, 1, done.stderr + done.stdout)
        self.assertIn("вне блоков визитки", done.stderr)

    def test_https_host_added_is_blocked(self) -> None:
        """Блок с https://-хостом не ловится HOST_RE, но его удаление — потеря."""
        compose = self.write("compose.yml", COMPOSE_FULL)
        caddy = self.write("Caddyfile.bak", CADDY_FULL)
        current = self.write("Caddyfile", CADDY_FULL + "\nhttps://another.anwar.kz {\n    respond \"x\" 200\n}\n")
        done = self.run_guard(*self.args(compose, caddy, current))
        self.assertEqual(done.returncode, 1, done.stderr + done.stdout)
        self.assertIn("вне блоков визитки", done.stderr)

    def test_removed_mail_block_is_blocked(self) -> None:
        """Удалённый из текущего файла блок mail откат вернул бы из бэкапа."""
        compose = self.write("compose.yml", COMPOSE_FULL)
        caddy = self.write("Caddyfile.bak", CADDY_FULL)
        current = self.write("Caddyfile", CADDY_FULL.replace(
            'mail.anwar.kz {\n    respond "mail" 200\n}\n\n', ""))
        done = self.run_guard(*self.args(compose, caddy, current))
        self.assertEqual(done.returncode, 1, done.stderr + done.stdout)
        self.assertIn("вне блоков визитки", done.stderr)

    def test_cv_block_change_is_allowed(self) -> None:
        """CV-блоки откатываются намеренно: их расхождение не блокирует откат."""
        compose = self.write("compose.yml", COMPOSE_FULL)
        caddy = self.write("Caddyfile.bak", CADDY_FULL.replace(
            "anwar.kz, www.anwar.kz {\n",
            "anwar.kz, www.anwar.kz {\n"
            "    handle /automation.html {\n"
            "        redir https://cv.anvart.ru/automation.html permanent\n"
            "    }\n",
        ))
        current = self.write("Caddyfile", CADDY_FULL)
        done = self.run_guard(*self.args(compose, caddy, current))
        self.assertEqual(done.returncode, 0, done.stderr + done.stdout)
        self.assertIn("Итог: пара согласована", done.stdout)

    def test_empty_agent_snapshot_warns_by_default(self) -> None:
        compose = self.write("compose.yml", COMPOSE_FULL)
        caddy = self.write("Caddyfile.bak", CADDY_FULL)
        current = self.write("Caddyfile", CADDY_FULL)
        agent = self.write("agent-image", "")
        done = self.run_guard(*self.args(compose, caddy, current, agent))
        self.assertEqual(done.returncode, 0, done.stderr + done.stdout)
        self.assertIn("предупреждение", done.stderr)
        self.assertIn("агент не будет откачен", done.stderr)
        self.assertIn("Итог: пара согласована", done.stdout)

    def test_empty_agent_snapshot_is_error_when_required(self) -> None:
        compose = self.write("compose.yml", COMPOSE_FULL)
        caddy = self.write("Caddyfile.bak", CADDY_FULL)
        current = self.write("Caddyfile", CADDY_FULL)
        agent = self.write("agent-image", "")
        done = self.run_guard(*self.args(compose, caddy, current, agent,
                                         ("--require-agent-snapshot",)))
        self.assertEqual(done.returncode, 1, done.stderr + done.stdout)
        self.assertIn("снимка образа нет", done.stderr)

    def test_missing_agent_image_file_warns(self) -> None:
        compose = self.write("compose.yml", COMPOSE_FULL)
        caddy = self.write("Caddyfile.bak", CADDY_FULL)
        current = self.write("Caddyfile", CADDY_FULL)
        done = self.run_guard(*self.args(compose, caddy, current,
                                         self.root / "нет-такого-файла"))
        self.assertEqual(done.returncode, 0, done.stderr + done.stdout)
        self.assertIn("файла", done.stderr)

    def test_compose_without_agent_needs_no_snapshot(self) -> None:
        compose_text = COMPOSE_FULL.replace(
            '  cv-agent:\n'
            '    profiles: ["agent"]\n'
            '    build:\n'
            '      context: ./agent\n'
            '    container_name: cv-agent\n', "")
        compose = self.write("compose-no-agent.yml", compose_text)
        caddy = self.write("Caddyfile.bak", CADDY_FULL)
        current = self.write("Caddyfile", CADDY_FULL)
        done = self.run_guard(*self.args(compose, caddy, current,
                                         extra=("--require-agent-snapshot",)))
        self.assertEqual(done.returncode, 0, done.stderr + done.stdout)
        self.assertIn("cv-agent в compose-бэкапе нет", done.stdout)

    def test_missing_compose_file_fails_loudly(self) -> None:
        caddy = self.write("Caddyfile.bak", CADDY_FULL)
        current = self.write("Caddyfile", CADDY_FULL)
        done = self.run_guard(*self.args(self.root / "нет-такого.yml", caddy, current))
        self.assertEqual(done.returncode, 1)
        self.assertIn("не удалось прочитать", done.stderr)


if __name__ == "__main__":
    unittest.main()
