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
#   /opt/mercurius/Caddyfile              конфиг контейнера mercurius-caddy
#
# Правка compose и Caddy валит все сайты на сервере, поэтому: резервные копии,
# `docker compose config`, `caddy validate` и только затем `caddy reload`
# (reload, не restart: на этом Caddy висят n8n, anvart.ru и релеи).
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
RSYNC_RSH="ssh -i $SSH_KEY -o BatchMode=yes -o ConnectTimeout=15"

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
    for f in "${RU_FILES[@]}" "${EN_FILES[@]}" "${EN_SOURCES[@]}"; do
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
cp -p docker-compose.yml "docker-compose.yml.bak-$version"
cp -p /opt/mercurius/Caddyfile "/opt/mercurius/Caddyfile.bak-$version"
mkdir -p "releases/$version/site" "releases/$version-en/site"
echo "бэкапы: docker-compose.yml.bak-$version, /opt/mercurius/Caddyfile.bak-$version"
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

remote_agent_build_script() {
    cat <<'REMOTE'
set -euo pipefail
cd /opt/cv-site
docker compose build cv-agent
REMOTE
}

remote_agent_up_script() {
    cat <<'REMOTE'
set -euo pipefail
cd /opt/cv-site
docker compose --profile agent up -d cv-agent
docker compose ps cv-agent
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
# Агент сначала собирает оба корпуса и только потом слушает порт: ждём до 60 с.
health=""
for _ in $(seq 1 30); do
    health=$(docker exec cv-agent python3 -c "import urllib.request;print(urllib.request.urlopen('http://127.0.0.1:8080/api/agent/health',timeout=5).read().decode())" 2>/dev/null || true)
    if [ -n "$health" ]; then
        break
    fi
    sleep 2
done
if [ -z "$health" ]; then
    echo "cv-agent не ответил на /api/agent/health за 60 с" >&2
    docker logs --tail 30 cv-agent >&2 2>/dev/null || true
    exit 1
fi
# Требование — "ok": true и непустой русский корпус; без английского только предупреждение.
printf '%s' "$health" | python3 -c '
import json
import sys

try:
    data = json.load(sys.stdin)
except ValueError:
    print("health: ответ не разобран как JSON", file=sys.stderr)
    raise SystemExit(1)
ru = data.get("ru") or {}
en = data.get("en") or {}
if data.get("ok") is not True or not ru.get("corpus") or not ru.get("chars"):
    print("health: ok != true или русский корпус пуст: " + str(data), file=sys.stderr)
    raise SystemExit(1)
print("health: ok, ru=" + str(ru.get("corpus")) + ", en=" + str(en.get("corpus") or "нет"))
if not en.get("corpus"):
    print("предупреждение: английский корпус не собран — EN-ответы пойдут по-русски", file=sys.stderr)
'
echo "cv-agent запущен, health в порядке"
REMOTE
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
if "reverse_proxy cv-site-en:80" in text:
    print("Caddyfile уже направляет anwar.kz на cv-site-en — правка не нужна")
    raise SystemExit(0)

lines = text.splitlines(keepends=True)
start = next(
    (
        i
        for i, line in enumerate(lines)
        if re.match(r"^anwar\.kz,\s*www\.anwar\.kz,\s*cv\.anwar\.kz\s*\{\s*$", line)
    ),
    None,
)
if start is None:
    raise SystemExit(
        "в Caddyfile нет блока 'anwar.kz, www.anwar.kz, cv.anwar.kz { ... }'"
    )

depth = 0
end = start
while end < len(lines):
    depth += lines[end].count("{") - lines[end].count("}")
    end += 1
    if depth == 0:
        break
if depth != 0:
    raise SystemExit("блок anwar.kz не закрыт — Caddyfile не изменён")

new_block = (
    "anwar.kz, www.anwar.kz {\n"
    "    handle /api/agent* {\n"
    "        reverse_proxy cv-agent:8080\n"
    "    }\n"
    "    handle {\n"
    "        reverse_proxy cv-site-en:80\n"
    "    }\n"
    "}\n"
    "\n"
    "cv.anwar.kz {\n"
    "    redir https://anwar.kz{uri} permanent\n"
    "}\n"
)
lines[start:end] = [new_block]

# Caddyfile смонтирован в контейнер отдельным файлом: замена inode (rename)
# оставила бы контейнер со старой версией. Сначала пишем текст рядом и
# валидируем его через stdin, и только потом копируем на место (in-place).
new_path = path.with_name(path.name + ".new")
new_path.write_text("".join(lines), encoding="utf-8")
stat = path.stat()
os.chmod(new_path, stat.st_mode & 0o777)
os.chown(new_path, stat.st_uid, stat.st_gid)
print("новый Caddyfile подготовлен: " + str(new_path))
PY

if [ ! -f /opt/mercurius/Caddyfile.new ]; then
    echo "Caddyfile уже направляет anwar.kz на cv-site-en — правка не нужна"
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
    cp -p "/opt/mercurius/Caddyfile.bak-__VERSION__" /opt/mercurius/Caddyfile
    echo "запись Caddyfile сорвалась — восстановлен бэкап Caddyfile.bak-__VERSION__" >&2
    exit 1
fi
rm -f /opt/mercurius/Caddyfile.new
echo "Caddyfile обновлён: anwar.kz → cv-site-en, cv.anwar.kz → редирект на anwar.kz"
REMOTE
)
    printf '%s\n' "${script//__VERSION__/$VERSION}"
}

remote_caddy_validate_deploy_script() {
    local script
    script=$(cat <<'REMOTE'
set -euo pipefail
if ! docker exec mercurius-caddy caddy validate --config /etc/caddy/Caddyfile; then
    cp -p "/opt/mercurius/Caddyfile.bak-__VERSION__" /opt/mercurius/Caddyfile
    echo "Caddyfile не прошёл validate — возвращён бэкап Caddyfile.bak-__VERSION__; reload не выполнялся" >&2
    exit 1
fi
echo "caddy validate: ok"
REMOTE
)
    printf '%s\n' "${script//__VERSION__/$VERSION}"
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
cp -p "$compose_backup" docker-compose.yml
cp -p "$caddy_backup" /opt/mercurius/Caddyfile
echo "восстановлены точные бэкапы версии __VERSION__"
REMOTE
)
    printf '%s\n' "${script//__VERSION__/$ROLLBACK_VERSION}"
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
# английскую страницу (200), при откате первого деплоя — возврат редиректа (301).
remote_verify_rollback_script() {
    cat <<'REMOTE'
set -euo pipefail
cd /opt/cv-site
ru_code=$(curl -sS -o /dev/null -w '%{http_code}' --max-time 15 https://cv.anvart.ru/)
echo "https://cv.anvart.ru/ → $ru_code"
if [ "$ru_code" != "200" ]; then
    echo "cv.anvart.ru отвечает $ru_code — ожидался 200" >&2
    exit 1
fi

if grep -q 'reverse_proxy cv-site-en:80' /opt/mercurius/Caddyfile; then
    anwar=$(curl -sS -o /dev/null -w '%{http_code} %{content_type}' --max-time 15 https://anwar.kz/)
    echo "https://anwar.kz/ → $anwar"
    case "$anwar" in
        200\ text/html*) ;;
        *)
            echo "anwar.kz не отдаёт английскую страницу: $anwar" >&2
            exit 1
            ;;
    esac
    echo "откат контента подтверждён: anwar.kz отдаёт английскую страницу"
else
    anwar_code=$(curl -sS -o /dev/null -w '%{http_code}' --max-time 15 https://anwar.kz/)
    anwar_location=$(curl -sS -o /dev/null -w '%{redirect_url}' --max-time 15 https://anwar.kz/)
    echo "https://anwar.kz/ → $anwar_code $anwar_location"
    if [ "$anwar_code" != "301" ]; then
        echo "anwar.kz не редиректит: ожидался 301" >&2
        exit 1
    fi
    case "$anwar_location" in
        https://cv.anvart.ru*) ;;
        *)
            echo "anwar.kz редиректит не туда: $anwar_location" >&2
            exit 1
            ;;
    esac
    echo "откат первого деплоя подтверждён: anwar.kz снова редиректит на cv.anvart.ru"
fi
REMOTE
}

# Аварийное восстановление compose из бэкапа: вызывается из on_error после
# любого сбоя после удачного патча, чтобы файл не указывал на несобранный образ.
remote_emergency_compose_restore_script() {
    local script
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

build_deploy_plan() {
    STEP_LABELS=()
    STEP_KINDS=()
    STEP_BODIES=()
    COMPOSE_PATCHED=0
    COMPOSE_PATCH_INDEX=-1

    WORK="${TMPDIR:-/tmp}/cv-site-deploy-$VERSION"
    RU_STAGE="$WORK/site"
    EN_STAGE="$WORK/en/site"

    step_ssh "Резервные копии docker-compose.yml и Caddyfile, каталоги релиза" \
        "$(remote_backup_script)"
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
    step_local "Обновление agent/server.py" \
        "rsync -az -e \"$RSYNC_RSH\" agent/server.py \"$SERVER:$REMOTE_CV/agent/server.py\""
    step_ssh "SITE_URL_EN=http://cv-site-en/ в agent.env (если его там нет)" \
        "$(remote_agent_env_script)"
    step_ssh "Пересборка образа cv-agent" \
        "$(remote_agent_build_script)"
    step_ssh "Подъём cv-agent (профиль agent)" \
        "$(remote_agent_up_script)"
    step_ssh "Правка $REMOTE_CADDY/Caddyfile: anwar.kz → cv-site-en, cv.anwar.kz → редирект" \
        "$(remote_caddy_patch_script)"
    step_ssh "Проверка Caddyfile (caddy validate)" \
        "$(remote_caddy_validate_deploy_script)"
    step_ssh "Перезагрузка Caddy (caddy reload, не restart)" \
        "$(remote_caddy_reload_script)"
}

build_rollback_plan() {
    STEP_LABELS=()
    STEP_KINDS=()
    STEP_BODIES=()
    COMPOSE_PATCHED=0
    COMPOSE_PATCH_INDEX=-1

    if [[ -z $ROLLBACK_VERSION ]]; then
        if [[ $ASSUME_YES -eq 1 ]]; then
            die "не удалось определить версию бэкапов — укажите: --rollback <версия>"
        fi
        ROLLBACK_VERSION="$PLACEHOLDER_VERSION"
    fi

    step_ssh "Проверка точных бэкапов версии $ROLLBACK_VERSION (до любых изменений)" \
        "$(remote_rollback_check_script)"
    step_ssh "Восстановление docker-compose.yml и Caddyfile из бэкапов версии $ROLLBACK_VERSION" \
        "$(remote_restore_backups_script)"
    step_ssh "Проверка откаченного compose и подъём сервисов (с cv-site-en или без)" \
        "$(remote_rollback_up_script)"
    step_ssh "Проверка Caddyfile (caddy validate)" \
        "$(remote_caddy_validate_script)"
    step_ssh "Перезагрузка Caddy (caddy reload, не restart)" \
        "$(remote_caddy_reload_script)"
    step_ssh "Остановка cv-site-en, только если его нет в откаченном compose (после reload)" \
        "$(remote_stop_en_script)"
    step_ssh "Проверка доменов: EN-состояние — 200, откат первого деплоя — 301" \
        "$(remote_verify_rollback_script)"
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
    printf '\n  шаги: проверить бэкапы → вернуть точные бэкапы → поднять сервисы из бэкапа →\n'
    printf '        validate и reload Caddy → остановить cv-site-en, только если его нет в бэкапе →\n'
    printf '        проверить домены: EN-состояние — 200, откат первого деплоя — 301\n'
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
            ssh)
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
    local i kind
    for i in "${!STEP_BODIES[@]}"; do
        kind="${STEP_KINDS[$i]}"
        CURRENT_STEP="${STEP_LABELS[$i]}"
        # Compose считается возможно пропатченным уже на входе в шаг: если шаг
        # сорвётся после записи файла, on_error всё равно вернёт точный бэкап.
        if [[ $MODE == deploy && $i -eq $COMPOSE_PATCH_INDEX ]]; then
            COMPOSE_PATCHED=1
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
            *)
                die "неизвестный вид шага: $kind"
                ;;
        esac
    done
}

on_error() {
    local code=$?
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
            else
                printf 'Не удалось вернуть docker-compose.yml автоматически: верните вручную из %s.\n' \
                    "docker-compose.yml.bak-$VERSION" >&2
            fi
        fi
        printf 'Откат к состоянию до выкатки: bash tools/deploy.sh --rollback %s --yes\n' \
            "$VERSION" >&2
    else
        printf 'Бэкапы не удалены; повторить откат: bash tools/deploy.sh --rollback %s --yes\n' \
            "$ROLLBACK_VERSION" >&2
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
            printf '\nВыкатка версии %s завершена.\n' "$VERSION"
            printf 'Проверки доменов, ассетов и агента — Task 10.\n'
            printf 'Откат: bash tools/deploy.sh --rollback %s --yes\n' "$VERSION"
            exit 0
            ;;
        rollback)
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
            printf '\nОткат версии %s завершён.\n' "$ROLLBACK_VERSION"
            exit 0
            ;;
    esac
}

# Запуск только при прямом вызове: так скрипт можно source-ить в тестах.
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
