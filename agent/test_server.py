"""Проверки выбора языка агентом. Запуск: cd agent && python3 -m unittest test_server.py -v."""
import contextlib
import io
import json
import os
import tempfile
import time
import unittest
import urllib.error
from unittest import mock

os.environ.setdefault("YANDEX_GPT_KEY", "test")
os.environ.setdefault("YANDEX_FOLDER_ID", "test")
import server

FILLER_RU = "Русский текст о кандидате. " * 120   # больше порога build_corpus в 2000 символов
FILLER_EN = "English text about the candidate. " * 120
PAGE = """<html><body>
<header class="header"><p>{filler}</p></header>
<section id="summary"><p>{filler}</p>
<div data-agent-id="summary-card"><p>{filler}</p></div></section>
</body></html>"""


def write_page(directory, name, filler):
    path = os.path.join(directory, name)
    with open(path, "w", encoding="utf-8") as f:
        f.write(PAGE.format(filler=filler))
    return "file://" + path


class LangTest(unittest.TestCase):
    def test_lang_default_is_ru(self):
        self.assertEqual(server.lang_of({}), "ru")
        self.assertEqual(server.lang_of({"lang": "de"}), "ru")
        self.assertEqual(server.lang_of({"lang": "en"}), "en")

    def test_corpus_url_switches(self):
        self.assertEqual(server.corpus_url("en"), server.SITE_URL_EN)
        self.assertEqual(server.corpus_url("ru"), server.SITE_URL)


class HandlerErrorsTest(unittest.TestCase):
    """Ошибки HTTP-слоя: страница печатает error как есть, поэтому язык важен."""

    @staticmethod
    def call(payload, content_type="application/json"):
        raw = json.dumps(payload).encode()
        sent = []

        class FakeHandler(server.Handler):
            path = "/api/agent"

            def __init__(self):
                self.headers = {"Content-Type": content_type,
                                "Content-Length": str(len(raw))}
                self.rfile = io.BytesIO(raw)
                self.client_address = ("127.0.0.1", 1)

            def _json(self, code, obj):
                sent.append((code, obj))

        FakeHandler().do_POST()
        return sent[-1]

    def test_busy_error_follows_request_lang(self):
        held = 0
        try:
            while server._parallel.acquire(blocking=False):
                held += 1
            self.assertEqual(held, server.MAX_PARALLEL)
            code_en, obj_en = self.call({"message": "Hello", "lang": "en"})
            code_ru, obj_ru = self.call({"message": "Здравствуйте"})
        finally:
            for _ in range(held):
                server._parallel.release()
        self.assertEqual((code_en, code_ru), (429, 429))
        self.assertEqual(obj_en["error"], server.TEXTS["en"]["busy"])
        self.assertEqual(obj_ru["error"], server.TEXTS["ru"]["busy"])
        self.assertIn("busy with other visitors", obj_en["error"])
        self.assertIn("занят другими посетителями", obj_ru["error"])

    def test_internal_error_is_english_for_lang_en(self):
        def boom(payload, ip):
            raise RuntimeError("boom")

        out = io.StringIO()
        with mock.patch.object(server, "answer", boom), contextlib.redirect_stdout(out):
            code, obj = self.call({"message": "Hello", "lang": "en"})
        self.assertEqual(code, 500)
        self.assertEqual(obj["error"], "Internal agent error.")
        self.assertIn("RuntimeError: boom", out.getvalue())

    def test_client_errors_are_neutral_english(self):
        code, obj = self.call({"message": "Здравствуйте", "lang": "ru"},
                              content_type="text/plain")
        self.assertEqual((code, obj), (415, {"error": "JSON required"}))


class CorpusTest(unittest.TestCase):
    """Корпуса из временных file:// страниц: без сети, без ключа Yandex и без SQLite."""

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.ru_url = write_page(self.tmp.name, "ru.html", FILLER_RU)
        self.en_url = write_page(self.tmp.name, "en.html", FILLER_EN)
        self.missing = "file://" + os.path.join(self.tmp.name, "missing.html")
        self.saved = (server.SITE_URL, server.SITE_URL_EN)
        self.addCleanup(self._restore)
        self._clear()

    def _restore(self):
        server.SITE_URL, server.SITE_URL_EN = self.saved
        self._clear()

    @staticmethod
    def _clear():
        for c in server._corpus.values():
            c.update(text="", cards=[], hash="", ts=0.0)
        server._fail.clear()

    def test_get_corpus_returns_snapshot_copy(self):
        """answer() читает text/cards/hash одного обновления: возвращённый dict — копия."""
        server.SITE_URL, server.SITE_URL_EN = self.ru_url, self.en_url
        first = server.get_corpus("ru")
        self.assertEqual(first["cards"], ["summary-card"])
        cached_hash = first["hash"]

        first["cards"].clear()
        first["text"] = "подмена"
        first["hash"] = "подмена"

        second = server.get_corpus("ru")
        self.assertIsNot(first, second)
        self.assertIsNot(first["cards"], second["cards"])
        self.assertEqual(second["cards"], ["summary-card"])
        self.assertNotEqual(second["text"], "подмена")
        self.assertEqual(second["hash"], cached_hash)
        self.assertEqual(server._corpus["ru"]["hash"], cached_hash)
        self.assertNotEqual(server._corpus["ru"]["text"], "подмена")
        self.assertEqual(server._corpus["ru"]["cards"], ["summary-card"])

    def test_en_fallback_and_strict_mode(self):
        server.SITE_URL, server.SITE_URL_EN = self.ru_url, self.missing
        ru = server.get_corpus("ru")
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            en = server.get_corpus("en")
            with self.assertRaises(Exception):
                server.get_corpus("en", fallback=False)
        self.assertEqual(en["hash"], ru["hash"])
        self.assertIn("fallback ru", out.getvalue())

    def test_failed_en_is_not_retried_for_five_minutes(self):
        server.SITE_URL, server.SITE_URL_EN = self.ru_url, "http://cv-site-en.test/"
        attempts = []

        def down(*args, **kwargs):
            attempts.append(1)
            raise urllib.error.URLError("site is down")

        out = io.StringIO()
        with mock.patch.object(server.urllib.request, "urlopen", down), contextlib.redirect_stdout(out):
            server.get_corpus("en")  # первая попытка: сеть, затем fallback на русский
            server.get_corpus("en")  # в пределах 5 минут — без сети
        self.assertEqual(len(attempts), 1)
        self.assertIn("fallback ru", out.getvalue())

        server._fail["en"] = (time.time() - server.CORPUS_FAIL_TTL - 1, "старая ошибка")
        with mock.patch.object(server.urllib.request, "urlopen", down), \
                contextlib.redirect_stdout(io.StringIO()):
            with self.assertRaises(Exception):
                server.get_corpus("en", fallback=False)
        self.assertEqual(len(attempts), 2)  # после истечения окна попытка повторяется

    def test_answer_picks_prompt_and_corpus_by_lang(self):
        server.SITE_URL, server.SITE_URL_EN = self.ru_url, self.en_url
        ru, en = server.get_corpus("ru"), server.get_corpus("en")
        sent = []

        def fake_call(messages, cards, tool_choice=None, timeout=25):
            sent.append(messages)
            return {"choices": [{"message": {"content": "ok"}}], "usage": {}}

        with mock.patch.object(server, "call_model", fake_call), \
                mock.patch.object(server, "admit", lambda ip: None), \
                mock.patch.object(server, "spend", lambda rub: None), \
                mock.patch.object(server, "write_log", lambda **f: None):
            code_en, _ = server.answer({"message": "What is his experience?", "lang": "en"}, "test")
            code_ru, _ = server.answer({"message": "Какой у него опыт?"}, "test")

        self.assertEqual((code_en, code_ru), (200, 200))
        system_en, system_ru = sent[0][0]["content"], sent[1][0]["content"]
        self.assertIn("Answer in English", system_en)
        self.assertIn("Отвечай по-русски", system_ru)
        self.assertIn(en["text"], system_en)
        self.assertIn(ru["text"], system_ru)
        self.assertNotIn(ru["text"], system_en)
        self.assertNotIn(en["text"], system_ru)

    def test_health_reports_null_for_missing_english(self):
        server.SITE_URL, server.SITE_URL_EN = self.ru_url, self.missing
        ru = server.get_corpus("ru")
        sent = []

        class FakeHandler(server.Handler):
            path = "/api/agent/health"

            def __init__(self):
                pass

            def _json(self, code, obj):
                sent.append((code, obj))

        with contextlib.redirect_stdout(io.StringIO()):
            FakeHandler().do_GET()

        self.assertEqual(len(sent), 1)
        code, data = sent[0]
        self.assertEqual(code, 200)
        self.assertIs(data["ok"], True)
        self.assertEqual(data["ru"], {"corpus": ru["hash"], "chars": len(ru["text"]),
                                      "cards": len(ru["cards"])})
        self.assertIsNone(data["en"])


if __name__ == "__main__":
    unittest.main()
