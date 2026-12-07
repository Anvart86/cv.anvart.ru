#!/usr/bin/env python3
"""Сверка структуры русской (index.html) и английской (en/index.html) страниц.

Скрипт сравнивает разметку, от которой зависит работа сайта и ИИ-агента:
секции, карточки data-agent-id, дату обновления, hreflang, canonical и
переключатель языка. Текст не сравнивается — только структура и адреса.
"""
from __future__ import annotations

import argparse
import re
import sys
from datetime import date
from html.parser import HTMLParser
from pathlib import Path

RU_URL = "https://cv.anvart.ru/"
EN_URL = "https://anwar.kz/"

DEFAULT_RU = Path("index.html")
DEFAULT_EN = Path("en/index.html")

# Переключатель — ссылка ровно на корень соседней языковой версии.
LANG_ROOTS = {RU_URL, EN_URL}

HREFLANG_EXPECTED = {
    "ru": RU_URL,
    "en": EN_URL,
    "x-default": EN_URL,
}
CANONICAL_EXPECTED = {"ru": RU_URL, "en": EN_URL}
SWITCH_EXPECTED = {"ru": EN_URL, "en": RU_URL}

RU_MONTHS = {
    "января": 1,
    "февраля": 2,
    "марта": 3,
    "апреля": 4,
    "мая": 5,
    "июня": 6,
    "июля": 7,
    "августа": 8,
    "сентября": 9,
    "октября": 10,
    "ноября": 11,
    "декабря": 12,
}
EN_MONTHS = {
    "january": 1,
    "february": 2,
    "march": 3,
    "april": 4,
    "may": 5,
    "june": 6,
    "july": 7,
    "august": 8,
    "september": 9,
    "october": 10,
    "november": 11,
    "december": 12,
}
MONTHS = {**RU_MONTHS, **EN_MONTHS}

_DATE_LABEL_RE = re.compile(r"^\s*(?:Обновлено|Updated)\b[:\s]*", re.IGNORECASE)
_DAY_MONTH_YEAR_RE = re.compile(r"^(\d{1,2})\s+([^\W\d_]+)\s+(\d{4})", re.UNICODE)
_MONTH_DAY_YEAR_RE = re.compile(r"^([^\W\d_]+)\s+(\d{1,2}),?\s+(\d{4})", re.UNICODE)
_ISO_DATE_RE = re.compile(r"^(\d{4})-(\d{1,2})-(\d{1,2})")


def _checked_date(year: int, month: int, day: int) -> tuple[int, int, int] | None:
    """Возвращает (год, месяц, день), если такая дата существует."""
    try:
        date(year, month, day)
    except ValueError:
        return None
    return (year, month, day)


def _parse_updated(text: str) -> tuple[int, int, int] | None:
    """Разбирает подпись «Обновлено 3 декабря 2026» / «Updated December 3, 2026»."""
    text = " ".join(text.replace("\u00a0", " ").split())
    text = _DATE_LABEL_RE.sub("", text, count=1).strip().rstrip(".").strip()
    if not text:
        return None

    iso = _ISO_DATE_RE.match(text)
    if iso:
        return _checked_date(int(iso.group(1)), int(iso.group(2)), int(iso.group(3)))

    day_month_year = _DAY_MONTH_YEAR_RE.match(text)
    if day_month_year:
        month = MONTHS.get(day_month_year.group(2).lower())
        if month is not None:
            return _checked_date(
                int(day_month_year.group(3)), month, int(day_month_year.group(1))
            )

    month_day_year = _MONTH_DAY_YEAR_RE.match(text)
    if month_day_year:
        month = MONTHS.get(month_day_year.group(1).lower())
        if month is not None:
            return _checked_date(
                int(month_day_year.group(3)), month, int(month_day_year.group(2))
            )

    return None


class _PageParser(HTMLParser):
    """Собирает структурные признаки страницы, не заходя в текст."""

    def __init__(self) -> None:
        super().__init__(convert_charrefs=True)
        self.lang: str | None = None
        self.sections: list[str] = []
        self.cards: dict[str, list[str]] = {}
        self.articles: dict[str, int] = {}
        self.h2_count = 0
        self.updated: tuple[int, int, int] | None = None
        self.hreflang: dict[str, str] = {}
        self.canonical: str | None = None
        self.switch: str | None = None
        self._section_stack: list[str | None] = []
        self._in_updated = False
        self._updated_parts: list[str] = []

    def _current_section(self) -> str:
        return next((item for item in reversed(self._section_stack) if item), "")

    def handle_starttag(self, tag: str, attrs: list[tuple[str, str | None]]) -> None:
        attributes = {name: value or "" for name, value in attrs}

        if tag == "html":
            lang = attributes.get("lang", "").strip().lower()
            if lang:
                self.lang = lang

        elif tag == "link":
            rel = attributes.get("rel", "").lower().split()
            href = attributes.get("href", "").strip()
            if "canonical" in rel and href:
                self.canonical = href
            if "alternate" in rel:
                code = attributes.get("hreflang", "").strip().lower()
                if code and href:
                    self.hreflang[code] = href

        elif tag == "section":
            section_id = attributes.get("id", "").strip() or None
            self._section_stack.append(section_id)
            if section_id:
                self.sections.append(section_id)
                self.cards.setdefault(section_id, [])
                self.articles.setdefault(section_id, 0)

        elif tag == "article":
            section = self._current_section()
            self.articles[section] = self.articles.get(section, 0) + 1

        elif tag == "h2":
            self.h2_count += 1

        elif tag == "p" and "updated" in attributes.get("class", "").split():
            self._in_updated = True
            self._updated_parts = []

        card_id = attributes.get("data-agent-id", "").strip()
        if card_id:
            section = self._current_section()
            self.cards.setdefault(section, []).append(card_id)

        if tag == "a" and self.switch is None:
            href = attributes.get("href", "").strip()
            if href in LANG_ROOTS:
                self.switch = href

    def handle_endtag(self, tag: str) -> None:
        if tag == "section":
            if self._section_stack:
                self._section_stack.pop()
        elif tag == "p" and self._in_updated:
            self._in_updated = False
            self.updated = _parse_updated(" ".join(self._updated_parts))

    def handle_data(self, data: str) -> None:
        if self._in_updated:
            self._updated_parts.append(data)


def parse_page(path: str | Path) -> dict:
    """Разбирает страницу и возвращает структурные признаки."""
    parser = _PageParser()
    parser.feed(Path(path).read_text(encoding="utf-8"))
    parser.close()
    return {
        "lang": parser.lang,
        "sections": parser.sections,
        "cards": parser.cards,
        "articles": parser.articles,
        "h2": parser.h2_count,
        "updated": parser.updated,
        "hreflang": parser.hreflang,
        "canonical": parser.canonical,
        "switch": parser.switch,
    }


def _show(value: object) -> str:
    if value is None or value == "":
        return "нет"
    return str(value)


def _iso_date(value: tuple[int, int, int] | None) -> str:
    if value is None:
        return "нет"
    return f"{value[0]:04d}-{value[1]:02d}-{value[2]:02d}"


def compare(ru: dict, en: dict) -> list[str]:
    """Сравнивает две разобранные страницы; возвращает список расхождений."""
    problems: list[str] = []

    for name, page in (("ru", ru), ("en", en)):
        expected_lang = name
        actual_lang = page.get("lang")
        if actual_lang != expected_lang:
            problems.append(
                f"lang: в {name} ожидалось {expected_lang}, получено {_show(actual_lang)}"
            )

    ru_sections = list(ru.get("sections", []))
    en_sections = list(en.get("sections", []))
    ru_section_set = set(ru_sections)
    en_section_set = set(en_sections)

    for section in ru_sections:
        if section not in en_section_set:
            problems.append(f"секции: нет en#{section}")
    for section in en_sections:
        if section not in ru_section_set:
            problems.append(f"секции: нет ru#{section}")

    ru_common = [section for section in ru_sections if section in en_section_set]
    en_common = [section for section in en_sections if section in ru_section_set]
    for position, (ru_id, en_id) in enumerate(zip(ru_common, en_common), 1):
        if ru_id != en_id:
            problems.append(
                f"секции: порядок: на месте {position} в ru {ru_id}, в en {en_id}"
            )
            break

    ru_cards = ru.get("cards", {})
    en_cards = en.get("cards", {})

    for section, ids in ru_cards.items():
        if section not in en_cards:
            continue
        en_ids = en_cards[section]
        for card_id in ids:
            if card_id not in en_ids:
                problems.append(f"карточки: нет en#{card_id}")

    for section, ids in en_cards.items():
        if section not in ru_cards:
            continue
        ru_ids = ru_cards[section]
        for card_id in ids:
            if card_id not in ru_ids:
                problems.append(f"карточки: нет ru#{card_id}")

    for section, ru_ids in ru_cards.items():
        if section not in en_cards:
            continue
        en_ids = en_cards[section]
        ru_order = [card_id for card_id in ru_ids if card_id in en_ids]
        en_order = [card_id for card_id in en_ids if card_id in ru_ids]
        if ru_order != en_order:
            problems.append(
                f"карточки: порядок в {section or 'без секции'} отличается"
            )

    ru_total = sum(len(ids) for ids in ru_cards.values())
    en_total = sum(len(ids) for ids in en_cards.values())
    if ru_total != en_total:
        problems.append(f"карточки: в ru {ru_total}, в en {en_total}")

    ru_articles = ru.get("articles", {})
    en_articles = en.get("articles", {})
    article_sections = list(ru_articles) + [
        section for section in en_articles if section not in ru_articles
    ]
    for section in article_sections:
        ru_count = ru_articles.get(section, 0)
        en_count = en_articles.get(section, 0)
        if ru_count != en_count:
            label = section or "без секции"
            problems.append(f"article: в ru#{label} {ru_count}, в en {en_count}")

    ru_h2 = ru.get("h2")
    en_h2 = en.get("h2")
    if ru_h2 != en_h2:
        problems.append(f"h2: в ru {_show(ru_h2)}, в en {_show(en_h2)}")

    ru_updated = ru.get("updated")
    en_updated = en.get("updated")
    if ru_updated is None and en_updated is None:
        problems.append("updated: нет ни в ru, ни в en")
    elif ru_updated != en_updated:
        problems.append(
            f"updated: ru {_iso_date(ru_updated)}, en {_iso_date(en_updated)}"
        )

    # Тройка hreflang обязательна на обеих страницах; до Task 3 русская
    # страница честно красная. Одинаковые строки для двух страниц не дублируем.
    for code, expected in HREFLANG_EXPECTED.items():
        for page_hreflang in (ru.get("hreflang", {}), en.get("hreflang", {})):
            actual = page_hreflang.get(code)
            if actual != expected:
                message = (
                    f"hreflang: ожидалось {code}={expected}, получено {_show(actual)}"
                )
                if message not in problems:
                    problems.append(message)

    for name, expected in CANONICAL_EXPECTED.items():
        page = ru if name == "ru" else en
        if page.get("canonical") != expected:
            problems.append(f"canonical: ожидалось {expected}")

    ru_switch = ru.get("switch")
    en_switch = en.get("switch")
    if ru_switch != SWITCH_EXPECTED["ru"] or en_switch != SWITCH_EXPECTED["en"]:
        problems.append(
            f"switch: в ru {_show(ru_switch)}, в en {_show(en_switch)}"
        )

    return problems


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(
        description="Сверить структуру русской и английской страниц."
    )
    parser.add_argument(
        "--ru", type=Path, default=DEFAULT_RU, help="русская страница (index.html)"
    )
    parser.add_argument(
        "--en",
        type=Path,
        default=DEFAULT_EN,
        help="английская страница (en/index.html)",
    )
    args = parser.parse_args(argv)

    for path in (args.ru, args.en):
        if not path.is_file():
            print(f"{path} не найден")
            return 1

    try:
        ru = parse_page(args.ru)
        en = parse_page(args.en)
    except (OSError, UnicodeError) as error:
        print(f"не удалось прочитать страницу: {error}")
        return 1

    problems = compare(ru, en)
    if problems:
        for problem in problems:
            print(problem)
        return 1

    print("структура страниц совпадает")
    return 0


if __name__ == "__main__":
    sys.exit(main())
