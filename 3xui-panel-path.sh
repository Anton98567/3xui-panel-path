#!/usr/bin/env bash
#
# 3xui-panel-path — смена секретного пути веб-панели 3X-UI (webBasePath)
# с автоматической синхронизацией nginx и systemd-юнитов.
#
# Решаемая проблема: при смене «Секретного URI-пути» в настройках панели
# nginx продолжает проксировать СТАРЫЙ путь -> новый адрес отдаёт 404,
# старый тоже 404, доступ к панели теряется. Скрипт меняет путь в панели
# И во всех конфигах (nginx location, bot-map, PANEL_PATH в systemd) одной
# командой: с бэкапом, проверкой синтаксиса nginx и проверкой результата.
#
# Использование:
#   3xui-panel-path.sh show                 показать текущий путь и где он прописан
#   3xui-panel-path.sh change [новый_путь]  сменить путь (без аргумента — сгенерировать случайный)
#   3xui-panel-path.sh fix [старый_путь]    путь УЖЕ изменён в панели — починить конфиги
#   3xui-panel-path.sh restore [метка]      откатить изменения из бэкапа (по умолчанию — последний)
#
# Флаги:
#   --dry-run    показать, что будет изменено, ничего не меняя
#   --yes        без интерактивных подтверждений
#
# Требования: root, Linux, systemd, nginx, 3X-UI (x-ui). Проверено на 3X-UI
# с SQLite-базой /etc/x-ui/x-ui.db и CLI /usr/local/x-ui/x-ui.
#
# Примеры:
#   3xui-panel-path.sh change                     # случайный путь, всё синхронизировано
#   3xui-panel-path.sh change /Q7-wRt4-Yu8iO-2P/  # заданный путь
#   3xui-panel-path.sh fix /my-3x-panel/          # панель уже на новом пути, чиним nginx
#   3xui-panel-path.sh change --dry-run           # только посмотреть, что поменяется
#
set -euo pipefail

VERSION="1.0.0"

# ---------- настройки (переопределяются переменными окружения) ----------
NGINX_DIR="${NGINX_DIR:-/etc/nginx}"
SYSTEMD_DIR="${SYSTEMD_DIR:-/etc/systemd/system}"
BACKUP_ROOT="${BACKUP_ROOT:-/root/3xui-panel-path-backups}"
XUI_DB="${XUI_DB:-/etc/x-ui/x-ui.db}"
XUI_BIN="${XUI_BIN:-/usr/local/x-ui/x-ui}"

# ---------- вывод ----------
c_red=$'\033[31m'; c_grn=$'\033[32m'; c_yel=$'\033[33m'; c_off=$'\033[0m'
info()  { echo "${c_grn}[i]${c_off} $*"; }
warn()  { echo "${c_yel}[!]${c_off} $*"; }
err()   { echo "${c_red}[x]${c_off} $*" >&2; }
die()   { err "$*"; exit 1; }

usage() {
    awk 'NR>1 { if (/^set -euo/) exit; sub(/^# ?/, ""); print }' "$0"
    exit "${1:-0}"
}

# ---------- аргументы ----------
DRY_RUN=0
ASSUME_YES=0
ARGS=()
for a in "$@"; do
    case "$a" in
        --dry-run|-n) DRY_RUN=1 ;;
        --yes|-y)     ASSUME_YES=1 ;;
        --help|-h)    usage 0 ;;
        --version)    echo "3xui-panel-path v${VERSION}"; exit 0 ;;
        -*)           die "неизвестный флаг: $a (см. --help)" ;;
        *)            ARGS+=("$a") ;;
    esac
done
CMD="${ARGS[0]:-}"
ARG1="${ARGS[1]:-}"

# ---------- проверки окружения ----------
[[ $EUID -eq 0 ]] || die "нужен root (sudo)."
command -v nginx >/dev/null 2>&1 || die "nginx не найден — скрипт рассчитан на серверы с nginx."
command -v systemctl >/dev/null 2>&1 || die "systemd не найден (systemctl отсутствует)."
[[ -d "$NGINX_DIR" ]] || die "нет каталога $NGINX_DIR (переопределите NGINX_DIR)."

# ---------- вспомогательные функции ----------

# нормализация пути: обязательно /спереди/ и /сзади/
norm_path() {
    local p="$1"
    [[ "$p" == /* ]] || p="/$p"
    [[ "$p" == */ ]] || p="$p/"
    printf '%s' "$p"
}

# валидация пути (буквы/цифры/_/-, сегменты через /)
valid_path() {
    local p="$1"
    [[ "$p" =~ ^/[A-Za-z0-9_-]+(/[A-Za-z0-9_-]+)*/?$ ]] || return 1
    [[ "$p" != "/" && "$p" != "//" ]] || return 1
    [[ "$p" != *..* ]] || return 1
    return 0
}

# случайный путь вида /X4-rRCuU-ETtHn-5C-He65/
rand_path() {
    local segs=() n s
    local sizes=(2 5 5 2 4)
    for n in "${sizes[@]}"; do
        # || true: под pipefail tr получает SIGPIPE от head — это нормально
        s=$(head -c 256 /dev/urandom | base64 | tr -dc 'A-Za-z0-9' | head -c "$n" || true)
        [[ ${#s} -ge $n ]] || die "не удалось сгенерировать случайный путь (нет энтропии?)."
        segs+=("$s")
    done
    printf '/%s-%s-%s-%s-%s/' "${segs[@]}"
}

# экранирование для sed: всё, кроме [A-Za-z0-9_/-], экранируем обратным слэшем
re_escape()   { printf '%s' "$1" | sed 's/[^A-Za-z0-9_/-]/\\&/g'; }
re_escape_r() { printf '%s' "$1" | sed 's/[^A-Za-z0-9_/-]/\\&/g'; }

# переносимый sed -i (GNU vs BSD/macOS)
if sed --version >/dev/null 2>&1; then
    sed_i() { sed -i -E "$@"; }
else
    sed_i() { sed -i '' -E "$@"; }
fi

# значение настройки панели (предпочтительно CLI, fallback — sqlite3)
get_setting() {
    local key="$1" out=""
    if [[ -x "$XUI_BIN" ]]; then
        out=$("$XUI_BIN" setting -show 2>/dev/null | sed -n "s/^${key}:[[:space:]]*//p" | head -1 || true)
    fi
    if [[ -z "$out" && -f "$XUI_DB" ]] && command -v sqlite3 >/dev/null 2>&1; then
        out=$(sqlite3 "$XUI_DB" "SELECT value FROM settings WHERE key='${key}' LIMIT 1;" 2>/dev/null || true)
    fi
    printf '%s' "$out"
}

# запись webBasePath в панель
set_panel_path() {
    local p="$1"
    if [[ -x "$XUI_BIN" ]]; then
        "$XUI_BIN" setting -webBasePath "$p" >/dev/null 2>&1 && return 0
    fi
    if [[ -f "$XUI_DB" ]] && command -v sqlite3 >/dev/null 2>&1; then
        sqlite3 "$XUI_DB" "UPDATE settings SET value='${p}' WHERE key='webBasePath';" \
            && { warn "webBasePath записан напрямую в $XUI_DB (CLI недоступен)."; return 0; }
    fi
    return 1
}

# имя systemd-юнита панели
xui_service() {
    local s
    for s in x-ui 3x-ui xui; do
        systemctl list-unit-files "${s}.service" 2>/dev/null | grep -q "^${s}\.service" && { printf '%s' "$s"; return 0; }
    done
    # запасной вариант — поиск по юнитам
    s=$(systemctl list-units --type=service --all --no-legend 2>/dev/null \
        | awk '{print $1}' | grep -E '^(x-ui|3x-ui|xui)\.service$' | head -1 || true)
    printf '%s' "${s%.service}"
}

# файлы, где встречается путь (бэкапы и мусор пропускаем)
find_refs() {
    local needle="$1"
    grep -rlF -- "$needle" "$NGINX_DIR" "$SYSTEMD_DIR" 2>/dev/null \
        | grep -Ev '\.(bak|old|save|orig|dist)([-.~0-9]*)$|~$' || true
}

# замена пути в одном файле: base_old/ -> base_new/ и base_old<граница> -> base_new<граница>
replace_in_file() {
    local file="$1" oldb="$2" newb="$3"
    local ep
    ep=$(re_escape "$oldb")
    sed_i \
        -e "s|${ep}/|${newb}/|g" \
        -e "s|${ep}([^A-Za-z0-9_-])|${newb}\\1|g" \
        -e "s|${ep}\$|${newb}|g" \
        "$file"
}

# бэкап файлов + манифеста
backup_files() {
    local tag="$1"; shift
    local stamp dir f
    stamp=$(date +%Y%m%d-%H%M%S)
    dir="${BACKUP_ROOT}/${stamp}-${tag}"
    mkdir -p "$dir/files"
    for f in "$@"; do
        mkdir -p "$dir/files$(dirname "$f")"
        cp -a "$f" "$dir/files$f"
    done
    printf '%s' "$dir"
}

manifest_write() {
    local dir="$1" key="$2" value="$3"
    printf '%s=%s\n' "$key" "$value" >> "$dir/MANIFEST"
}

nginx_test_reload() {
    if nginx -t 2>/dev/null; then
        systemctl reload nginx
        return 0
    fi
    return 1
}

restart_units_for_files() {
    # перезапускаем юниты, чьи файлы менялись (кроме nginx — его reload'им отдельно)
    local f unit
    local -A units=()
    for f in "$@"; do
        case "$f" in
            *.service)
                unit=$(basename "$f" .service)
                [[ "$unit" == "nginx" ]] && continue
                units["$unit"]=1 ;;
        esac
    done
    [[ ${#units[@]} -eq 0 ]] && return 0
    [[ $DRY_RUN -eq 1 ]] || systemctl daemon-reload
    for unit in "${!units[@]}"; do
        if systemctl is-active --quiet "$unit" 2>/dev/null; then
            info "рестарт юнита: $unit"
            [[ $DRY_RUN -eq 1 ]] || systemctl restart "$unit" || warn "не удалось перезапустить $unit"
        fi
    done
}

# curl-проверка адреса; печатает код ответа (с несколькими попытками)
http_code() {
    local url="$1" tries="${2:-1}" code i
    for ((i=1; i<=tries; i++)); do
        code=$(curl -sk -o /dev/null -m 15 -w '%{http_code}' "$url" 2>/dev/null) || code="000"
        [[ "$code" != "000" ]] && { printf '%s' "$code"; return 0; }
        [[ $i -lt $tries ]] && sleep 2
    done
    printf '%s' "${code:-000}"
}

# домен для проверки: из subURI панели (https://домен/...) или из server_name nginx
detect_domain() {
    local d
    d=$(get_setting subURI | sed -E 's|^https?://([^/]+).*|\1|')
    if [[ -z "$d" || "$d" == *" "* ]]; then
        d=$(grep -rhaoE 'server_name[[:space:]]+[^;]+' "$NGINX_DIR" 2>/dev/null \
            | sed -E 's/server_name[[:space:]]+//; s/;//' \
            | tr ' ' '\n' | grep -Ev '^(_|localhost)$' | head -1 || true)
    fi
    printf '%s' "$d"
}

# авто-поиск старого пути в nginx: location-префиксы, проксируемые на порт панели
detect_panel_locations() {
    local port="$1"
    local files ups locs
    # файлы с proxy_pass ИЛИ с определениями upstream (upstream может жить в другом файле!)
    files=$(grep -rlE 'proxy_pass|upstream[ \t]+[A-Za-z0-9_]+[ \t]*\{' "$NGINX_DIR" 2>/dev/null | grep -Ev '\.(bak|old|save)' || true)
    [[ -n "$files" ]] || return 0

    # upstream name -> host:port (одно- и многострочные блоки upstream { ... })
    ups=$(awk '
        /upstream[ \t]+[A-Za-z0-9_]+[ \t]*\{/ {
            if (match($0, /upstream[ \t]+[A-Za-z0-9_]+/)) {
                name = substr($0, RSTART, RLENGTH)
                sub(/^upstream[ \t]+/, "", name)
            }
            inup = 1; buf = ""
        }
        inup {
            buf = buf " " $0
            if (index(buf, "}") > 0) {
                inup = 0
                if (match(buf, /server[ \t]+[^; \t]+/)) {
                    tgt = substr(buf, RSTART, RLENGTH)
                    sub(/^server[ \t]+/, "", tgt)
                    gsub(/[ \t]/, "", tgt)
                    print name "=" tgt
                }
            }
        }
    ' $files 2>/dev/null || true)

    # location-префиксы с proxy_pass на порт панели
    locs=$(awk -v port="$port" -v ups="$ups" '
        BEGIN {
            n = split(ups, arr, "\n")
            for (i = 1; i <= n; i++) {
                split(arr[i], kv, "=")
                if (kv[1] != "") upmap[kv[1]] = kv[2]
            }
        }
        /^[ \t]*location[ \t]+/ {
            loc = ""
            for (i = 1; i <= NF; i++) {
                if (substr($i, 1, 1) == "/") { loc = $i; break }
            }
            next
        }
        /^[ \t]*proxy_pass[ \t]+/ && loc != "" {
            tgt = $2
            gsub(/;/, "", tgt)
            sub(/^https?:\/\//, "", tgt)
            sub(/\/.*$/, "", tgt)
            host = tgt
            if (host in upmap) host = upmap[host]
            if (host == "127.0.0.1:" port || host == "localhost:" port || host == "[::1]:" port) {
                print loc
            }
        }
    ' $files 2>/dev/null || true)

    printf '%s\n' "$locs" | sort -u | grep -v '^$' || true
}

confirm() {
    [[ $ASSUME_YES -eq 1 || $DRY_RUN -eq 1 ]] && return 0
    local ans
    read -r -p "$1 [y/N] " ans
    [[ "$ans" =~ ^[Yy]$ ]]
}

# ---------- команды ----------

cmd_show() {
    local base port listen svc
    base=$(get_setting webBasePath)
    port=$(get_setting webPort); port="${port:-$(get_setting port)}"
    listen=$(get_setting webListen)
    svc=$(xui_service)
    echo "=== 3X-UI панель ==="
    echo "  webBasePath : ${base:-<не задан>}"
    echo "  webPort     : ${port:-?}"
    echo "  webListen   : ${listen:-?}"
    echo "  сервис      : ${svc:-не найден}"
    echo
    echo "=== Где прописан путь (${base:-?}) ==="
    if [[ -n "$base" ]]; then
        local refs
        refs=$(find_refs "${base%/}")
        if [[ -n "$refs" ]]; then
            while IFS= read -r f; do
                grep -nF -- "${base%/}" "$f" | sed "s|^|  $f:|"
            done <<< "$refs"
        else
            echo "  (нигде, кроме самой панели)"
        fi
        echo
        echo "=== Кандидаты location, проксируемые на порт панели (nginx) ==="
        detect_panel_locations "${port:-0}" | sed 's|^|  |' || true
    fi
    echo
    echo "=== Бэкапы ==="
    if [[ -d "$BACKUP_ROOT" ]]; then
        ls -1 "$BACKUP_ROOT" | sed 's|^|  |'
    else
        echo "  (нет)"
    fi
}

cmd_change() {
    local new old oldb newb
    old=$(get_setting webBasePath)
    old="${old%/}/"          # нормализуем старый тоже
    if [[ -z "${old//\//}" ]]; then
        die "не удалось определить текущий webBasePath панели. Укажите путь вручную через fix <старый_путь> после смены в панели."
    fi

    if [[ -n "$ARG1" ]]; then
        new=$(norm_path "$ARG1")
    else
        new=$(rand_path)
    fi
    valid_path "$new" || die "недопустимый путь «$new» (нужны буквы/цифры/_/-, например /Q7-wRt4-Yu8iO-2P/)."
    [[ "$new" != "$old" ]] || die "новый путь совпадает с текущим ($old)."

    oldb="${old%/}"; newb="${new%/}"

    info "старый путь : $old"
    info "новый путь  : $new"

    # ищем все ссылки на старый путь
    local refs
    refs=$(find_refs "$oldb")
    echo
    info "файлы со старым путём:"
    if [[ -n "$refs" ]]; then
        echo "$refs" | sed 's|^|  - |'
    else
        echo "  (нет — синхронизировать нечего)"
    fi

    [[ $DRY_RUN -eq 1 ]] && { warn "--dry-run: изменения не применялись."; exit 0; }
    confirm "Применить изменения?" || { warn "отменено."; exit 1; }

    # бэкап
    local bdir files=()
    if [[ -n "$refs" ]]; then
        while IFS= read -r f; do [[ -n "$f" ]] && files+=("$f"); done <<< "$refs"
    fi
    if [[ ${#files[@]} -gt 0 ]]; then
        bdir=$(backup_files change "${files[@]}")
    else
        bdir=$(backup_files change)
    fi
    manifest_write "$bdir" "OLD_PATH" "$old"
    manifest_write "$bdir" "NEW_PATH" "$new"
    info "бэкап: $bdir"

    # 1) меняем путь в самой панели
    info "меняю webBasePath в панели..."
    set_panel_path "$new" || die "не удалось записать webBasePath (CLI и sqlite3 недоступны)."

    # 2) меняем путь во всех конфигах
    local f
    for f in "${files[@]}"; do
        [[ -f "$f" ]] || continue
        replace_in_file "$f" "$oldb" "$newb"
        manifest_write "$bdir" "FILE" "$f"
    done

    # 3) проверяем и перезагружаем
    if ! nginx_test_reload; then
        err "nginx -t НЕ прошёл — откатываю!"
        rollback_files "$bdir"
        set_panel_path "$old" || true
        nginx_test_reload || true
        die "изменения откачены. Причина ошибки nginx смотрите выше."
    fi
    restart_units_for_files "${files[@]}"

    local svc; svc=$(xui_service)
    if [[ -n "$svc" ]]; then
        info "рестарт панели: $svc"
        systemctl restart "$svc" || warn "не удалось перезапустить $svc — перезапустите вручную."
    fi

    verify_result "$new"
    echo
    info "Готово. Новый адрес панели:"
    local dom; dom=$(detect_domain)
    if [[ -n "$dom" ]]; then
        echo "  https://${dom}${new}"
    else
        echo "  https://<ваш-домен>${new}"
    fi
    echo "  (старый $old теперь отдаёт 404 — это ожидаемо и правильно)"
    info "для отката: $0 restore ${bdir##*/}"
}

cmd_fix() {
    # панель УЖЕ на новом пути (сменили в UI), конфиги остались со старым
    local new old oldb newb port
    new=$(get_setting webBasePath)
    [[ -n "$new" ]] || die "не удалось определить webBasePath из панели."
    new=$(norm_path "$new")
    valid_path "$new" || die "webBasePath панели выглядит подозрительно: «$new» — укажите старый путь явно и проверьте панель."

    port=$(get_setting webPort); port="${port:-$(get_setting port)}"

    if [[ -n "$ARG1" ]]; then
        old=$(norm_path "$ARG1")
    else
        info "старый путь не указан — ищу кандидатов в nginx (proxy_pass на порт ${port:-?})..."
        local cand found=() total=0
        while IFS= read -r cand; do
            [[ -z "$cand" ]] && continue
            total=$((total+1))
            [[ "$cand" == "$new" || "$cand" == "${new%/}" ]] && continue
            found+=("$cand")
        done < <(detect_panel_locations "${port:-0}")
        if [[ ${#found[@]} -eq 1 ]]; then
            old=$(norm_path "${found[0]}")
            info "найден старый путь: $old"
        elif [[ ${#found[@]} -gt 1 ]]; then
            err "найдено несколько кандидатов:"
            printf '  - %s\n' "${found[@]}"
            die "укажите старый путь явно: $0 fix /старый_путь/"
        elif [[ $total -gt 0 ]]; then
            info "все location в nginx уже указывают на актуальный путь панели ($new) — конфиги синхронизированы, делать нечего."
            exit 0
        else
            die "не удалось найти старый путь автоматически. Укажите его: $0 fix /старый_путь/"
        fi
    fi
    valid_path "$old" || die "недопустимый старый путь «$old»."
    [[ "$old" != "$new" ]] || { info "конфиги уже указывают на актуальный путь ($new) — делать нечего."; exit 0; }

    oldb="${old%/}"; newb="${new%/}"

    info "путь в панели : $new (не трогаю)"
    info "старый путь   : $old (будет заменён в конфигах)"

    local refs
    refs=$(find_refs "$oldb")
    echo
    info "файлы со старым путём:"
    if [[ -n "$refs" ]]; then
        echo "$refs" | sed 's|^|  - |'
    else
        die "старый путь «$old» нигде не найден в $NGINX_DIR и $SYSTEMD_DIR — проверьте аргумент."
    fi

    [[ $DRY_RUN -eq 1 ]] && { warn "--dry-run: изменения не применялись."; exit 0; }
    confirm "Применить изменения?" || { warn "отменено."; exit 1; }

    local bdir files=()
    while IFS= read -r f; do [[ -n "$f" ]] && files+=("$f"); done <<< "$refs"
    bdir=$(backup_files fix "${files[@]}")
    manifest_write "$bdir" "OLD_PATH" "$old"
    manifest_write "$bdir" "NEW_PATH" "$new"
    info "бэкап: $bdir"

    local f
    for f in "${files[@]}"; do
        [[ -f "$f" ]] || continue
        replace_in_file "$f" "$oldb" "$newb"
        manifest_write "$bdir" "FILE" "$f"
    done

    if ! nginx_test_reload; then
        err "nginx -t НЕ прошёл — откатываю!"
        rollback_files "$bdir"
        nginx_test_reload || true
        die "изменения откачены. Причина ошибки nginx смотрите выше."
    fi
    restart_units_for_files "${files[@]}"

    verify_result "$new"
    echo
    info "Готово. Адрес панели:"
    local dom; dom=$(detect_domain)
    echo "  https://${dom:-<ваш-домен>}${new}"
    info "для отката: $0 restore ${bdir##*/}"
}

rollback_files() {
    local dir="$1" f
    [[ -d "$dir/files" ]] || return 0
    while IFS= read -r -d '' f; do
        local rel="${f#"$dir/files"}"
        cp -a "$f" "$rel"
        warn "восстановлен: $rel"
    done < <(find "$dir/files" -type f -print0)
}

cmd_restore() {
    local dir
    if [[ -n "$ARG1" ]]; then
        dir="${BACKUP_ROOT}/${ARG1}"
        [[ -d "$dir" ]] || dir="$ARG1"
    else
        dir=$(ls -1d "$BACKUP_ROOT"/*/ 2>/dev/null | sort | tail -1 || true)
    fi
    [[ -d "$dir" ]] || die "бэкап не найден: ${ARG1:-<пусто>}"
    [[ -f "$dir/MANIFEST" ]] || die "в $dir нет MANIFEST — это не бэкап скрипта."

    local old new
    old=$(sed -n 's/^OLD_PATH=//p' "$dir/MANIFEST" | head -1)
    new=$(sed -n 's/^NEW_PATH=//p' "$dir/MANIFEST" | head -1)
    info "откат из: $dir"
    info "путь вернётся к: ${old:-<неизвестно>}"

    [[ $DRY_RUN -eq 1 ]] && { warn "--dry-run: откат не выполнялся."; exit 0; }
    confirm "Выполнить откат?" || { warn "отменено."; exit 1; }

    rollback_files "$dir"
    if [[ -n "$old" ]]; then
        set_panel_path "$old" && info "webBasePath панели восстановлен: $old" \
            || warn "не удалось восстановить webBasePath автоматически."
    fi
    nginx_test_reload || warn "nginx -t не прошёл после отката — проверьте конфиги!"
    local svc; svc=$(xui_service)
    [[ -n "$svc" ]] && systemctl restart "$svc" 2>/dev/null || true
    restart_units_for_files $(find "$dir/files" -name '*.service' 2>/dev/null) || true
    info "откат завершён."
}

verify_result() {
    local new="$1"
    local base port listen ok=1
    base=$(get_setting webBasePath)
    port=$(get_setting webPort); port="${port:-$(get_setting port)}"
    listen=$(get_setting webListen)

    echo
    info "проверка результата:"
    if [[ "$(norm_path "$base")" == "$new" ]]; then
        echo "  [ok] webBasePath в панели = $new"
    else
        echo "  [!!] webBasePath в панели = ${base:-<пусто>} (ожидалось $new)"; ok=0
    fi

    # прямая проверка панели на loopback
    if [[ -n "$port" ]]; then
        local lip="127.0.0.1"
        [[ "$listen" != "0.0.0.0" && -n "$listen" ]] && lip="$listen"
        local code
        code=$(http_code "http://${lip}:${port}${new}" 5)
        if [[ "$code" =~ ^(200|301|302)$ ]]; then
            echo "  [ok] панель на http://${lip}:${port}${new} -> HTTP $code"
        else
            echo "  [!!] панель на http://${lip}:${port}${new} -> HTTP $code"; ok=0
        fi
    fi

    # проверка через nginx/домен
    local dom; dom=$(detect_domain)
    if [[ -n "$dom" ]]; then
        local code
        code=$(http_code "https://${dom}${new}" 5)
        if [[ "$code" =~ ^(200|301|302)$ ]]; then
            echo "  [ok] https://${dom}${new} -> HTTP $code"
        else
            echo "  [!!] https://${dom}${new} -> HTTP $code (панель могла ещё не перезапуститься)"; ok=0
        fi
    fi

    if [[ $ok -eq 1 ]]; then
        info "все проверки пройдены."
    else
        warn "есть замечания — проверьте вывод выше."
    fi
}

# ---------- main ----------
case "$CMD" in
    show)    cmd_show ;;
    change)  cmd_change ;;
    fix)     cmd_fix ;;
    restore) cmd_restore ;;
    ""|help) usage 0 ;;
    *)       err "неизвестная команда: $CMD"; usage 1 ;;
esac
