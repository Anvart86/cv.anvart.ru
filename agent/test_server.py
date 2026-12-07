"""Проверки выбора языка агентом. Запуск: cd agent && python3 -m unittest test_server.py -v."""
import os
import unittest

os.environ.setdefault("YANDEX_GPT_KEY", "test")
os.environ.setdefault("YANDEX_FOLDER_ID", "test")
import server


class LangTest(unittest.TestCase):
    def test_lang_default_is_ru(self):
        self.assertEqual(server.lang_of({}), "ru")
        self.assertEqual(server.lang_of({"lang": "de"}), "ru")
        self.assertEqual(server.lang_of({"lang": "en"}), "en")

    def test_corpus_url_switches(self):
        self.assertEqual(server.corpus_url("en"), server.SITE_URL_EN)
        self.assertEqual(server.corpus_url("ru"), server.SITE_URL)


if __name__ == "__main__":
    unittest.main()
