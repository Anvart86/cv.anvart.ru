# Генератор cv-tukhvatullin.pdf из текстов index.html (зеркалить правки вручную).
# Запуск: python3 tools/gen_pdf.py   (нужен playwright + chromium)
import asyncio, base64, pathlib
from playwright.async_api import async_playwright

CV = pathlib.Path(__file__).resolve().parent.parent  # корень репозитория
def b64(p, mime): return f"data:{mime};base64," + base64.b64encode(p.read_bytes()).decode()
cyr = b64(CV/'fonts/inter-cyrillic.woff2','font/woff2')
lat = b64(CV/'fonts/inter-latin.woff2','font/woff2')
photo = b64(CV/'photo.png','image/png')

HTML = f"""<!DOCTYPE html><html lang="ru"><head><meta charset="utf-8"><style>
@font-face{{font-family:'Inter';font-weight:400 800;font-display:block;src:url({cyr}) format('woff2');
  unicode-range:U+0301,U+0400-045F,U+0490-0491,U+04B0-04B1,U+2116;}}
@font-face{{font-family:'Inter';font-weight:400 800;font-display:block;src:url({lat}) format('woff2');
  unicode-range:U+0000-00FF,U+2000-206F,U+20AC,U+2122,U+2212;}}
*{{margin:0;padding:0;box-sizing:border-box;}}
body{{font-family:'Inter',sans-serif;color:#1f2937;font-size:10.2pt;line-height:1.5;}}
.page{{padding:0;}}
header{{display:flex;gap:22px;align-items:center;border-bottom:2px solid #111827;padding-bottom:12px;margin-bottom:12px;}}
.photo{{width:96px;height:96px;border-radius:50%;object-fit:cover;flex:none;}}
h1{{font-size:23pt;font-weight:800;letter-spacing:-0.02em;color:#030712;}}
.role{{font-size:12pt;color:#374151;margin-top:2px;font-weight:600;}}
.tagline{{font-size:9.6pt;color:#4b5563;margin-top:3px;line-height:1.4;}}
.contacts{{font-size:8.8pt;color:#4b5563;margin-top:8px;line-height:1.7;}}
.contacts a{{color:#4b5563;text-decoration:none;}}
.contacts span{{white-space:nowrap;}}
.sep{{color:#d1d5db;margin:0 7px;}}
.summary{{font-size:10.2pt;color:#374151;margin-bottom:16px;}}
h2{{break-after:avoid;font-size:10.5pt;font-weight:800;text-transform:uppercase;letter-spacing:0.06em;color:#111827;
  border-bottom:1px solid #e5e7eb;padding-bottom:3px;margin:10px 0 7px;}}
.item{{margin-bottom:10px;}}
.ihead{{display:flex;justify-content:space-between;align-items:baseline;gap:12px;}}
.co{{font-weight:700;color:#111827;font-size:10.6pt;}}
.per{{font-size:8.8pt;color:#6b7280;white-space:nowrap;flex:none;}}
.pos{{font-size:9.8pt;color:#374151;font-style:italic;margin:1px 0 3px;}}
.desc{{font-size:9.6pt;color:#374151;}}
.eff{{background:#fef3c7;padding:1px 6px;border-radius:4px;font-weight:600;color:#111827;white-space:nowrap;}}
.tags{{display:flex;flex-wrap:wrap;gap:5px;margin-top:7px;}}
.tag{{font-size:8.6pt;background:#f3f4f6;color:#374151;padding:2px 8px;border-radius:5px;}}
.two{{display:flex;gap:26px;}} .two>div{{flex:1;}}
.row{{display:flex;justify-content:space-between;font-size:9.6pt;padding:2px 0;}}
.muted{{color:#6b7280;}}
.pub{{font-size:9.4pt;color:#374151;margin:3px 0;}}
.projects-heading{{break-before:page;margin-top:0;}}
.project{{margin-bottom:6px;}}
a{{color:#111827;}}
@page{{size:A4;margin:9mm 11mm;}}
</style></head><body><div class="page">

<header>
  <img class="photo" src="{photo}">
  <div>
    <h1>Анвар Тухватуллин</h1>
    <div class="role">Руководитель по цифровизации строительства на стороне заказчика</div>
    <div class="tagline">Помогаю девелоперу считать себестоимость из BIM и автоматизировать работу ПТО и сметчиков.</div>
    <div class="contacts">
      <span>Челябинск, Россия · Готов обсудить переезд под конкретное предложение</span><br>
      <a href="tel:+79193453294">+7 919 345-32-94</a><span class="sep">·</span>
      <a href="mailto:tuhvatullin@mail.ru">tuhvatullin@mail.ru</a><span class="sep">·</span>
      <a href="https://cv.anvart.ru/">cv.anvart.ru</a><span class="sep">·</span>
      <a href="https://t.me/Anvart86">Telegram @Anvart86</a>
    </div>
  </div>
</header>

<div class="summary">Руковожу командой из трёх человек в «Голос.Девелопмент». Вместе с командой вывел в эксплуатацию «Меркурий». Ведомость объёмов работ из BIM готовим за неделю вместо месяца. Рассчитали 13 проектов общей площадью 464 966 м². Годовой отчёт отдела за 2024–2025 годы оценивает совокупный эффект нескольких внедрений примерно в 40 млн ₽ в год.</div>

<h2>Опыт работы</h2>

<div class="item">
  <div class="ihead"><span class="co">Голос.Девелопмент — Руководитель отдела технологий информационного моделирования</span><span class="per">Сен 2024 — н.в.</span></div>
  <div class="desc">Запустил расчёт стоимости на ранних этапах из BIM-моделей. Со второго полугодия 2024 года себестоимость новых объектов считают по модели. Внедрил требования заказчика к данным (EIR) и среду общих данных Signal Docs. По внутренним опросам около 80% инженеров и ИТР используют модели в работе. Первое место в конкурсе «Голос.Идея» в IV квартале 2025 года за инициативу по снижению металлоёмкости монолитных домов. Для сметчиков и ПТО внедряю инструменты проверки калькуляций и уведомлений об изменениях в документации.</div>
</div>

<div class="item">
  <div class="ihead"><span class="co">Голос.Девелопмент — BIM-менеджер</span><span class="per">Фев 2023 — Сен 2024</span></div>
  <div class="desc">Реанимировал и вывел в боевую эксплуатацию «Меркурий» — QTO-приложение, которое считает объёмы работ прямо из BIM-модели. Внедрил расчёт себестоимости на основных этапах проекта: с 2024 года компания считает себестоимость по BIM. Разработал корпоративный укрупнённый классификатор строительных работ в 1С УСО — единый язык для сметы и ERP.</div>
</div>

<div class="item">
  <div class="ihead"><span class="co">Голос.Девелопмент — Инженер ПТО 1-й категории</span><span class="per">Янв 2016 — Фев 2023</span></div>
  <div class="desc">Составлял объектные калькуляции и заявки по чертежам, рассчитывал себестоимость строительства. Проверял закрытие объёмов и расценки работ (КС-2), формы М-29. Выдавал рабочую документацию и вёл её входной контроль, разрабатывал нормы расхода материалов. Участвовал во внедрении ERP и переводе документооборота в цифру.</div>
</div>

<div class="item">
  <div class="ihead"><span class="co">Доступное жильё — Начальник участка</span><span class="per">Июн 2013 — Янв 2016</span></div>
  <div class="desc">Руководил участком 12 000 м² жилья: 120 человек, 3 башенных крана. Освоил новую для Челябинска серию домов из сборно-монолитного каркаса.</div>
</div>

<div class="item">
  <div class="ihead"><span class="co">Атомстройкомплекс — Заместитель начальника ПТО</span><span class="per">Июл 2012 — Июн 2013</span></div>
  <div class="desc">Техническое сопровождение строительства, контроль себестоимости, технико-экономическое сравнение материалов. Внедрил механические муфты вместо ванной сварки — ускорил и удешевил соединение арматуры.</div>
</div>

<div class="item">
  <div class="ihead"><span class="co">Трест Строймонолит / БЕТОТЕК / Ферт — Инженер ПТО / Производитель работ</span><span class="per">2009 — 2012</span></div>
  <div class="desc">Строительство цементного завода и производство ЖБИ. Автоматизировал списание материалов (форма М-29) в 1С.</div>
</div>

<h2 class="projects-heading">Ключевые проекты</h2>
<div class="desc project"><b>«Меркурий» · в эксплуатации.</b> Разработал классификатор работ в 1С УСО. Система собирает объёмы из BIM-модели, специалист проверяет ведомость. На проверенной выборке расхождение с фактом укладывалось в 5%. По отчёту отдела автоматизация расчётов сэкономила 8 259 человеко-часов. Объём тендеров по моделям превысил 1 млрд ₽.</div>
<div class="desc project"><b>Аудит смет перед выгрузкой в 1С.</b> Сервис на Python / FastAPI встроен в «Меркурий». Проверяет дубли и отклонения в калькуляциях. Языковая модель помогает сопоставлять материалы со справочником.</div>
<div class="desc project"><b>Общая среда данных и цифровая ИД.</b> Два объекта, 204 участника строительства. Рабочая документация доступна на площадке за минуту вместо 15 дней. Годовой эффект СОД оценён примерно в 10 млн ₽ и входит в общий эффект отдела. Боты в MAX и Telegram рассылают участникам изменения по их объектам.</div>
<div class="desc project"><b>Revit-ферма · пилот.</b> Ночная подготовка моделей на нескольких версиях Revit. Плагин AgentTIM (C# / Revit API) используется для подготовки моделей и сверки объёмов до и после обработки. По результатам формируется сводка.</div>
<div class="desc project"><b>Разработка внутренних инструментов.</b> С помощью ИИ-агентов разрабатываю модули «Меркурия» для валидации моделей и сравнения секций (React / .NET) и бота для запросов руководителя по объёмам и площадям объектов.</div>

<h2>Преподавание</h2>
<div class="item">
  <div class="ihead"><span class="co">ЮУрГУ — Цифровая кафедра · Приглашённый преподаватель</span><span class="per">2025 / 2026</span></div>
  <div class="desc">Веду модуль «Количественный анализ BIM-моделей». На практических занятиях студенты извлекают объёмы из моделей и привязывают работы к расценкам.</div>
</div>

<h2>Публикации и медиа</h2>
<div class="pub"><a href="https://cifrastroy.ru/cases/bim-na-strojke-pro-vygodu-a-ne-modu-opyt-golos-development">Интервью о расчёте стоимости и закупках по модели · ЦифраСтрой</a></div>
<div class="pub"><a href="https://t.me/digitaltransformchel/252">Выступление на сессии «Грабли цифровизации» · Цифровая трансформация Челябинска</a></div>
<div class="pub"><a href="https://cv.anvart.ru/automation.html">Обсудить проект автоматизации смет и ПТО</a></div>

<h2>Навыки</h2>
<div class="tags">
  <span class="tag">BIM / ТИМ</span><span class="tag">Autodesk Revit</span><span class="tag">5D BIM / QTO</span>
  <span class="tag">EXON</span><span class="tag">ЦУС</span><span class="tag">Signal Docs</span><span class="tag">Autodesk CC</span>
  <span class="tag">1С УСО / ERP</span><span class="tag">MS Excel</span><span class="tag">LLM / AI-агенты</span>
  <span class="tag">Агентная разработка (agentic engineering)</span><span class="tag">C# / Revit API</span><span class="tag">Python</span><span class="tag">MCP-серверы</span><span class="tag">N8N</span><span class="tag">Боты MAX / Telegram</span><span class="tag">EIR разработка</span>
  <span class="tag">Управление командой</span><span class="tag">Сметное дело</span>
</div>

<div class="two" style="margin-top:14px;">
  <div>
    <h2 style="margin-top:0;">Образование</h2>
    <div class="row"><span>Южно-Уральский гос. университет<br><span class="muted">Архитектурно-строительный, ПГС — Специалист</span></span><span class="per">2009</span></div>
    <h2>Языки</h2>
    <div class="row"><span>Русский</span><span class="muted">Родной</span></div>
    <div class="row"><span>Английский</span><span class="muted">B1 — Средний</span></div>
  </div>
  <div>
    <h2 style="margin-top:0;">Сертификаты</h2>
    <div class="row"><span><a href="https://pssbim.ru/pbs-bim-manager-certificate/">BIM Manager «Design» — ПБС/PBC, Международная система сертификации BIM-менеджеров (ООО «ПСС»), сертификат PBC.BM.24.12</a> <span class="muted">· проверка: pssbim.ru</span></span><span class="per">2024</span></div>
    <div class="row"><span>Курс «BIM-менеджер» — ПСС, одобрен Университетом Минстроя России: Revit, Navisworks, BIM 360, Solibri, Vitro-CAD, NanoCAD, Renga</span><span class="per">2024</span></div>
    <div class="row"><span>Эффективный руководитель — Н.В. Гаврилова</span><span class="per">2023</span></div>
    <div class="row"><span>English Intermediate — The English Club</span><span class="per">2022</span></div>
  </div>
</div>

<h2>Личное</h2>
<div class="desc">В 2026 году пробежал первый марафон за 3:57. Программу подготовки корректировал с помощью собственного ИИ-тренера.</div>

</div></body></html>"""

async def main():
    async with async_playwright() as p:
        b = await p.chromium.launch()
        pg = await b.new_page()
        await pg.set_content(HTML, wait_until='networkidle')
        await pg.evaluate('document.fonts.ready')
        await pg.pdf(path=str(CV/'cv-tukhvatullin.pdf'), format='A4', print_background=True,
                     margin={'top':'0','bottom':'0','left':'0','right':'0'})
        await b.close()
        print('cv-tukhvatullin.pdf сгенерирован')

if __name__ == '__main__':
    asyncio.run(main())
