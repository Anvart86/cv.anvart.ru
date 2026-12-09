#!/usr/bin/env bash
# tools/deploy.sh — выкатка сайта-визитки на VPS 79.182.21.92.
#
# Режимы:
#   --check                  проверить структуру страниц и состав релизов
#   --dry-run                напечатать план выкатки, ничего не выполнять
#   --deploy [--yes]         выкатить; без --yes — только напечатать план
#   --rollback [<версия>] [--yes]
#                            откатить к бэкапам версии <версия>;
#                            без версии — последняя пара бэкапов на сервере
#
# Схема сервера (проверена 2026-12-08):
#   /opt/cv-site/docker-compose.yml       сервисы cv-site, cv-site-en, cv-agent
#   /opt/cv-site/releases/<версия>/site       русский релиз (образ cv-site:<версия>)
#   /opt/cv-site/releases/<версия>-en/site    английский релиз (образ cv-site-en:<версия>)
#   /opt/cv-site/agent/server.py          исходник агента
#   /opt/cv-site/agent.env                SITE_URL и SITE_URL_EN
#   /opt/cv-site/agent-image.bak-<версия> тег снимка агента до выкатки
#                                         (cv-agent:pre-<версия>), а не image ID:
#                                         образ работающего контейнера мог быть
#                                         вычищен из store. Снимок собирается из
#                                         agent/server.py.bak-<версия> и
#                                         agent/Dockerfile, без runtime-секретов
#   /opt/cv-site/agent/server.py.bak-<версия>, agent.env.bak-<версия>
#                                         исходники агента до выкатки
#   /opt/cv-site/.deploy.lock             блокировка параллельных выкаток (owner, started);
#                                         существующий лок не снимается автоматически
#   /opt/mercurius/Caddyfile              конфиг контейнера mercurius-caddy
#
# Правка compose и Caddy валит все сайты на сервере, поэтому: резервные копии,
# `docker compose config`, `caddy validate` и только затем `caddy reload`
# (reload, не restart: на этом Caddy висят n8n, anvart.ru и релеи).
#
# Откат сначала проверяет пару бэкапов локально (tools/rollback_guard.py) и
# только потом пишет на сервер. Порядок отката: сайты и маршруты из бэкапа,
# затем агент — его health может требовать английский корпус, а тот берётся с
# cv-site-en. Шаг агента soft: его сбой не отменяет возврат сайтов, а даёт
# частичный статус и итоговый код 1 (agent-restore.status).
#
# Ни одна команда этого скрипта не выполняется без `--yes`.

set -euo pipefail
# -E нужен, чтобы ERR-ловушка срабатывала и внутри функций (main, execute_plan):
# без него on_error остаётся мёртвым кодом.
set -E

REPO_ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
cd "$REPO_ROOT"

SERVER="root@79.182.21.92"
SSH_KEY="${SSH_KEY:-$HOME/.ssh/megahost_ed25519}"
SSH_OPTS=(-i "$SSH_KEY" -o BatchMode=yes -o ConnectTimeout=15)
# Путь ключа уходит в строку, которую разбирает rsync: %q экранирует метасимволы.
# Пробел %q не спасает — rsync разбирает -e по-своему и режет путь. Такой ключ
# отклоняется на старте (validate_ssh_key), до любых обращений к серверу.
RSYNC_RSH="ssh -i $(printf '%q' "$SSH_KEY") -o BatchMode=yes -o ConnectTimeout=15"

REMOTE_CV="/opt/cv-site"
REMOTE_CADDY="/opt/mercurius"
CADDY_CONTAINER="mercurius-caddy"
PLACEHOLDER_VERSION="<версия>"

MODE=""
ASSUME_YES=0
ROLLBACK_VERSION=""
ROLLBACK_VERSION_ARG=""
VERSION=""
WORK=""
RU_STAGE=""
EN_STAGE=""
CLEANUP_WORK=""
COMPOSE_PATCHED=0
COMPOSE_PATCH_INDEX=-1
CADDY_PATCHED=0
CADDY_PATCH_INDEX=-1
AGENT_TOUCHED=0
AGENT_TOUCH_INDEX=-1
LOCK_TAKEN=0
LOCK_INDEX=-1
AGENT_RESTORE_INDEX=-1
AGENT_RESTORE_CODE=0
RUN_ID=""
CURRENT_STEP=""

# --- Состав релизов -------------------------------------------------------
# Русский релиз: всё, что нужно странице, и ничего лишнего.
# photo-original.png и token.json не входят никогда (секрет и исходник фото).
RU_FILES=(
    index.html
    automation.html
    site-metrics.js
    robots.txt
    sitemap.xml
    nginx.conf
    Dockerfile
    photo.png
    photo.webp
    apple-touch-icon.png
    cv-tukhvatullin.pdf
)
RU_GLOBS=( 'favicon*' 'og-image*.png' )
# og-image-en.png — карточка английской версии, едет только в EN-релиз.
RU_EXCLUDE=( 'og-image-en.png' )
RU_DIRS=( fonts )

# Английский релиз: en/index.html, en/robots.txt, en/sitemap.xml ложатся в корень.
EN_SOURCES=( en/index.html en/robots.txt en/sitemap.xml )
EN_FILES=(
    photo.png
    photo.webp
    apple-touch-icon.png
    og-image-en.png
    site-metrics.js
    cv-tukhvatullin-en.pdf
    nginx.conf
    Dockerfile
)
EN_GLOBS=( 'favicon*' )
EN_DIRS=( fonts )

# --- Общие помощники ------------------------------------------------------

die() {
    printf 'Ошибка: %s\n' "$*" >&2
    exit 1
}

# Версия бэкапа = имя файла без инъекций: YYYYMMDD-HHMM или YYYYMMDD-HHMM-суффикс.
valid_version() {
    [[ $1 =~ ^[0-9]{8}-[0-9]{4}(-[a-z0-9]+)?$ ]]
}

# Путь staging попадает в строки rsync и в имена файлов на сервере. Пробелы,
# кавычки, $ и обратные кавычки там пришлось бы экранировать в каждом месте,
# поэтому такой TMPDIR запрещён с внятной ошибкой, а не «непонятным» сбоем rsync.
validate_work_path() {
    local path="$1"
    case "$path" in
        *[[:space:]]*)
            die "путь staging содержит пробел или перевод строки: '$path' — задайте TMPDIR без пробелов"
            ;;
        *'$'* | *'`'* | *'"'* | *'\'* | *"'"*)
            die "путь staging содержит недопустимый спецсимвол: '$path' — задайте TMPDIR без спецсимволов"
            ;;
    esac
}

# rsync разбирает -e как строку и не понимает %q: ключ '/…/my key' превращается
# в два слова, и падает уже удалённая копия. Такой ключ отклоняется до шагов.
validate_ssh_key() {
    case "$SSH_KEY" in
        *[[:space:]]*)
            die "путь ключа SSH содержит пробел, табуляцию или перевод строки: '$SSH_KEY' — rsync не поддерживает такие пути; переложите ключ в путь без пробелов и задайте SSH_KEY"
            ;;
    esac
    [[ -n $SSH_KEY ]] || die "пустой путь ключа SSH"
}

usage() {
    cat <<'USAGE'
Выкатка cv-site (cv.anvart.ru и anwar.kz) на VPS 79.182.21.92.

Режимы:
  --check                    проверить структуру страниц и состав релизов
  --dry-run                  напечатать план выкатки, ничего не выполнять
  --deploy [--yes]           выкатить; без --yes — только напечатать план
  --rollback [<версия>] [--yes]
                             откатить к бэкапам версии <версия>;
                             без версии — последняя пара бэкапов на сервере

Без --yes скрипт печатает план и выходит с кодом 0, ничего не меняя.
USAGE
}

# Совпадения по шаблону, по одному на строку (пусто — если совпадений нет).
glob_matches() {
    local pattern="$1" path
    while IFS= read -r path; do
        if [[ -n $path ]]; then
            printf '%s\n' "$path"
        fi
    done < <(compgen -G "$pattern" || true)
}

join_words() {
    local out="" item
    for item in "$@"; do
        if [[ -n $out ]]; then
            out+=" "
        fi
        out+="$item"
    done
    printf '%s' "$out"
}

# Совпадения по шаблону без имён из RU_EXCLUDE.
ru_glob_files() {
    local pattern="$1" path excluded skip
    while IFS= read -r path; do
        if [[ -z $path ]]; then
            continue
        fi
        skip=0
        for excluded in "${RU_EXCLUDE[@]}"; do
            if [[ $path == "$excluded" ]]; then
                skip=1
                break
            fi
        done
        if [[ $skip -eq 0 ]]; then
            printf '%s\n' "$path"
        fi
    done < <(glob_matches "$pattern")
}

# --- Проверка структуры ---------------------------------------------------

PROBLEMS=()

problem() { PROBLEMS+=("$*"); }
check_file() { [[ -f "$1" ]] || problem "нет файла: $1"; }
check_dir() { [[ -d "$1" ]] || problem "нет каталога: $1"; }
check_glob() { [[ -n "$(glob_matches "$1")" ]] || problem "нет файлов по шаблону: $1"; }

run_check() {
    PROBLEMS=()

    command -v python3 >/dev/null 2>&1 || problem "нет python3"
    command -v rsync >/dev/null 2>&1 || problem "нет rsync"
    command -v ssh >/dev/null 2>&1 || problem "нет ssh"
    [[ -f $SSH_KEY ]] || problem "нет ключа: $SSH_KEY"
    [[ -f tools/check_i18n.py ]] || problem "нет tools/check_i18n.py"

    local f
    for f in "${RU_FILES[@]}" "${EN_FILES[@]}" "${EN_SOURCES[@]}" \
             tools/rollback_guard.py tools/test_rollback_guard.py; do
        check_file "$f"
    done
    for f in "${RU_GLOBS[@]}" "${EN_GLOBS[@]}"; do
        check_glob "$f"
    done
    for f in "${RU_DIRS[@]}" "${EN_DIRS[@]}"; do
        check_dir "$f"
    done

    if [[ ${#PROBLEMS[@]} -eq 0 ]]; then
        python3 tools/check_i18n.py || problem "check_i18n.py нашёл расхождения"
        python3 -m py_compile agent/server.py || problem "agent/server.py не компилируется"
        if ! (cd agent && python3 -m unittest test_server.py >/dev/null 2>&1); then
            problem "тесты агента не проходят: cd agent && python3 -m unittest test_server.py -v"
        fi
        if ! python3 tools/test_rollback_guard.py >/dev/null 2>&1; then
            problem "тесты rollback_guard не проходят: python3 tools/test_rollback_guard.py -v"
        fi
    fi

    if [[ ${#PROBLEMS[@]} -gt 0 ]]; then
        printf 'Проверка не пройдена:\n' >&2
        printf '  - %s\n' "${PROBLEMS[@]}" >&2
        return 1
    fi

    printf 'Проверка пройдена: структура страниц и состав обоих релизов на месте.\n'
    return 0
}

# --- Локальная сборка релизов --------------------------------------------

prepare_releases() {
    validate_work_path "$WORK"
    case "$WORK" in
        */cv-site-deploy-*) ;;
        *) die "неожиданный путь staging: $WORK" ;;
    esac
    rm -rf "$WORK"
    mkdir -p "$RU_STAGE" "$EN_STAGE"

    local f p
    for f in "${RU_FILES[@]}"; do
        cp -p "$f" "$RU_STAGE/"
    done
    for p in "${RU_GLOBS[@]}"; do
        while IFS= read -r f; do
            cp -p "$f" "$RU_STAGE/"
        done < <(ru_glob_files "$p")
    done
    for p in "${RU_DIRS[@]}"; do
        cp -a "$p" "$RU_STAGE/"
    done

    cp -p en/index.html "$EN_STAGE/index.html"
    cp -p en/robots.txt "$EN_STAGE/robots.txt"
    cp -p en/sitemap.xml "$EN_STAGE/sitemap.xml"
    for f in "${EN_FILES[@]}"; do
        cp -p "$f" "$EN_STAGE/"
    done
    for p in "${EN_GLOBS[@]}"; do
        while IFS= read -r f; do
            cp -p "$f" "$EN_STAGE/"
        done < <(glob_matches "$p")
    done
    for p in "${EN_DIRS[@]}"; do
        cp -a "$p" "$EN_STAGE/"
    done

    for f in "$RU_STAGE/token.json" "$EN_STAGE/token.json" \
             "$RU_STAGE/photo-original.png" "$EN_STAGE/photo-original.png"; do
        if [[ -e $f ]]; then
            die "в релиз попал запрещённый файл: $f"
        fi
    done

    CLEANUP_WORK="$WORK"
    trap cleanup_work EXIT
    printf 'Релизы собраны: %s, %s\n' "$RU_STAGE" "$EN_STAGE"
}

cleanup_work() {
    if [[ -n $CLEANUP_WORK && -d $CLEANUP_WORK ]]; then
        rm -rf "$CLEANUP_WORK"
    fi
}

# --- Блокировка параллельных выкаток --------------------------------------
# mkdir атомарен: две выкатки одновременно не пройдут. Существующий лок не
# снимается автоматически ни по возрасту, ни по «пустому» started: между mkdir
# и записью owner второй процесс видел бы недописанный лок и удалял его —
# ровно та гонка, из-за которой лок исчезал у первого. Разбирает лок человек.
remote_lock_script() {
    local mode="$1" version="$2" run_id="$3" script
    script=$(cat <<'REMOTE'
set -euo pipefail
cd /opt/cv-site
lock=".deploy.lock"
owner="__MODE__ __VERSION__ __RUN_ID__"
if mkdir "$lock" 2>/dev/null; then
    printf '%s\n' "$owner" > "$lock/owner"
    printf '%s\n' "$(date +%s)" > "$lock/started"
    echo "блокировка взята: $lock ($owner)"
    exit 0
fi
current_owner=$(cat "$lock/owner" 2>/dev/null || echo "")
if [ -n "$current_owner" ]; then
    echo "уже идёт выкатка: $lock занят ($current_owner)" >&2
else
    echo "уже идёт выкатка: $lock занят (метаданные ещё не записаны другим процессом)" >&2
fi
echo "второй процесс не трогает чужой лок; если это ошибка, снимите вручную:" >&2
echo "  rm -rf /opt/cv-site/.deploy.lock" >&2
exit 1
REMOTE
)
    script="${script//__MODE__/$mode}"
    script="${script//__VERSION__/$version}"
    printf '%s\n' "${script//__RUN_ID__/$run_id}"
}

remote_unlock_script() {
    local mode="$1" version="$2" run_id="$3" script
    script=$(cat <<'REMOTE'
set -euo pipefail
cd /opt/cv-site
lock=".deploy.lock"
owner="__MODE__ __VERSION__ __RUN_ID__"
if [ ! -d "$lock" ]; then
    echo "блокировки $lock нет — снимать нечего"
    exit 0
fi
current_owner=$(cat "$lock/owner" 2>/dev/null || echo "")
if [ "$current_owner" != "$owner" ]; then
    echo "предупреждение: $lock принадлежит '$current_owner', а не '$owner' — не снимаю" >&2
    exit 0
fi
rm -rf "$lock"
echo "блокировка снята: $lock"
REMOTE
)
    script="${script//__MODE__/$mode}"
    script="${script//__VERSION__/$version}"
    printf '%s\n' "${script//__RUN_ID__/$run_id}"
}

# --- Удалённые шаги -------------------------------------------------------
# Каждый шаг — самостоятельный bash-скрипт: он уходит на сервер через
# `ssh root@… bash -s`, поэтому ни одна команда не выполняется без --yes.
# __VERSION__ подставляется локально, внутри скриптов таких меток нет.

remote_backup_script() {
    local script
    script=$(cat <<'REMOTE'
set -euo pipefail
cd /opt/cv-site
version="__VERSION__"
for backup in "docker-compose.yml.bak-$version" "/opt/mercurius/Caddyfile.bak-$version"; do
    if [ -e "$backup" ]; then
        echo "бэкап $backup уже существует — подождите минуту и повторите" >&2
        exit 1
    fi
done
for source in agent/server.py agent.env; do
    if [ -f "$source" ] && [ -e "$source.bak-$version" ]; then
        echo "бэкап $source.bak-$version уже существует — подождите минуту и повторите" >&2
        exit 1
    fi
done
cp -p docker-compose.yml "docker-compose.yml.bak-$version"
cp -p /opt/mercurius/Caddyfile "/opt/mercurius/Caddyfile.bak-$version"
echo "бэкапы: docker-compose.yml.bak-$version, /opt/mercurius/Caddyfile.bak-$version"
for source in agent/server.py agent.env; do
    if [ -f "$source" ]; then
        cp -p "$source" "$source.bak-$version"
        echo "бэкап агента: $source.bak-$version"
    else
        echo "файла $source нет — бэкап не нужен"
    fi
done
mkdir -p "releases/$version/site" "releases/$version-en/site"
REMOTE
)
    printf '%s\n' "${script//__VERSION__/$VERSION}"
}

remote_compose_patch_script() {
    local script
    script=$(cat <<'REMOTE'
set -euo pipefail
cd /opt/cv-site
python3 - "__VERSION__" <<'PY'
import os
import pathlib
import re
import sys

version = sys.argv[1]
path = pathlib.Path("docker-compose.yml")
original = path.read_text(encoding="utf-8")

text, tag_count = re.subn(
    r"(?m)^(\s*image:\s*cv-site:)\S+", r"\g<1>" + version, original, count=1
)
text, context_count = re.subn(
    r"(?m)^(\s*context:\s*\./releases/)[^/\s]+(/site)",
    r"\g<1>" + version + r"\g<2>",
    text,
    count=1,
)
if tag_count != 1 or context_count != 1:
    raise SystemExit("не найдены image и build.context сервиса cv-site")

block = (
    "  cv-site-en:\n"
    "    build:\n"
    f"      context: ./releases/{version}-en/site\n"
    "      dockerfile: Dockerfile\n"
    f"    image: cv-site-en:{version}\n"
    "    container_name: cv-site-en\n"
    "    restart: always\n"
    "    volumes:\n"
    "      - ./token:/run/cv-token:ro\n"
    "    networks:\n"
    "      - mercurius_bridge-network\n"
)

lines = text.splitlines(keepends=True)
existing = next(
    (i for i, line in enumerate(lines) if line.rstrip("\n") == "  cv-site-en:"),
    None,
)
if existing is not None:
    end = existing + 1
    while end < len(lines) and not re.match(r"^(?:  \S|\S)", lines[end]):
        end += 1
    # Канонический вид — блок и ровно одна пустая строка перед следующим сервисом.
    # Диапазон уже включает хвостовые пустые строки, поэтому они схлопываются в одну.
    lines[existing:end] = [block, "\n"]
else:
    anchor = next(
        (i for i, line in enumerate(lines) if line.rstrip("\n") == "  cv-agent:"),
        None,
    )
    if anchor is None:
        raise SystemExit("в compose нет сервиса cv-agent — некуда вставить cv-site-en")
    lines[anchor:anchor] = [block, "\n"]

new_text = "".join(lines)
if new_text == original:
    print("docker-compose.yml уже соответствует версии")
    raise SystemExit(0)

tmp = path.with_name(path.name + ".tmp")
tmp.write_text(new_text, encoding="utf-8")
stat = path.stat()
os.chmod(tmp, stat.st_mode & 0o777)
os.chown(tmp, stat.st_uid, stat.st_gid)
tmp.replace(path)
print("docker-compose.yml обновлён: cv-site и cv-site-en")
PY
REMOTE
)
    printf '%s\n' "${script//__VERSION__/$VERSION}"
}

remote_compose_config_script() {
    local script
    script=$(cat <<'REMOTE'
set -euo pipefail
cd /opt/cv-site
if ! docker compose config --quiet; then
    cp -p "docker-compose.yml.bak-__VERSION__" docker-compose.yml
    echo "docker compose config не прошёл — docker-compose.yml возвращён из бэкапа" >&2
    exit 1
fi
echo "docker compose config: ok"
REMOTE
)
    printf '%s\n' "${script//__VERSION__/$VERSION}"
}

remote_build_sites_script() {
    cat <<'REMOTE'
set -euo pipefail
cd /opt/cv-site
docker compose build cv-site cv-site-en
REMOTE
}

remote_up_sites_script() {
    cat <<'REMOTE'
set -euo pipefail
cd /opt/cv-site
docker compose up -d cv-site cv-site-en
docker compose ps cv-site cv-site-en
# up -d возвращает 0 и для контейнера, который сразу упал: проверяем Running
# и фактический HTTP-ответ внутри контейнера, а не только код compose.
sleep 2
for name in cv-site cv-site-en; do
    running=$(docker inspect -f '{{.State.Running}}' "$name" 2>/dev/null || true)
    if [ "$running" != "true" ]; then
        echo "контейнер $name не запущен (Running=$running)" >&2
        docker logs --tail 30 "$name" >&2 2>/dev/null || true
        exit 1
    fi
    if ! docker exec "$name" wget -q -O /dev/null http://127.0.0.1/ 2>/dev/null; then
        echo "контейнер $name не отвечает по HTTP" >&2
        docker logs --tail 30 "$name" >&2 2>/dev/null || true
        exit 1
    fi
done
echo "cv-site и cv-site-en запущены и отвечают по HTTP"
REMOTE
}

remote_agent_env_script() {
    cat <<'REMOTE'
set -euo pipefail
cd /opt/cv-site
if grep -q '^SITE_URL_EN=' agent.env; then
    echo "SITE_URL_EN уже есть в agent.env"
else
    # Файл без завершающего перевода строки склеил бы новую переменную с последней.
    if [ -s agent.env ] && [ -n "$(tail -c 1 agent.env)" ]; then
        printf '\n' >> agent.env
    fi
    printf 'SITE_URL_EN=http://cv-site-en/\n' >> agent.env
    echo "SITE_URL_EN добавлен в agent.env"
fi
REMOTE
}

remote_agent_snapshot_script() {
    local script
    script=$(cat <<'REMOTE'
set -euo pipefail
cd /opt/cv-site
version="__VERSION__"
snapshot="agent-image.bak-$version"
tag="cv-agent:pre-$version"
source_backup="agent/server.py.bak-$version"
tmp="agent-snapshot-$version"
cleanup() { rm -rf "$tmp"; }
trap cleanup EXIT

# Ошибка Docker (daemon/сеть) — не то же самое, что отсутствие контейнера:
# «No such object» означает, что снимок не нужен, остальное — стоп до изменений.
if inspect_error=$(docker container inspect cv-agent 2>&1 >/dev/null); then
    :
else
    case "$inspect_error" in
        *"No such object"* | *"No such container"*)
            rm -f "$snapshot"
            echo "контейнера cv-agent нет — снимок агента не нужен"
            exit 0
            ;;
        *)
            echo "docker container inspect cv-agent не удался: $inspect_error" >&2
            echo "наличие контейнера не проверено — выкатка остановлена до изменений" >&2
            exit 1
            ;;
    esac
fi
# Контейнер есть, значит откатывать будет что: без исходника и env до выкатки
# снимок неполон, и это стоп до изменений, а не штатный пропуск.
for required in "$source_backup" "agent.env.bak-$version" agent/Dockerfile; do
    if [ ! -f "$required" ]; then
        echo "нет $required — снимок агента не собрать, выкатка остановлена до изменений" >&2
        exit 1
    fi
done
rm -f "$snapshot"
# Снимок собирается из исходника до выкатки, а не из работающего контейнера:
# docker commit запекал бы runtime-env (YANDEX_GPT_KEY, IP_SALT, …) в образ,
# а образ работающего контейнера мог быть вычищен из store (подтверждено на
# сервере: image inspect по .Image контейнера → NOT_FOUND).
rm -rf "$tmp"
mkdir -p "$tmp"
cp -p agent/Dockerfile "$tmp/Dockerfile"
cp -p "$source_backup" "$tmp/server.py"

if ! build_output=$(docker build -q -t "$tag" "$tmp" 2>&1); then
    echo "docker build $tag из $source_backup не удался: $build_output" >&2
    echo "снимок агента не создан — выкатка остановлена до изменений" >&2
    exit 1
fi
if ! image_id=$(docker image inspect -f '{{.Id}}' "$tag" 2>/dev/null); then
    echo "после docker build тег $tag не найден в store — выкатка остановлена до изменений" >&2
    exit 1
fi

# Runtime-секреты приходят из agent.env через compose; в образе их быть не должно.
# Ошибка чтения Config.Env — это «не проверено», а не «секретов нет».
if ! envs=$(docker image inspect -f '{{range .Config.Env}}{{println .}}{{end}}' "$tag" 2>/dev/null); then
    echo "docker image inspect $tag (Config.Env) не удался — секреты не проверены, выкатка остановлена до изменений" >&2
    exit 1
fi
if secrets=$(printf '%s\n' "$envs" | grep -E '^(YANDEX_GPT_KEY|YANDEX_FOLDER_ID|IP_SALT|TG_BOT_TOKEN|TG_CHAT_ID)=.'); then
    echo "в образе $tag оказались секреты окружения — снимок не годится:" >&2
    printf '%s\n' "$secrets" | sed 's/=.*/=<значение скрыто>/' >&2
    echo "выкатка остановлена до изменений" >&2
    exit 1
fi

printf '%s\n' "$tag" > "$snapshot"
echo "снимок агента до выкатки: $snapshot → тег $tag (image $image_id, собран из $source_backup)"
REMOTE
)
    printf '%s\n' "${script//__VERSION__/$VERSION}"
}

remote_agent_build_script() {
    local script
    script=$(cat <<'REMOTE'
set -euo pipefail
cd /opt/cv-site
docker compose build cv-agent
# У сервиса без image: compose собирает образ с auto-тегом проекта cv-site-cv-agent.
# Фиксируем образ этой выкатки отдельным тегом: откату нужно вернуть именно его.
docker tag cv-site-cv-agent:latest "cv-agent:__VERSION__"
echo "образ новой выкатки помечен: cv-agent:__VERSION__"
REMOTE
)
    printf '%s\n' "${script//__VERSION__/$VERSION}"
}

# --- Агент: общая health-проверка -----------------------------------------
# Один и тот же код проверяет агента после подъёма, после восстановления из
# снимка и через домены после reload Caddy. Требования: ok, оба корпуса
# непустые (текст и карточки) и разные — иначе anwar.kz отвечал бы русским
# корпусом под английским промптом. chars/cards — положительные int: -5 или
# true не должны проходить проверку. Второй аргумент — require_en: 1 требует
# английский корпус, 0 допускает en: null (откат к compose/Caddy без EN).
# Внутри python нет одинарных кавычек: программа встраивается в bash как '…'.
agent_health_python() {
    cat <<'PY'
import json
import sys

raw = sys.argv[1] if len(sys.argv) > 1 else ""
require_en = (sys.argv[2] if len(sys.argv) > 2 else "1").strip() == "1"
try:
    data = json.loads(raw)
except ValueError:
    print("health: ответ не разобран как JSON: " + raw.strip(), file=sys.stderr)
    raise SystemExit(1)

problems = []
warnings = []

def block_of(name):
    value = data.get(name)
    return value if isinstance(value, dict) else {}

def check_block(name, block):
    corpus = block.get("corpus")
    if not isinstance(corpus, str) or not corpus.strip():
        problems.append(name + ": corpus пуст или не строка: " + repr(corpus))
    for field in ("chars", "cards"):
        value = block.get(field)
        if isinstance(value, bool) or not isinstance(value, int) or value <= 0:
            problems.append(name + ": " + field + " должен быть положительным целым: " + repr(value))
    return corpus if isinstance(corpus, str) else ""

if data.get("ok") is not True:
    problems.append("ok != true: " + repr(data.get("ok")))
ru_corpus = check_block("ru", block_of("ru"))
en_value = data.get("en")
en_corpus = ""
if en_value is None:
    # null (или отсутствующий ключ) — это «английского нет», а не ошибка формата.
    if require_en:
        problems.append("en: корпус не отдан (null), а он обязателен для этого состояния")
    else:
        warnings.append("en: корпус не отдан (null) — английская версия недоступна, проверка без EN")
elif not isinstance(en_value, dict):
    problems.append("en: ожидался объект или null, получено " + repr(en_value))
else:
    en_corpus = check_block("en", en_value)
    if ru_corpus and en_corpus and ru_corpus == en_corpus:
        problems.append("ru и en совпадают: английский корпус подменён русским")

for warning in warnings:
    print("health, предупреждение: " + warning, file=sys.stderr)

if problems:
    print("health отклонён: " + "; ".join(problems), file=sys.stderr)
    print("полный ответ health: " + raw.strip(), file=sys.stderr)
    raise SystemExit(1)
print("health: ok, ru=" + ru_corpus + ", en=" + (en_corpus if en_corpus else "нет"))
PY
}

# Ожидание Running и health внутри контейнера + проверка agent_health_python.
# agent_health_block [require_en]: 1 — английский корпус обязателен (выкатка),
# 0 — допустим en: null. Без аргумента берётся health_require_en, заданная
# вызывающим шагом: откат вычисляет её на сервере по восстановленным compose
# и Caddyfile.
agent_health_block() {
    local require_en="${1:-}" script
    script=$(cat <<'REMOTE'
# up -d возвращает 0 и для контейнера, который сразу упал: проверяем Running.
running=""
for _ in $(seq 1 15); do
    running=$(docker inspect -f '{{.State.Running}}' cv-agent 2>/dev/null || true)
    if [ "$running" = "true" ]; then
        break
    fi
    sleep 2
done
if [ "$running" != "true" ]; then
    echo "контейнер cv-agent не запущен (Running=$running)" >&2
    docker logs --tail 30 cv-agent >&2 2>/dev/null || true
    exit 1
fi
# Агент сначала собирает корпуса и только потом слушает порт: 30 попыток,
# таймаут запроса 5 с и пауза 2 с между ними.
health=""
for _ in $(seq 1 30); do
    health=$(docker exec cv-agent python3 -c "import urllib.request;print(urllib.request.urlopen('http://127.0.0.1:8080/api/agent/health',timeout=5).read().decode())" 2>/dev/null || true)
    if [ -n "$health" ]; then
        break
    fi
    sleep 2
done
if [ -z "$health" ]; then
    echo "cv-agent не ответил на /api/agent/health: 30 попыток по 5 с с паузой 2 с" >&2
    docker logs --tail 30 cv-agent >&2 2>/dev/null || true
    exit 1
fi
# Непригодный health (в т.ч. обязательный, но пустой EN) — провал шага.
if ! python3 -c '__HEALTH_PY__' "$health" "$health_require_en"; then
    echo "агент отдал непригодный health — шаг остановлен" >&2
    exit 1
fi
REMOTE
)
    if [[ -n $require_en ]]; then
        script=$'health_require_en='"$require_en"$'\n'"$script"
    else
        script=$'health_require_en="${health_require_en:-1}"\n'"$script"
    fi
    printf '%s\n' "${script//__HEALTH_PY__/$(agent_health_python)}"
}

remote_agent_up_script() {
    cat <<'REMOTE'
set -euo pipefail
cd /opt/cv-site
docker compose --profile agent up -d cv-agent
docker compose ps cv-agent
REMOTE
    agent_health_block 1
    printf '%s\n' 'echo "cv-agent запущен, health в порядке: русский и английский корпуса"'
}

# Восстановление агента из снимка: общий шаг отката и on_error деплоя.
# В снимке лежит тег (cv-agent:pre-<версия>), но старые файлы с image ID тоже
# принимаются: docker image inspect понимает оба вида. Без снимка (легаси-пары
# 1232/1238/1245) агент не откатывается — статус missing-snapshot, код 1:
# soft-шаг отката не прерывает возврат сайтов, но итог будет частичным.
#
# Результат для soft-обёртки и финальной проверки пишется в
# /opt/cv-site/agent-restore.status: ok <тег> | ok none | missing-snapshot |
# failed <кратко>.
#
# EN в health требуется только если восстановленные compose и Caddyfile
# действительно поднимают cv-site-en: при откате к первому деплою английского
# контейнера нет, и требовать его корпус нельзя.
remote_agent_restore_script() {
    local version="$1" script
    script=$(cat <<'REMOTE'
set -euo pipefail
cd /opt/cv-site
version="__VERSION__"
snapshot="agent-image.bak-$version"
source_backup="agent/server.py.bak-$version"
env_backup="agent.env.bak-$version"
status_file="agent-restore.status"
set_status() { printf '%s\n' "$1" > "$status_file"; }

# Статус сразу пессимистичный: если шаг убьют, итог не будет «ok».
set_status "failed start"
# Сначала сам разбор compose: ошибка config — это не «сервиса нет».
if ! compose_services=$(docker compose --profile agent config --services 2>&1); then
    set_status "failed compose-config"
    echo "docker compose --profile agent config --services не удался: $compose_services" >&2
    echo "состав откаченного compose не проверен — агент не восстановлен" >&2
    exit 1
fi
if ! printf '%s\n' "$compose_services" | grep -qx 'cv-agent'; then
    set_status "ok none"
    echo "восстанавливаемый compose без сервиса cv-agent — агент не откатывается"
    exit 0
fi
if [ ! -s "$snapshot" ]; then
    set_status "missing-snapshot"
    echo "ВНИМАНИЕ: агент НЕ откачен: снимка $snapshot нет (старый бэкап)." >&2
    echo "Сайты откачены, агент остался текущим." >&2
    echo "Вернуть вручную: docker tag <образ или тег> cv-site-cv-agent:latest && docker compose --profile agent up -d --force-recreate cv-agent" >&2
    exit 1
fi
snapshot_ref=$(head -n 1 "$snapshot")
if ! docker image inspect "$snapshot_ref" >/dev/null 2>&1; then
    set_status "failed image-not-found"
    echo "ВНИМАНИЕ: агент НЕ откачен: образ '$snapshot_ref' из снимка $snapshot не найден." >&2
    echo "Сайты откачены, агент остался текущим." >&2
    exit 1
fi
docker tag "$snapshot_ref" cv-site-cv-agent:latest
if [ -f "$source_backup" ]; then
    cp -p "$source_backup" agent/server.py
    echo "исходник агента возвращён из $source_backup"
else
    echo "предупреждение: нет $source_backup — исходник агента остаётся текущим" >&2
fi
if [ -f "$env_backup" ]; then
    cp -p "$env_backup" agent.env
    echo "agent.env возвращён из $env_backup"
else
    echo "предупреждение: нет $env_backup — agent.env остаётся текущим" >&2
fi
require_en=0
if docker compose config --services 2>/dev/null | grep -qx 'cv-site-en'; then
    if grep -q 'reverse_proxy cv-site-en:80' /opt/mercurius/Caddyfile; then
        require_en=1
    else
        echo "cv-site-en есть в compose, но Caddyfile на него не проксирует — health без обязательного EN" >&2
    fi
else
    echo "в восстановленном compose нет cv-site-en — health без обязательного EN" >&2
fi
health_require_en="$require_en"
echo "восстановление агента: снимок '$snapshot_ref', обязательный EN в health: $require_en"
docker compose --profile agent up -d --force-recreate cv-agent
docker compose ps cv-agent
# Контейнер обязан работать на образе снимка, иначе «ok» было бы неправдой.
snapshot_id=$(docker image inspect -f '{{.Id}}' "$snapshot_ref" 2>/dev/null || echo "")
agent_id=$(docker inspect -f '{{.Image}}' cv-agent 2>/dev/null || echo "")
if [ -z "$snapshot_id" ] || [ "$agent_id" != "$snapshot_id" ]; then
    set_status "failed container-image"
    echo "ВНИМАНИЕ: cv-agent на ${agent_id:-нет контейнера}, а снимок $snapshot_ref — ${snapshot_id:-образ не найден}." >&2
    echo "Агент НЕ откачен, сайты остаются восстановленными." >&2
    exit 1
fi
REMOTE
)
    script+=$'\n''set_status "failed health"'
    script+=$'\n'"$(agent_health_block)"
    script+=$'\n''set_status "ok $snapshot_ref"'
    script+=$'\n''echo "агент восстановлен из $snapshot_ref"'
    printf '%s\n' "${script//__VERSION__/$version}"
}

remote_caddy_patch_script() {
    local script
    script=$(cat <<'REMOTE'
set -euo pipefail
rm -f /opt/mercurius/Caddyfile.new
python3 - <<'PY'
import os
import pathlib
import re

path = pathlib.Path("/opt/mercurius/Caddyfile")
text = path.read_text(encoding="utf-8")
lines = text.splitlines(keepends=True)

REDIRECTS = (
    "    handle /automation.html {\n"
    "        redir https://cv.anvart.ru/automation.html permanent\n"
    "    }\n"
    "    handle /cv-tukhvatullin.pdf {\n"
    "        redir https://cv.anvart.ru/cv-tukhvatullin.pdf permanent\n"
    "    }\n"
)
ANWAR_BLOCK = (
    "anwar.kz {\n"
    + REDIRECTS
    + "    handle /api/agent* {\n"
    "        reverse_proxy cv-agent:8080\n"
    "    }\n"
    "    handle {\n"
    "        reverse_proxy cv-site-en:80\n"
    "    }\n"
    "}\n"
)
# www — отдельный блок с 301: один канонический адрес вместо двух копий сайта.
WWW_BLOCK = (
    "www.anwar.kz {\n"
    "    redir https://anwar.kz{uri} permanent\n"
    "}\n"
)
CV_REDIRECT_BLOCK = (
    "cv.anwar.kz {\n"
    "    redir https://anwar.kz{uri} permanent\n"
    "}\n"
)

HOST_RE = re.compile(r"^([A-Za-z0-9.*_-]+(?:\s*,\s*[A-Za-z0-9.*_-]+)*)\s*\{\s*$")


def site_blocks(items):
    """Блоки сайтов: start/end и список хостов. Глубина считается по скобкам."""
    found = []
    depth = 0
    start = None
    hosts = None
    for index, line in enumerate(items):
        if depth == 0 and start is None:
            match = HOST_RE.match(line.rstrip("\n"))
            if match:
                start = index
                hosts = [host.strip() for host in match.group(1).split(",")]
        if start is not None:
            depth += line.count("{") - line.count("}")
            if depth == 0:
                found.append({"start": start, "end": index + 1, "hosts": hosts})
                start = None
    return found


def block_text(items, block):
    return "".join(items[block["start"]:block["end"]])


def normalized(value):
    return "\n".join(line.strip() for line in value.splitlines() if line.strip())


found = site_blocks(lines)
anwar = next((block for block in found if "anwar.kz" in block["hosts"]), None)
if anwar is None:
    raise SystemExit("в Caddyfile нет блока anwar.kz — файл не изменён")
www = next((block for block in found if block["hosts"] == ["www.anwar.kz"]), None)
has_cv_redirect = re.search(r"(?m)^cv\.anwar\.kz\s*\{\s*$", text) is not None

if (
    anwar["hosts"] == ["anwar.kz"]
    and normalized(block_text(lines, anwar)) == normalized(ANWAR_BLOCK)
    and www is not None
    and normalized(block_text(lines, www)) == normalized(WWW_BLOCK)
    and has_cv_redirect
):
    print("Caddyfile уже отдаёт anwar.kz с cv-site-en, редиректы старых ссылок и 301 с www настроены")
    raise SystemExit(0)

result = []
index = 0
while index < len(lines):
    block = next((item for item in found if item["start"] == index), None)
    if block is None:
        result.append(lines[index])
        index += 1
        continue
    if block is anwar:
        result.append(ANWAR_BLOCK)
        if www is None:
            result.append("\n" + WWW_BLOCK)
    elif block is www:
        result.append(WWW_BLOCK)
    else:
        result.append(block_text(lines, block))
    index = block["end"]

new_text = "".join(result)
if not re.search(r"(?m)^cv\.anwar\.kz\s*\{\s*$", new_text):
    new_text = new_text.rstrip("\n") + "\n\n" + CV_REDIRECT_BLOCK

# Caddyfile смонтирован в контейнер отдельным файлом: замена inode (rename)
# оставила бы контейнер со старой версией. Сначала пишем текст рядом и
# валидируем его через stdin, и только потом копируем на место (in-place).
new_path = path.with_name(path.name + ".new")
new_path.write_text(new_text, encoding="utf-8")
stat = path.stat()
os.chmod(new_path, stat.st_mode & 0o777)
os.chown(new_path, stat.st_uid, stat.st_gid)
print("новый Caddyfile подготовлен: " + str(new_path))
PY

if [ ! -f /opt/mercurius/Caddyfile.new ]; then
    exit 0
fi

if ! docker exec -i mercurius-caddy caddy validate --adapter caddyfile --config - \
        < /opt/mercurius/Caddyfile.new; then
    rm -f /opt/mercurius/Caddyfile.new
    echo "новый Caddyfile не прошёл validate — старый файл не тронут" >&2
    exit 1
fi

if ! cp /opt/mercurius/Caddyfile.new /opt/mercurius/Caddyfile; then
    rm -f /opt/mercurius/Caddyfile.new
    stamp=$(date +%Y%m%d-%H%M%S)
    safety="/opt/mercurius/Caddyfile.bak-pre-cp-failure-__VERSION__-$stamp"
    cp -p /opt/mercurius/Caddyfile "$safety" 2>/dev/null || true
    echo "страховочная копия текущего Caddyfile: $safety" >&2
    cp -p "/opt/mercurius/Caddyfile.bak-__VERSION__" /opt/mercurius/Caddyfile
    echo "запись Caddyfile сорвалась — восстановлен бэкап Caddyfile.bak-__VERSION__" >&2
    exit 1
fi
rm -f /opt/mercurius/Caddyfile.new
echo "Caddyfile обновлён: anwar.kz → cv-site-en, 301 с www.anwar.kz, редиректы /automation.html и /cv-tukhvatullin.pdf на cv.anvart.ru"
REMOTE
)
    printf '%s\n' "${script//__VERSION__/$VERSION}"
}

remote_caddy_validate_deploy_script() {
    local script
    script=$(cat <<'REMOTE'
set -euo pipefail
current="/opt/mercurius/Caddyfile"
backup="/opt/mercurius/Caddyfile.bak-__VERSION__"
if ! docker exec mercurius-caddy caddy validate --config /etc/caddy/Caddyfile; then
    stamp=$(date +%Y%m%d-%H%M%S)
    safety="/opt/mercurius/Caddyfile.bak-pre-validate-failure-__VERSION__-$stamp"
    cp -p "$current" "$safety" 2>/dev/null || true
    echo "страховочная копия текущего Caddyfile: $safety" >&2
    # Файл целый (это новый Caddyfile), но если вне блоков визитки его успели
    # поправить, возврат бэкапа затрёт чужую правку — тогда только вручную.
    if ! python3 - "$current" "$backup" <<'PY'
__CADDY_NON_CV_PY__
PY
    then
        echo "Caddyfile не прошёл validate, но текст вне блоков визитки изменён — бэкап автоматически не возвращаю." >&2
        echo "Верните вручную: diff -u $safety $backup, затем cp -p $backup $current; reload не выполнялся" >&2
        exit 1
    fi
    cp -p "$backup" "$current"
    echo "Caddyfile не прошёл validate — возвращён бэкап Caddyfile.bak-__VERSION__; reload не выполнялся" >&2
    exit 1
fi
echo "caddy validate: ok"
REMOTE
)
    script="${script//__VERSION__/$VERSION}"
    printf '%s\n' "${script//__CADDY_NON_CV_PY__/$(caddy_non_cv_python)}"
}

remote_caddy_validate_script() {
    cat <<'REMOTE'
set -euo pipefail
docker exec mercurius-caddy caddy validate --config /etc/caddy/Caddyfile
echo "caddy validate: ok"
REMOTE
}

remote_caddy_reload_script() {
    cat <<'REMOTE'
set -euo pipefail
docker exec mercurius-caddy caddy reload --config /etc/caddy/Caddyfile
echo "Caddy перезагружен"
REMOTE
}

# Проверка после reload: домены и агент через 127.0.0.1, чтобы не зависеть от
# hairpin NAT и DNS сервера. Здесь же проверяются редиректы старых ссылок:
# /automation.html и /cv-tukhvatullin.pdf на anwar.kz раньше отдавали 404.
remote_verify_domains_script() {
    local script
    script=$(cat <<'REMOTE'
set -euo pipefail
fail() {
    echo "проверка доменов не пройдена: $*" >&2
    exit 1
}

code=$(curl -sS -o /dev/null -w '%{http_code}' --max-time 15 --resolve anwar.kz:443:127.0.0.1 https://anwar.kz/)
echo "https://anwar.kz/ (--resolve 127.0.0.1) → $code"
[ "$code" = "200" ] || fail "anwar.kz отвечает $code, ожидался 200"
body=$(curl -sS --max-time 15 --resolve anwar.kz:443:127.0.0.1 https://anwar.kz/)
case "$body" in
    *'lang="en"'*) ;;
    *) fail "anwar.kz не отдаёт английскую страницу (нет lang=en)" ;;
esac

www=$(curl -sS -o /dev/null -w '%{http_code} %{redirect_url}' --max-time 15 --resolve www.anwar.kz:443:127.0.0.1 https://www.anwar.kz/)
echo "https://www.anwar.kz/ (--resolve 127.0.0.1) → $www"
case "$www" in
    301\ https://anwar.kz*) ;;
    *) fail "www.anwar.kz должен редиректить 301 на anwar.kz, получено: $www" ;;
esac

ru=$(curl -sS -o /dev/null -w '%{http_code}' --max-time 15 --resolve cv.anvart.ru:443:127.0.0.1 https://cv.anvart.ru/)
echo "https://cv.anvart.ru/ (--resolve 127.0.0.1) → $ru"
[ "$ru" = "200" ] || fail "cv.anvart.ru отвечает $ru, ожидался 200"

legacy=$(curl -sS -o /dev/null -w '%{http_code} %{redirect_url}' --max-time 15 --resolve cv.anwar.kz:443:127.0.0.1 https://cv.anwar.kz/)
echo "https://cv.anwar.kz/ (--resolve 127.0.0.1) → $legacy"
case "$legacy" in
    301\ https://anwar.kz*) ;;
    *) fail "cv.anwar.kz должен редиректить 301 на anwar.kz, получено: $legacy" ;;
esac

for path in /automation.html /cv-tukhvatullin.pdf; do
    redirect=$(curl -sS -o /dev/null -w '%{http_code} %{redirect_url}' --max-time 15 --resolve anwar.kz:443:127.0.0.1 "https://anwar.kz$path")
    echo "https://anwar.kz$path (--resolve 127.0.0.1) → $redirect"
    case "$redirect" in
        301\ https://cv.anvart.ru$path) ;;
        *) fail "anwar.kz$path должен редиректить 301 на cv.anvart.ru$path, получено: $redirect" ;;
    esac
done

for host in cv.anvart.ru anwar.kz; do
    health=$(curl -sS --max-time 15 --resolve "$host:443:127.0.0.1" "https://$host/api/agent/health") \
        || fail "health $host недоступен"
    if ! python3 -c '__HEALTH_PY__' "$health"; then
        fail "health через $host отклонён"
    fi
    echo "health $host: ok"
done
echo "домены, редиректы старых ссылок и агент после reload проверены"
REMOTE
)
    printf '%s\n' "${script//__HEALTH_PY__/$(agent_health_python)}"
}

# --- Откат ----------------------------------------------------------------

# Проверка бэкапов — до любых изменений: опечатка в версии не должна гасить
# cv-site-en и оставлять anwar.kz без бэкенда.
remote_rollback_check_script() {
    local script
    script=$(cat <<'REMOTE'
set -euo pipefail
cd /opt/cv-site
compose_backup="docker-compose.yml.bak-__VERSION__"
caddy_backup="/opt/mercurius/Caddyfile.bak-__VERSION__"
agent_snapshot="agent-image.bak-__VERSION__"
agent_source="agent/server.py.bak-__VERSION__"
missing=0
if [ ! -f "$compose_backup" ]; then
    echo "нет точного бэкапа $compose_backup" >&2
    missing=1
fi
if [ ! -f "$caddy_backup" ]; then
    echo "нет точного бэкапа $caddy_backup" >&2
    missing=1
fi
if [ "$missing" -ne 0 ]; then
    echo "откат не начат: не все бэкапы версии __VERSION__ на месте" >&2
    exit 1
fi
echo "бэкапы версии __VERSION__ на месте"

# Образы откаченного compose должны существовать: ссылка на несобранный тег
# даёт «image not found» уже после того, как файлы на диске заменены.
if ! images=$(docker compose --profile agent -f "$compose_backup" config --images 2>/dev/null); then
    echo "docker compose config --images не разобрал $compose_backup" >&2
    exit 1
fi
for image in $images; do
    case "${image##*/}" in
        *:*) ;;
        *) image="$image:latest" ;;
    esac
    if docker image inspect "$image" >/dev/null 2>&1; then
        echo "образ $image на месте"
    else
        echo "нет образа $image — откат невозможен" >&2
        missing=1
    fi
done

if grep -q '^  cv-agent:' "$compose_backup"; then
    if [ -s "$agent_snapshot" ]; then
        agent_image=$(head -n 1 "$agent_snapshot")
        if docker image inspect "$agent_image" >/dev/null 2>&1; then
            echo "снимок агента на месте: $agent_image (из $agent_snapshot)"
        else
            echo "ВНИМАНИЕ: $agent_snapshot указывает на отсутствующий образ $agent_image — агент не будет откачен" >&2
        fi
    else
        echo "ВНИМАНИЕ: нет снимка $agent_snapshot (бэкап до фикса) — агент не будет откачен, останется текущий" >&2
    fi
    if [ -f "$agent_source" ]; then
        echo "исходник агента на месте: $agent_source"
    else
        echo "ВНИМАНИЕ: нет $agent_source — исходник агента не будет откачен" >&2
    fi
    if [ -f "agent.env.bak-__VERSION__" ]; then
        echo "agent.env на месте: agent.env.bak-__VERSION__"
    else
        echo "ВНИМАНИЕ: нет agent.env.bak-__VERSION__ — agent.env не будет откачен" >&2
    fi
else
    echo "в бэкапе compose нет cv-agent — агент не откатывается"
fi

if [ "$missing" -ne 0 ]; then
    echo "откат не начат: не все образы версии __VERSION__ на месте" >&2
    exit 1
fi
echo "бэкапы и образы версии __VERSION__ проверены"
REMOTE
)
    printf '%s\n' "${script//__VERSION__/$ROLLBACK_VERSION}"
}

remote_restore_backups_script() {
    local script
    script=$(cat <<'REMOTE'
set -euo pipefail
cd /opt/cv-site
compose_backup="docker-compose.yml.bak-__VERSION__"
caddy_backup="/opt/mercurius/Caddyfile.bak-__VERSION__"
if [ ! -f "$compose_backup" ]; then
    echo "нет точного бэкапа $compose_backup" >&2
    exit 1
fi
if [ ! -f "$caddy_backup" ]; then
    echo "нет точного бэкапа $caddy_backup" >&2
    exit 1
fi
stamp=$(date +%Y%m%d-%H%M%S)
compose_safety="docker-compose.yml.bak-pre-rollback-__VERSION__-$stamp"
caddy_safety="/opt/mercurius/Caddyfile.bak-pre-rollback-__VERSION__-$stamp"
cp -p docker-compose.yml "$compose_safety"
cp -p /opt/mercurius/Caddyfile "$caddy_safety"
echo "страховочные копии: $compose_safety, $caddy_safety"
# Проверка прямо перед записью: текст Caddyfile вне блоков визитки должен
# совпадать с бэкапом. Иначе откат затрёт правку n8n/mail/global — не пишем
# ничего (ни compose, ни Caddyfile) и оставляем ручной возврат.
if ! python3 - /opt/mercurius/Caddyfile "$caddy_backup" <<'PY'
__CADDY_NON_CV_PY__
PY
then
    echo "Caddyfile НЕ возвращён: текст вне блоков визитки изменён после бэкапа." >&2
    echo "docker-compose.yml тоже не тронут. Страховочные копии: $compose_safety, $caddy_safety" >&2
    echo "Верните вручную, если это безопасно:" >&2
    echo "  diff -u $caddy_safety $caddy_backup && cp -p $caddy_backup /opt/mercurius/Caddyfile" >&2
    exit 1
fi
cp -p "$compose_backup" docker-compose.yml
cp -p "$caddy_backup" /opt/mercurius/Caddyfile
echo "восстановлены точные бэкапы версии __VERSION__"
REMOTE
)
    script="${script//__VERSION__/$ROLLBACK_VERSION}"
    printf '%s\n' "${script//__CADDY_NON_CV_PY__/$(caddy_non_cv_python)}"
}

# Команда up зависит от того, что записано в откаченном compose: бэкап второго
# и последующих деплоев уже содержит cv-site-en, откат контента не должен его гасить.
remote_rollback_up_script() {
    cat <<'REMOTE'
set -euo pipefail
cd /opt/cv-site
docker compose config --quiet
services=(cv-site)
if docker compose config --services | grep -qx 'cv-site-en'; then
    services+=(cv-site-en)
    echo "откат контента: поднимаю cv-site и cv-site-en на образах из бэкапа"
else
    echo "откат первого деплоя: поднимаю cv-site; cv-site-en остановится после reload Caddy"
fi
docker compose up -d "${services[@]}"
docker compose ps "${services[@]}"
sleep 1
for name in "${services[@]}"; do
    running=$(docker inspect -f '{{.State.Running}}' "$name" 2>/dev/null || true)
    if [ "$running" != "true" ]; then
        echo "контейнер $name не запущен (Running=$running)" >&2
        docker logs --tail 30 "$name" >&2 2>/dev/null || true
        exit 1
    fi
    if ! docker exec "$name" wget -q -O /dev/null http://127.0.0.1/ 2>/dev/null; then
        echo "контейнер $name не отвечает по HTTP" >&2
        docker logs --tail 30 "$name" >&2 2>/dev/null || true
        exit 1
    fi
done
echo "сервисы из откаченного compose запущены и отвечают по HTTP"
REMOTE
}

# Остановка — только после reload Caddy и только если сервиса нет ни в compose,
# ни в Caddy: иначе получаем 502 на anwar.kz.
remote_stop_en_script() {
    cat <<'REMOTE'
set -euo pipefail
cd /opt/cv-site
if docker compose config --services | grep -qx 'cv-site-en'; then
    echo "в откаченном compose есть cv-site-en — контейнер не останавливаю"
    exit 0
fi
if grep -q 'reverse_proxy cv-site-en:80' /opt/mercurius/Caddyfile; then
    echo "Caddyfile всё ещё указывает на cv-site-en — контейнер не останавливаю" >&2
    exit 0
fi
if docker container inspect cv-site-en >/dev/null 2>&1; then
    docker stop cv-site-en
    echo "cv-site-en остановлен: сервиса нет ни в compose, ни в Caddy"
else
    echo "контейнера cv-site-en нет — пропуск"
fi
REMOTE
}

# Проверка зависит от откаченного состояния: при сохранённом EN ждём рабочую
# английскую страницу (200 и lang="en"), при откате первого деплоя — возврат
# редиректа (301). --resolve 127.0.0.1 убирает зависимость от hairpin NAT и
# DNS на самом сервере. Контейнеры сверяются с образами откаченного compose:
# 200 от всё ещё живого нового контейнера не должен выдаваться за откат.
remote_verify_rollback_script() {
    local script
    script=$(cat <<'REMOTE'
set -euo pipefail
cd /opt/cv-site
fail() {
    echo "проверка отката не пройдена: $*" >&2
    exit 1
}

require_en=0
if docker compose config --services 2>/dev/null | grep -qx 'cv-site-en'; then
    if grep -q 'reverse_proxy cv-site-en:80' /opt/mercurius/Caddyfile; then
        require_en=1
    fi
fi
if [ "$require_en" = 1 ]; then
    echo "откаченное состояние: cv-site-en есть в compose и в Caddy — EN обязателен"
else
    echo "откаченное состояние: EN не поднят — английская проверка не требуется"
fi

ru_code=$(curl -sS -o /dev/null -w '%{http_code}' --max-time 15 --resolve cv.anvart.ru:443:127.0.0.1 https://cv.anvart.ru/)
echo "https://cv.anvart.ru/ (--resolve 127.0.0.1) → $ru_code"
[ "$ru_code" = "200" ] || fail "cv.anvart.ru отвечает $ru_code, ожидался 200"

if [ "$require_en" = 1 ]; then
    anwar=$(curl -sS -o /dev/null -w '%{http_code} %{content_type}' --max-time 15 --resolve anwar.kz:443:127.0.0.1 https://anwar.kz/)
    echo "https://anwar.kz/ (--resolve 127.0.0.1) → $anwar"
    case "$anwar" in
        200\ text/html*) ;;
        *) fail "anwar.kz не отдаёт английскую страницу: $anwar" ;;
    esac
    body=$(curl -sS --max-time 15 --resolve anwar.kz:443:127.0.0.1 https://anwar.kz/)
    case "$body" in
        *'lang="en"'*) ;;
        *) fail "anwar.kz отвечает 200, но в теле нет lang=en — английская страница не подтверждена" ;;
    esac
    www=$(curl -sS -o /dev/null -w '%{http_code} %{redirect_url}' --max-time 15 --resolve www.anwar.kz:443:127.0.0.1 https://www.anwar.kz/)
    echo "https://www.anwar.kz/ (--resolve 127.0.0.1) → $www"
    case "$www" in
        301\ https://anwar.kz*) ;;
        *) fail "www.anwar.kz должен редиректить 301 на anwar.kz, получено: $www" ;;
    esac
    echo "откат контента подтверждён: anwar.kz отдаёт английскую страницу с lang=en"
else
    anwar_code=$(curl -sS -o /dev/null -w '%{http_code}' --max-time 15 --resolve anwar.kz:443:127.0.0.1 https://anwar.kz/)
    anwar_location=$(curl -sS -o /dev/null -w '%{redirect_url}' --max-time 15 --resolve anwar.kz:443:127.0.0.1 https://anwar.kz/)
    echo "https://anwar.kz/ (--resolve 127.0.0.1) → $anwar_code $anwar_location"
    if [ "$anwar_code" != "301" ]; then
        fail "anwar.kz не редиректит: ожидался 301, получено $anwar_code"
    fi
    case "$anwar_location" in
        https://cv.anvart.ru*) ;;
        *)
            fail "anwar.kz редиректит не туда: $anwar_location"
            ;;
    esac
    echo "откат первого деплоя подтверждён: anwar.kz снова редиректит на cv.anvart.ru"
fi

# Контейнеры должны работать на образах откаченного compose, а не на образах
# новой выкатки, которые тоже могут отвечать 200.
if ! expected=$(docker compose config --format json | python3 -c '
import json
import sys

data = json.load(sys.stdin)
for name in ("cv-site", "cv-site-en"):
    service = data.get("services", {}).get(name)
    image = (service or {}).get("image")
    if image:
        print(name, image)
'); then
    fail "docker compose config --format json не разобрал откаченный compose"
fi
while read -r name image; do
    [ -n "$name" ] || continue
    expected_id=$(docker image inspect -f '{{.Id}}' "$image" 2>/dev/null || echo "")
    [ -n "$expected_id" ] || fail "образ $image из откаченного compose не найден"
    actual_config=$(docker inspect -f '{{.Config.Image}}' "$name" 2>/dev/null || echo "нет контейнера")
    actual_id=$(docker inspect -f '{{.Image}}' "$name" 2>/dev/null || echo "")
    if [ "$actual_id" != "$expected_id" ]; then
        fail "контейнер $name работает на $actual_config (${actual_id:-нет}), а откаченный compose требует $image"
    fi
    echo "образ $name: $actual_config — совпадает с $image из откаченного compose"
done <<<"$expected"

status="missing"
if [ -f agent-restore.status ]; then
    status=$(head -n 1 agent-restore.status)
fi
agent_ok=0
no_agent=0
case "$status" in
    "ok none") no_agent=1 ;;
    ok*) agent_ok=1 ;;
    *) agent_ok=0 ;;
esac

# Health через домен с тем же require_en, что и у восстановления агента.
# Если агент не восстановлен, его health заведомо не тот: сайты и маршруты
# уже проверены, а итог по агенту решает soft-шаг и main, не эта проверка.
if [ "$agent_ok" -eq 1 ]; then
    for host in cv.anvart.ru anwar.kz; do
        if [ "$host" = "anwar.kz" ] && [ "$require_en" != 1 ]; then
            continue
        fi
        health=$(curl -sS --max-time 15 --resolve "$host:443:127.0.0.1" "https://$host/api/agent/health") \
            || fail "health $host недоступен"
        if ! python3 -c '__HEALTH_PY__' "$health" "$require_en"; then
            fail "health через $host отклонён"
        fi
        echo "health $host: ok"
    done
elif [ "$no_agent" -eq 1 ]; then
    echo "health агента не проверялся: в откаченном compose нет cv-agent" >&2
else
    echo "health агента не проверялся: агент не восстановлен ($status)" >&2
fi

case "$status" in
    "ok none")
        echo "агент: в откаченном compose нет cv-agent — агент не откатывается"
        ;;
    ok*)
        echo "агент: восстановление — $status"
        ;;
    missing-snapshot)
        echo "агент: НЕ восстановлен — missing-snapshot (легаси-пара без снимка); сайты и маршруты проверены" >&2
        ;;
    failed*)
        echo "агент: НЕ восстановлен — $status; сайты и маршруты проверены" >&2
        ;;
    *)
        echo "агент: НЕ восстановлен — статус '$status'; сайты и маршруты проверены" >&2
        ;;
esac
REMOTE
)
    script="${script//__VERSION__/$ROLLBACK_VERSION}"
    printf '%s\n' "${script//__HEALTH_PY__/$(agent_health_python)}"
}

# Чтение статуса восстановления агента после soft-шага: нужен для итогового
# сообщения об откате. Read-only, лок не нужен.
remote_agent_status_script() {
    cat <<'REMOTE'
set -euo pipefail
cd /opt/cv-site
if [ -f agent-restore.status ]; then
    head -n 1 agent-restore.status
else
    echo "missing"
fi
REMOTE
}

# Python для проверки «текст Caddyfile вне блоков визитки не менялся»:
# аргументы — текущий файл и бэкап. Общий для аварийного restore и путей
# сбоя cp/validate. Внутри нет одинарных кавычек: встраивается в bash как '…'.
caddy_non_cv_python() {
    cat <<'PY'
import re
import sys
from pathlib import Path

CV_HOSTS = {"cv.anvart.ru", "anwar.kz", "www.anwar.kz", "cv.anwar.kz"}
HOST_RE = re.compile(r"^([A-Za-z0-9.*_-]+(?:\s*,\s*[A-Za-z0-9.*_-]+)*)\s*\{\s*$")

def strip_cv_blocks(text):
    kept = []
    depth = 0
    inside_cv = False
    for line in text.splitlines():
        if depth == 0:
            match = HOST_RE.match(line)
            inside_cv = bool(match) and set(host.strip() for host in match.group(1).split(",")) <= CV_HOSTS
        if not inside_cv:
            kept.append(line)
        depth += line.count("{") - line.count("}")
        if depth <= 0:
            depth = 0
            inside_cv = False
    return "\n".join(kept)

def normalized(text):
    lines = []
    for line in text.splitlines():
        stripped = line.strip()
        if not stripped or stripped.startswith("#"):
            continue
        lines.append(" ".join(stripped.split()))
    return "\n".join(lines)

try:
    current = Path(sys.argv[1]).read_text(encoding="utf-8")
    backup = Path(sys.argv[2]).read_text(encoding="utf-8")
except OSError as error:
    print("не удалось прочитать Caddyfile: " + str(error), file=sys.stderr)
    raise SystemExit(1)

if normalized(strip_cv_blocks(current)) != normalized(strip_cv_blocks(backup)):
    print("Caddyfile вне блоков визитки изменён после бэкапа: откат затрёт n8n/mail/global", file=sys.stderr)
    raise SystemExit(1)
print("текст Caddyfile вне блоков визитки совпадает с бэкапом")
PY
}

# Аварийное восстановление Caddyfile из бэкапа (on_error деплоя): убирает
# разъезд «на диске новый файл, в памяти Caddy старый». Перед копированием
# делается страховочная копия текущего файла, а не-CV блоки (n8n, mail и всё,
# что не входит в набор CV-хостов) сверяются с бэкапом по тексту: если после
# бэкапа там что-то правили, файл не копируется — иначе правка исчезнет молча.
# Reload — best effort: если он не прошёл, печатается точная команда.
remote_emergency_caddy_restore_script() {
    local script
    script=$(cat <<'REMOTE'
set -euo pipefail
version="__VERSION__"
backup="/opt/mercurius/Caddyfile.bak-$version"
current="/opt/mercurius/Caddyfile"
if [ ! -f "$backup" ]; then
    echo "аварийное восстановление: нет бэкапа $backup" >&2
    exit 1
fi
stamp=$(date +%Y%m%d-%H%M%S)
safety="/opt/mercurius/Caddyfile.bak-pre-emergency-$version-$stamp"
cp -p "$current" "$safety"
echo "страховочная копия текущего Caddyfile: $safety"
if ! python3 - "$current" "$backup" <<'PY'
__CADDY_NON_CV_PY__
PY
then
    echo "Caddyfile НЕ возвращён из $backup: после бэкапа правили не-CV блоки." >&2
    echo "Текущий файл сохранён в $safety; верните вручную, если это безопасно:" >&2
    echo "  diff -u $safety $backup && cp -p $backup $current && docker exec mercurius-caddy caddy reload --config /etc/caddy/Caddyfile" >&2
    exit 1
fi
cp -p "$backup" "$current"
echo "Caddyfile возвращён из бэкапа $backup (страховочная копия: $safety)"
if ! docker exec mercurius-caddy caddy validate --config /etc/caddy/Caddyfile; then
    echo "validate прежнего Caddyfile не прошёл: docker exec mercurius-caddy caddy validate --config /etc/caddy/Caddyfile" >&2
    exit 0
fi
if docker exec mercurius-caddy caddy reload --config /etc/caddy/Caddyfile; then
    echo "Caddy перезагружен с прежним Caddyfile"
else
    echo "reload не удался: docker exec mercurius-caddy caddy reload --config /etc/caddy/Caddyfile" >&2
fi
REMOTE
)
    script="${script//__VERSION__/$VERSION}"
    printf '%s\n' "${script//__CADDY_NON_CV_PY__/$(caddy_non_cv_python)}"
}

remote_emergency_compose_restore_script() {
    local script
    # Аварийное восстановление compose из бэкапа: on_error возвращает файл,
    # чтобы он не указывал на несобранный образ.
    script=$(cat <<'REMOTE'
set -euo pipefail
cd /opt/cv-site
backup="docker-compose.yml.bak-__VERSION__"
if [ ! -f "$backup" ]; then
    echo "аварийное восстановление: нет бэкапа $backup" >&2
    exit 1
fi
cp -p "$backup" docker-compose.yml
echo "docker-compose.yml возвращён из бэкапа $backup"
REMOTE
)
    printf '%s\n' "${script//__VERSION__/$VERSION}"
}

remote_last_backup_version() {
    ssh "${SSH_OPTS[@]}" "$SERVER" '
        ls -1 /opt/cv-site/docker-compose.yml.bak-* 2>/dev/null | sort -r |
        while IFS= read -r f; do
            v=${f##*.bak-}
            # Страховочные копии (.bak-pre-rollback-…) версией не являются.
            case "$v" in
                [0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]-[0-9][0-9][0-9][0-9]*) ;;
                *) continue ;;
            esac
            if [ -f "/opt/mercurius/Caddyfile.bak-$v" ]; then
                echo "$v"
                break
            fi
        done
    '
}

resolve_rollback_version() {
    local found=""
    if [[ -n $ROLLBACK_VERSION_ARG ]]; then
        ROLLBACK_VERSION="$ROLLBACK_VERSION_ARG"
        return 0
    fi
    found=$(remote_last_backup_version 2>/dev/null || true)
    if [[ -n $found ]]; then
        if ! valid_version "$found"; then
            die "на сервере найдено имя бэкапа неверного вида: '$found'"
        fi
        ROLLBACK_VERSION="$found"
    else
        ROLLBACK_VERSION=""
    fi
}

# --- Движок плана ---------------------------------------------------------
# Шаг = подпись + вид (local | ssh) + тело скрипта. План печатает ровно то,
# что выполнится с --yes, поэтому план и выполнение не расходятся.

STEP_LABELS=()
STEP_KINDS=()
STEP_BODIES=()

step_local() {
    STEP_LABELS+=("$1")
    STEP_KINDS+=("local")
    STEP_BODIES+=("$2")
}

step_ssh() {
    STEP_LABELS+=("$1")
    STEP_KINDS+=("ssh")
    STEP_BODIES+=("$2")
}

# Soft-шаг: сбой не прерывает план и не вызывает on_error; код запоминается
# для итогового статуса. Используется восстановлением агента в откате.
step_ssh_soft() {
    STEP_LABELS+=("$1")
    STEP_KINDS+=("ssh_soft")
    STEP_BODIES+=("$2")
}

# Локальный шаг отката: забрать бэкапы и текущий Caddyfile, чтобы проверить
# пару до любой записи на сервер. agent-image может отсутствовать (легаси) —
# тогда файл остаётся пустым, и guard скажет об этом предупреждением.
rollback_download_script() {
    local key
    key=$(printf '%q' "$SSH_KEY")
    printf '%s\n' \
        "rm -rf \"$WORK/rollback\" && mkdir -p \"$WORK/rollback\"" \
        "ssh -i $key -o BatchMode=yes -o ConnectTimeout=15 \"$SERVER\" 'cat $REMOTE_CV/docker-compose.yml.bak-$ROLLBACK_VERSION' > \"$WORK/rollback/docker-compose.yml\"" \
        "ssh -i $key -o BatchMode=yes -o ConnectTimeout=15 \"$SERVER\" 'cat $REMOTE_CADDY/Caddyfile.bak-$ROLLBACK_VERSION' > \"$WORK/rollback/Caddyfile\"" \
        "ssh -i $key -o BatchMode=yes -o ConnectTimeout=15 \"$SERVER\" 'cat $REMOTE_CADDY/Caddyfile' > \"$WORK/rollback/Caddyfile.current\"" \
        "ssh -i $key -o BatchMode=yes -o ConnectTimeout=15 \"$SERVER\" 'cat $REMOTE_CV/agent-image.bak-$ROLLBACK_VERSION 2>/dev/null || true' > \"$WORK/rollback/agent-image\""
}

build_deploy_plan() {
    STEP_LABELS=()
    STEP_KINDS=()
    STEP_BODIES=()
    COMPOSE_PATCHED=0
    COMPOSE_PATCH_INDEX=-1
    CADDY_PATCHED=0
    CADDY_PATCH_INDEX=-1
    AGENT_TOUCHED=0
    AGENT_TOUCH_INDEX=-1
    LOCK_TAKEN=0
    LOCK_INDEX=-1
    RUN_ID="$$-$(date +%s)"

    # $$ в пути: два запуска в одну минуту не делят staging и не удаляют его
    # друг у друга до того, как второй процесс дойдёт до серверного лока.
    WORK="${TMPDIR:-/tmp}/cv-site-deploy-$VERSION-$$"
    validate_work_path "$WORK"
    RU_STAGE="$WORK/site"
    EN_STAGE="$WORK/en/site"

    step_ssh "Блокировка /opt/cv-site/.deploy.lock (одна выкатка за раз, RUN_ID $RUN_ID)" \
        "$(remote_lock_script deploy "$VERSION" "$RUN_ID")"
    LOCK_INDEX=$((${#STEP_BODIES[@]} - 1))
    step_ssh "Резервные копии docker-compose.yml, Caddyfile, agent/server.py и agent.env, каталоги релиза" \
        "$(remote_backup_script)"
    # Снимок — сразу после бэкапов и до rsync: при любом сбое дальше он уже есть,
    # а сборка из исходника до выкатки не трогает работающий контейнер.
    step_ssh "Сборка снимка агента из agent/server.py.bak-$VERSION → cv-agent:pre-$VERSION (agent-image.bak-$VERSION)" \
        "$(remote_agent_snapshot_script)"
    step_local "rsync русского релиза ($VERSION)" \
        "rsync -az --delete -e \"$RSYNC_RSH\" \"$RU_STAGE/\" \"$SERVER:$REMOTE_CV/releases/$VERSION/site/\""
    step_local "rsync английского релиза ($VERSION-en)" \
        "rsync -az --delete -e \"$RSYNC_RSH\" \"$EN_STAGE/\" \"$SERVER:$REMOTE_CV/releases/$VERSION-en/site/\""
    step_ssh "Правка $REMOTE_CV/docker-compose.yml: тег $VERSION и сервис cv-site-en" \
        "$(remote_compose_patch_script)"
    COMPOSE_PATCH_INDEX=$((${#STEP_BODIES[@]} - 1))
    step_ssh "Проверка compose (docker compose config)" \
        "$(remote_compose_config_script)"
    step_ssh "Сборка образов cv-site:$VERSION и cv-site-en:$VERSION" \
        "$(remote_build_sites_script)"
    step_ssh "Подъём cv-site и cv-site-en с проверкой Running и HTTP" \
        "$(remote_up_sites_script)"
    # Первое изменение агента: с этого шага on_error возвращает исходник, env и образ.
    step_local "Обновление agent/server.py" \
        "rsync -az -e \"$RSYNC_RSH\" agent/server.py \"$SERVER:$REMOTE_CV/agent/server.py\""
    AGENT_TOUCH_INDEX=$((${#STEP_BODIES[@]} - 1))
    step_ssh "SITE_URL_EN=http://cv-site-en/ в agent.env (если его там нет)" \
        "$(remote_agent_env_script)"
    step_ssh "Пересборка образа cv-agent и тег cv-agent:$VERSION" \
        "$(remote_agent_build_script)"
    step_ssh "Подъём cv-agent и health-гейт: ok, непустые и разные корпуса RU и EN" \
        "$(remote_agent_up_script)"
    step_ssh "Правка $REMOTE_CADDY/Caddyfile: anwar.kz → cv-site-en, редиректы старых ссылок" \
        "$(remote_caddy_patch_script)"
    CADDY_PATCH_INDEX=$((${#STEP_BODIES[@]} - 1))
    step_ssh "Проверка Caddyfile (caddy validate)" \
        "$(remote_caddy_validate_deploy_script)"
    step_ssh "Перезагрузка Caddy (caddy reload, не restart)" \
        "$(remote_caddy_reload_script)"
    step_ssh "Проверка доменов, редиректов и /api/agent/health после reload (--resolve 127.0.0.1)" \
        "$(remote_verify_domains_script)"
    step_ssh "Снятие блокировки /opt/cv-site/.deploy.lock (RUN_ID $RUN_ID)" \
        "$(remote_unlock_script deploy "$VERSION" "$RUN_ID")"
}

build_rollback_plan() {
    STEP_LABELS=()
    STEP_KINDS=()
    STEP_BODIES=()
    COMPOSE_PATCHED=0
    COMPOSE_PATCH_INDEX=-1
    CADDY_PATCHED=0
    CADDY_PATCH_INDEX=-1
    AGENT_TOUCHED=0
    AGENT_TOUCH_INDEX=-1
    LOCK_TAKEN=0
    LOCK_INDEX=-1
    AGENT_RESTORE_INDEX=-1
    AGENT_RESTORE_CODE=0
    RUN_ID="$$-$(date +%s)"

    if [[ -z $ROLLBACK_VERSION ]]; then
        if [[ $ASSUME_YES -eq 1 ]]; then
            die "не удалось определить версию бэкапов — укажите: --rollback <версия>"
        fi
        ROLLBACK_VERSION="$PLACEHOLDER_VERSION"
    fi

    # $$ в пути: staging отката не делится с параллельным запуском.
    WORK="${TMPDIR:-/tmp}/cv-site-rollback-$ROLLBACK_VERSION-$$"
    validate_work_path "$WORK"

    step_ssh "Блокировка /opt/cv-site/.deploy.lock (одна выкатка за раз, RUN_ID $RUN_ID)" \
        "$(remote_lock_script rollback "$ROLLBACK_VERSION" "$RUN_ID")"
    LOCK_INDEX=$((${#STEP_BODIES[@]} - 1))
    step_local "Скачивание бэкапов версии $ROLLBACK_VERSION и текущего Caddyfile в $WORK/rollback" \
        "$(rollback_download_script)"
    step_local "Проверка согласованности пары (tools/rollback_guard.py) до записи на сервер" \
        "python3 tools/rollback_guard.py --compose \"$WORK/rollback/docker-compose.yml\" --caddy-backup \"$WORK/rollback/Caddyfile\" --caddy-current \"$WORK/rollback/Caddyfile.current\" --agent-image \"$WORK/rollback/agent-image\""
    step_ssh "Проверка точных бэкапов, образов и снимка агента версии $ROLLBACK_VERSION (до любых изменений)" \
        "$(remote_rollback_check_script)"
    step_ssh "Страховочные копии текущих файлов и восстановление бэкапов версии $ROLLBACK_VERSION" \
        "$(remote_restore_backups_script)"
    # Сначала сайты и маршруты, потом агент: health восстановленного агента может
    # требовать английский корпус, а его отдаёт cv-site-en из откаченного compose.
    step_ssh "Проверка откаченного compose и подъём сервисов (с cv-site-en или без)" \
        "$(remote_rollback_up_script)"
    step_ssh "Проверка Caddyfile (caddy validate)" \
        "$(remote_caddy_validate_script)"
    step_ssh "Перезагрузка Caddy (caddy reload, не restart)" \
        "$(remote_caddy_reload_script)"
    step_ssh "Остановка cv-site-en, только если его нет в откаченном compose (после reload)" \
        "$(remote_stop_en_script)"
    # Soft: сбой агента не прерывает уже выполненный возврат сайтов и маршрутов.
    step_ssh_soft "Восстановление агента из снимка agent-image.bak-$ROLLBACK_VERSION (soft: сбой не прерывает откат сайтов)" \
        "$(remote_agent_restore_script "$ROLLBACK_VERSION")"
    AGENT_RESTORE_INDEX=$((${#STEP_BODIES[@]} - 1))
    step_ssh "Проверка доменов, языка страницы, образов контейнеров и health через --resolve 127.0.0.1" \
        "$(remote_verify_rollback_script)"
    step_ssh "Снятие блокировки /opt/cv-site/.deploy.lock (RUN_ID $RUN_ID)" \
        "$(remote_unlock_script rollback "$ROLLBACK_VERSION" "$RUN_ID")"
}

print_deploy_header() {
    local -a ru_items=( "${RU_FILES[@]}" )
    local -a en_items=( "${EN_FILES[@]}" )
    local f

    while IFS= read -r f; do
        ru_items+=("$f")
    done < <(ru_glob_files 'og-image*.png')
    while IFS= read -r f; do
        ru_items+=("$f")
    done < <(glob_matches 'favicon*')
    while IFS= read -r f; do
        en_items+=("$f")
    done < <(glob_matches 'favicon*')

    printf 'План выкатки cv-site, версия %s\n\n' "$VERSION"
    printf '  сервер:     %s\n' "$SERVER"
    printf '  ключ:       %s\n' "$SSH_KEY"
    printf '  каталог:    %s\n' "$REMOTE_CV"
    printf '  русский:    %s/releases/%s/site → образ cv-site:%s\n' \
        "$REMOTE_CV" "$VERSION" "$VERSION"
    printf '  английский: %s/releases/%s-en/site → образ cv-site-en:%s\n' \
        "$REMOTE_CV" "$VERSION" "$VERSION"
    printf '  Caddy:      %s/Caddyfile → контейнер %s\n' "$REMOTE_CADDY" "$CADDY_CONTAINER"
    printf '  staging:    %s (создаётся при выкатке, удаляется после)\n' "$WORK"
    printf '\n'
    printf '  русский релиз:    %s + %s/\n' \
        "$(join_words "${ru_items[@]}")" "$(join_words "${RU_DIRS[@]}")"
    printf '  английский релиз: %s → index.html, %s → robots.txt, %s → sitemap.xml; %s + %s/\n' \
        "${EN_SOURCES[0]}" "${EN_SOURCES[1]}" "${EN_SOURCES[2]}" \
        "$(join_words "${en_items[@]}")" "$(join_words "${EN_DIRS[@]}")"
}

print_rollback_header() {
    printf 'План отката cv-site\n\n'
    printf '  сервер:  %s\n' "$SERVER"
    if [[ $ROLLBACK_VERSION == "$PLACEHOLDER_VERSION" ]]; then
        printf '  версия:  не определена (на сервере нет пары бэкапов) — укажите --rollback <версия>\n'
    else
        printf '  версия:  %s\n' "$ROLLBACK_VERSION"
    fi
    printf '  compose: %s/docker-compose.yml.bak-%s\n' "$REMOTE_CV" "$ROLLBACK_VERSION"
    printf '  Caddy:   %s/Caddyfile.bak-%s\n' "$REMOTE_CADDY" "$ROLLBACK_VERSION"
    printf '  агент:   %s/agent-image.bak-%s (тег cv-agent:pre-%s), agent/server.py.bak-%s, agent.env.bak-%s\n' \
        "$REMOTE_CV" "$ROLLBACK_VERSION" "$ROLLBACK_VERSION" "$ROLLBACK_VERSION" "$ROLLBACK_VERSION"
    printf '\n  шаги: взять блокировку → скачать бэкапы локально и проверить пару rollback_guard.py →\n'
    printf '        проверить бэкапы и образы на сервере → страховочные копии и возврат бэкапов →\n'
    printf '        поднять сайты из бэкапа → validate и reload Caddy → остановить cv-site-en, только если его нет в бэкапе →\n'
    printf '        мягко восстановить агента (сбой не прерывает сайты; статус в agent-restore.status) →\n'
    printf '        проверить домены, язык EN, образы контейнеров и health (--resolve) → снять блокировку\n'
}

print_plan() {
    local total=${#STEP_BODIES[@]} i n line
    if [[ $MODE == rollback ]]; then
        print_rollback_header
    else
        print_deploy_header
    fi

    for i in "${!STEP_BODIES[@]}"; do
        n=$((i + 1))
        printf '\n[%d/%d] %s\n' "$n" "$total" "${STEP_LABELS[$i]}"
        case "${STEP_KINDS[$i]}" in
            local)
                printf '  $ %s\n' "${STEP_BODIES[$i]}"
                ;;
            ssh | ssh_soft)
                printf "  $ ssh %s bash -s <<'REMOTE'\n" "$SERVER"
                while IFS= read -r line; do
                    printf '  | %s\n' "$line"
                done <<<"${STEP_BODIES[$i]}"
                printf '  REMOTE\n'
                ;;
        esac
    done
}

execute_plan() {
    local i kind soft_code
    for i in "${!STEP_BODIES[@]}"; do
        kind="${STEP_KINDS[$i]}"
        CURRENT_STEP="${STEP_LABELS[$i]}"
        # Compose и Caddyfile считаются возможно изменёнными уже на входе в шаг:
        # если шаг сорвётся после записи файла, on_error всё равно вернёт бэкап.
        # Так же и агент: флаг ставится перед rsync agent/server.py — первым
        # изменением агента, а не перед сборкой.
        if [[ $MODE == deploy ]]; then
            if [[ $i -eq $COMPOSE_PATCH_INDEX ]]; then
                COMPOSE_PATCHED=1
            fi
            if [[ $i -eq $CADDY_PATCH_INDEX ]]; then
                CADDY_PATCHED=1
            fi
            if [[ $i -eq $AGENT_TOUCH_INDEX ]]; then
                AGENT_TOUCHED=1
            fi
        fi
        printf '\n=== [%d/%d] %s ===\n' \
            "$((i + 1))" "${#STEP_BODIES[@]}" "${STEP_LABELS[$i]}"
        case "$kind" in
            local)
                printf '$ %s\n' "${STEP_BODIES[$i]}"
                bash -euo pipefail -c "${STEP_BODIES[$i]}"
                ;;
            ssh)
                printf "ssh %s bash -s\n" "$SERVER"
                ssh "${SSH_OPTS[@]}" "$SERVER" 'bash -s' <<<"${STEP_BODIES[$i]}"
                ;;
            ssh_soft)
                # Код soft-шага не должен уйти в ERR-ловушку: команда стоит
                # в условии if, поэтому set -e и on_error её не видят.
                printf "ssh %s bash -s (soft)\n" "$SERVER"
                soft_code=0
                if ssh "${SSH_OPTS[@]}" "$SERVER" 'bash -s' <<<"${STEP_BODIES[$i]}"; then
                    soft_code=0
                else
                    soft_code=$?
                fi
                if [[ $i -eq $AGENT_RESTORE_INDEX ]]; then
                    AGENT_RESTORE_CODE=$soft_code
                fi
                if [[ $soft_code -ne 0 ]]; then
                    printf 'soft-шаг завершился с кодом %d — план продолжен\n' "$soft_code" >&2
                fi
                ;;
            *)
                die "неизвестный вид шага: $kind"
                ;;
        esac
        # Флаг ставится только после успешного шага: on_error снимает лок,
        # лишь если он действительно наш.
        if [[ $i -eq $LOCK_INDEX && $LOCK_TAKEN -eq 0 ]]; then
            LOCK_TAKEN=1
        fi
    done
}

on_error() {
    local code=$? lock_version
    set +e
    printf '\nШаг прерван (код %d): %s\n' "$code" "$CURRENT_STEP" >&2
    printf 'Состояние сервера может быть промежуточным.\n' >&2

    if [[ $MODE == deploy ]]; then
        if [[ $COMPOSE_PATCHED -eq 1 ]]; then
            printf 'Возвращаю docker-compose.yml из бэкапа %s…\n' \
                "docker-compose.yml.bak-$VERSION" >&2
            if ssh "${SSH_OPTS[@]}" "$SERVER" 'bash -s' \
                <<<"$(remote_emergency_compose_restore_script)"; then
                printf 'docker-compose.yml восстановлен из точного бэкапа.\n' >&2
                # Возврат файла без подъёма контейнеров оставил бы сайты на новых
                # образах; поднимаем старые, пока Caddy ещё не переключён обратно.
                printf 'Поднимаю старые сайты из восстановленного compose…\n' >&2
                if ssh "${SSH_OPTS[@]}" "$SERVER" 'bash -s' \
                    <<<"$(remote_rollback_up_script)"; then
                    printf 'Старые сайты подняты из docker-compose.yml.bak-%s.\n' "$VERSION" >&2
                else
                    printf 'Не удалось поднять старые сайты: docker compose up -d по docker-compose.yml.bak-%s.\n' \
                        "$VERSION" >&2
                fi
            else
                printf 'Не удалось вернуть docker-compose.yml автоматически: верните вручную из %s.\n' \
                    "docker-compose.yml.bak-$VERSION" >&2
            fi
        fi
        if [[ $CADDY_PATCHED -eq 1 ]]; then
            printf 'Возвращаю Caddyfile из бэкапа %s и перезагружаю Caddy…\n' \
                "Caddyfile.bak-$VERSION" >&2
            if ssh "${SSH_OPTS[@]}" "$SERVER" 'bash -s' \
                <<<"$(remote_emergency_caddy_restore_script)"; then
                printf 'Caddyfile восстановлен; reload — best effort, см. вывод шага.\n' >&2
            else
                printf 'Не удалось вернуть Caddyfile автоматически: верните вручную из %s.\n' \
                    "/opt/mercurius/Caddyfile.bak-$VERSION" >&2
            fi
        fi
        if [[ $AGENT_TOUCHED -eq 1 ]]; then
            # Soft: сбой агента не должен отменять уже возвращённые сайты и маршруты.
            printf 'Мягко восстанавливаю агента из снимка agent-image.bak-%s (сбой не прервёт возврат сайтов)…\n' \
                "$VERSION" >&2
            if ssh "${SSH_OPTS[@]}" "$SERVER" 'bash -s' \
                <<<"$(remote_agent_restore_script "$VERSION")"; then
                printf 'Агент восстановлен; статус записан в /opt/cv-site/agent-restore.status.\n' >&2
            else
                printf 'Агент НЕ восстановлен (см. /opt/cv-site/agent-restore.status); сайты и маршруты возвращены.\n' >&2
                printf 'Полный откат с повтором агента: bash tools/deploy.sh --rollback %s --yes\n' "$VERSION" >&2
            fi
        else
            printf 'Агент не менялся — восстановление не требуется.\n' >&2
        fi
        printf 'Откат к состоянию до выкатки: bash tools/deploy.sh --rollback %s --yes\n' \
            "$VERSION" >&2
    else
        printf 'Бэкапы не удалены; повторить откат: bash tools/deploy.sh --rollback %s --yes\n' \
            "$ROLLBACK_VERSION" >&2
    fi

    if [[ $LOCK_TAKEN -eq 1 ]]; then
        lock_version="$VERSION"
        if [[ $MODE == rollback ]]; then
            lock_version="$ROLLBACK_VERSION"
        fi
        printf 'Снимаю блокировку %s/.deploy.lock (владелец %s %s, RUN_ID %s)…\n' \
            "$REMOTE_CV" "$MODE" "$lock_version" "$RUN_ID" >&2
        if ! ssh "${SSH_OPTS[@]}" "$SERVER" 'bash -s' \
            <<<"$(remote_unlock_script "$MODE" "$lock_version" "$RUN_ID")"; then
            printf 'Не удалось снять блокировку: rm -rf %s/.deploy.lock\n' "$REMOTE_CV" >&2
        fi
        LOCK_TAKEN=0
    fi

    # Без явного exit ERR-ловушка, вернув 0, подавляет set -e и план продолжается.
    exit "$code"
}

# --- Разбор аргументов ----------------------------------------------------

parse_args() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --check | --dry-run | --deploy)
                if [[ -n $MODE ]]; then
                    die "режим уже указан: --$MODE"
                fi
                MODE="${1#--}"
                shift
                ;;
            --rollback)
                if [[ -n $MODE ]]; then
                    die "режим уже указан: --$MODE"
                fi
                MODE="rollback"
                shift
                ;;
            --yes | -y)
                ASSUME_YES=1
                shift
                ;;
            -h | --help)
                usage
                exit 0
                ;;
            -*)
                usage >&2
                die "неизвестный флаг: $1"
                ;;
            *)
                if [[ $MODE == rollback && -z $ROLLBACK_VERSION_ARG ]]; then
                    if ! valid_version "$1"; then
                        die "недопустимая версия отката: '$1' (ожидается YYYYMMDD-HHMM)"
                    fi
                    ROLLBACK_VERSION_ARG="$1"
                    shift
                else
                    usage >&2
                    die "лишний аргумент: $1"
                fi
                ;;
        esac
    done

    if [[ -z $MODE ]]; then
        usage >&2
        die "укажите режим: --check, --dry-run, --deploy или --rollback"
    fi
}

# --- Точка входа ----------------------------------------------------------

main() {
    parse_args "$@"
    validate_ssh_key

    case "$MODE" in
        check)
            if run_check; then
                exit 0
            fi
            exit 1
            ;;
        dry-run)
            run_check
            VERSION=$(date +%Y%m%d-%H%M)
            build_deploy_plan
            print_plan
            printf '\nНичего не выполнено: это план. Выкатка — bash tools/deploy.sh --deploy --yes\n'
            exit 0
            ;;
        deploy)
            run_check
            VERSION=$(date +%Y%m%d-%H%M)
            build_deploy_plan
            if [[ $ASSUME_YES -ne 1 ]]; then
                print_plan
                printf '\nНичего не выполнено. Повторите с --yes: bash tools/deploy.sh --deploy --yes\n'
                exit 0
            fi
            prepare_releases
            trap on_error ERR
            execute_plan
            trap - ERR
            printf '\nВыкатка версии %s завершена: домены, редиректы и агент проверены, блокировка снята.\n' "$VERSION"
            printf 'Откат: bash tools/deploy.sh --rollback %s --yes\n' "$VERSION"
            exit 0
            ;;
        rollback)
            command -v python3 >/dev/null 2>&1 || die "нет python3 — нужен tools/rollback_guard.py"
            resolve_rollback_version
            build_rollback_plan
            if [[ $ASSUME_YES -ne 1 ]]; then
                print_plan
                printf '\nНичего не выполнено. Повторите с --yes: bash tools/deploy.sh --rollback %s --yes\n' \
                    "$ROLLBACK_VERSION"
                exit 0
            fi
            trap on_error ERR
            execute_plan
            trap - ERR
            # Статус читается отдельным read-only ssh: лок уже снят, изменений нет.
            agent_status=$(ssh "${SSH_OPTS[@]}" "$SERVER" 'bash -s' \
                <<<"$(remote_agent_status_script)" 2>/dev/null || true)
            case "$WORK" in
                */cv-site-rollback-*) rm -rf "$WORK" ;;
            esac
            if [[ $AGENT_RESTORE_CODE -ne 0 ]]; then
                printf '\nОткат завершён частично: сайты и маршруты восстановлены и проверены, агент — %s.\n' \
                    "${agent_status:-НЕ восстановлен (статус не прочитан)}" >&2
                printf 'Агент не восстановлен: смотрите /opt/cv-site/agent-restore.status и шаг восстановления.\n' >&2
                exit 1
            fi
            if [[ $agent_status == "ok none" ]]; then
                printf '\nОткат версии %s завершён: сайты и маршруты восстановлены; агента в откаченном compose нет.\n' \
                    "$ROLLBACK_VERSION"
                exit 0
            fi
            printf '\nОткат версии %s завершён: сайты и маршруты восстановлены, агент восстановлен.\n' \
                "$ROLLBACK_VERSION"
            exit 0
            ;;
    esac
}

# Запуск только при прямом вызове: так скрипт можно source-ить в тестах.
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
