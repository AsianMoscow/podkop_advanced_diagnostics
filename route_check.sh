#!/bin/ash
# Podkop route diagnostics backend. Read-only against sing-box/UCI/nftables.
BASE=/tmp/podkop-route-check
RULEDIR="$BASE/rulesets"
CONFIG=/etc/sing-box/config.json
RULES="$BASE/route-rules.tsv"
SETS="$BASE/rule-sets.tsv"
DOMAINS="$BASE/domains.tsv"
ROWS="$BASE/rows.jsonl"
STATUS="$BASE/status.json"
PIDFILE="$BASE/worker.pid"
TASKDIR="$BASE/tasks"
MAX_PARALLEL=6

json_idle() {
    jq -cn '{state:"idle",progress:0,total:32,rows:[],message:"Проверка ещё не запускалась"}'
}
write_status() {
    _state="$1"; _progress="$2"; _message="$3"; _error="${4:-}"
    _rows="$(jq -s '.' "$ROWS" 2>/dev/null)"
    [ -n "$_rows" ] || _rows='[]'
    jq -cn --arg state "$_state" --argjson progress "$_progress" \
        --argjson total 32 --arg message "$_message" --arg error "$_error" \
        --argjson rows "$_rows" \
        '{state:$state,progress:$progress,total:$total,message:$message,error:$error,rows:$rows}' \
        > "$STATUS.tmp" && mv "$STATUS.tmp" "$STATUS"
}
fail_worker() {
    write_status error "$(jq -s 'length' "$ROWS" 2>/dev/null || echo 0)" "Проверка прервана" "$1"
    rm -f "$PIDFILE"
    exit 1
}

check_domain() {
    _dc_category="$1"
    _dc_domain="$2"
    _dc_final="$3"
    _dc_route="$_dc_final"
    _dc_matched="-"
    while IFS="$(printf '\t')" read -r _dc_index _dc_outbound _dc_tag; do
        [ -n "$_dc_tag" ] || continue
        _dc_safe="$(printf '%s' "$_dc_tag" | tr -c 'A-Za-z0-9_-' '_')"
        _dc_output="$(sing-box rule-set match --format binary "$RULEDIR/$_dc_safe.srs" "$_dc_domain" 2>&1)"
        if printf '%s' "$_dc_output" | grep -q 'match rules\.'; then
            _dc_route="$_dc_outbound"
            _dc_matched="$_dc_tag"
            break
        fi
    done < "$RULES"

    _dc_dns="$(nslookup "$_dc_domain" 127.0.0.1 2>/dev/null | awk '/^Address: / {ip=$2} /^Address [0-9]+: / {ip=$3} END {print ip}')"
    _dc_dns_type="Не определён"
    case "$_dc_dns" in
        198.18.*|198.19.*) _dc_dns_type="FakeIP" ;;
        *[0-9].*[0-9]) _dc_dns_type="Реальный IP" ;;
        *) _dc_dns="—" ;;
    esac
    _dc_http="000"; _dc_elapsed=""
    _dc_curl_out="$(curl -L -sS -o /dev/null --connect-timeout 4 --max-time 12 \
        -w '%{http_code}|%{time_total}' "https://$_dc_domain/" 2>/dev/null)"
    if [ -n "$_dc_curl_out" ]; then
        _dc_http="${_dc_curl_out%%|*}"
        _dc_elapsed="${_dc_curl_out#*|}"
    fi
    if [ "$_dc_http" != "000" ]; then
        _dc_availability="Доступен"
    else
        _dc_availability="Ошибка соединения"
    fi
    jq -cn --arg category "$_dc_category" --arg domain "$_dc_domain" \
        --arg route "$_dc_route" --arg rule "$_dc_matched" --arg dns "$_dc_dns" \
        --arg dns_type "$_dc_dns_type" --arg http_code "$_dc_http" \
        --arg response_time "$_dc_elapsed" --arg availability "$_dc_availability" \
        '{category:$category,domain:$domain,route:$route,rule:$rule,dns:$dns,dns_type:$dns_type,http_code:$http_code,response_time:$response_time,availability:$availability}'
}

collect_rows() {
    : > "$ROWS.tmp"
    _cr_index=1
    while [ "$_cr_index" -le 32 ]; do
        _cr_id="$(printf '%02d' "$_cr_index")"
        [ -s "$TASKDIR/$_cr_id.json" ] && cat "$TASKDIR/$_cr_id.json" >> "$ROWS.tmp"
        _cr_index=$((_cr_index + 1))
    done
    mv "$ROWS.tmp" "$ROWS"
}

refresh_progress() {
    _rp_count="$(find "$TASKDIR" -type f -name '*.json' | wc -l | tr -d ' ')"
    collect_rows
    write_status running "$_rp_count" "Проверено $_rp_count из 32 доменов" ""
}

start_check() {
    mkdir -p "$BASE" "$RULEDIR" || { json_idle; return 1; }
    if [ -s "$PIDFILE" ]; then
        _pid="$(cat "$PIDFILE" 2>/dev/null)"
        if [ -n "$_pid" ] && kill -0 "$_pid" 2>/dev/null; then
            cat "$STATUS" 2>/dev/null || json_idle
            return 0
        fi
        rm -f "$PIDFILE"
    fi
    : > "$ROWS"
    write_status running 0 "Подготовка правил маршрутизации…" ""
    if ! start-stop-daemon -S -b -m -p "$PIDFILE" \
        -x /usr/lib/podkop/route_check.sh -O "$BASE/worker.log" -- worker; then
        rm -f "$PIDFILE"
        write_status error 0 "Не удалось запустить проверку" \
            "Не удалось запустить фоновый процесс через start-stop-daemon."
        cat "$STATUS"
        return 1
    fi
    cat "$STATUS"
}

status_check() {
    if [ -s "$STATUS" ]; then
        _state="$(jq -r '.state // "unknown"' "$STATUS" 2>/dev/null || echo unknown)"
        if [ "$_state" = running ]; then
            _pid="$(cat "$PIDFILE" 2>/dev/null)"
            case "$_pid" in
                ''|*[!0-9]*) _pid= ;;
            esac
            if [ -z "$_pid" ] || ! kill -0 "$_pid" 2>/dev/null; then
                write_status error "$(jq -s 'length' "$ROWS" 2>/dev/null || echo 0)" \
                    "Проверка остановилась до завершения" \
                    "Фоновый процесс завершился или потерял PID. Запусти проверку повторно; если ошибка повторится, проверь системный журнал роутера."
            fi
        fi
        cat "$STATUS"
    else
        json_idle
    fi
}

worker_check() {
    mkdir -p "$BASE" "$RULEDIR" || fail_worker "Не удалось создать временный каталог"
    write_status running 0 "Проверяю команды и конфигурацию…" ""
    for _cmd in jq curl sing-box nslookup; do
        command -v "$_cmd" >/dev/null 2>&1 || fail_worker "Не найдена команда $_cmd"
    done
    [ -s "$CONFIG" ] || fail_worker "Не найден $CONFIG"
    [ -s "$DOMAINS" ] || cat > "$DOMAINS" <<'DOMAINS'
Российские|yandex.ru
Российские|mail.ru
Российские|vk.com
Российские|ok.ru
Российские|avito.ru
Российские|ozon.ru
Российские|wildberries.ru
Российские|sberbank.ru
Госслужбы РФ|gosuslugi.ru
Госслужбы РФ|nalog.ru
Госслужбы РФ|fssp.gov.ru
Госслужбы РФ|mos.ru
Госслужбы РФ|mosreg.ru
Госслужбы РФ|rosreestr.gov.ru
Госслужбы РФ|pochta.ru
Госслужбы РФ|rzd.ru
Зарубежные|google.com
Зарубежные|wikipedia.org
Зарубежные|github.com
Зарубежные|microsoft.com
Зарубежные|apple.com
Зарубежные|cloudflare.com
Зарубежные|debian.org
Зарубежные|kernel.org
ИИ-сервисы|chatgpt.com
ИИ-сервисы|openai.com
ИИ-сервисы|claude.ai
ИИ-сервисы|claude.com
ИИ-сервисы|anthropic.com
ИИ-сервисы|gemini.google.com
ИИ-сервисы|ai.google.dev
ИИ-сервисы|notebooklm.google.com
DOMAINS

    _total="$(wc -l < "$DOMAINS" | tr -d ' ')"
    [ "$_total" = 32 ] || fail_worker "Ожидалось 32 домена, найдено $_total"
    write_status running 0 "Читаю правила маршрутизации…" ""
    jq -e '.route.rules and (.route.rules | type == "array")' "$CONFIG" >/dev/null || fail_worker "Некорректная структура route.rules"

    jq -r '
      .route.rules | to_entries[]
      | select(.value.action == "route")
      | select(.value.inbound == "tproxy-in")
      | select(.value.rule_set != null)
      | . as $r
      | ($r.value.rule_set | if type == "array" then .[] else . end) as $tag
      | [$r.key, $r.value.outbound, $tag] | @tsv
    ' "$CONFIG" > "$RULES" || fail_worker "Не удалось прочитать route.rules"
    jq -r '.route.rule_set[] | [.tag, (.url // ""), (.path // ""), (.format // "source")] | @tsv' \
        "$CONFIG" > "$SETS" || fail_worker "Не удалось прочитать список rule-set"
    _final="$(jq -r '.route.final // "unknown"' "$CONFIG")"
    [ -s "$RULES" ] || fail_worker "Не найдены route-правила для inbound tproxy-in"

    write_status running 0 "Загрузка и проверка rule-set…" ""
    while IFS="$(printf '\t')" read -r _index _outbound _tag; do
        [ -n "$_tag" ] || continue
        _set="$(awk -F '\t' -v t="$_tag" '$1 == t {print $2 "\t" $3 "\t" $4; exit}' "$SETS")"
        [ -n "$_set" ] || fail_worker "Не найдено описание rule-set $_tag"
        _url="$(awk -F '\t' -v t="$_tag" '$1 == t {print $2; exit}' "$SETS")"
        _path="$(awk -F '\t' -v t="$_tag" '$1 == t {print $3; exit}' "$SETS")"
        _format="$(awk -F '\t' -v t="$_tag" '$1 == t {print $4; exit}' "$SETS")"
        _safe="$(printf '%s' "$_tag" | tr -c 'A-Za-z0-9_-' '_')"
        _srs="$RULEDIR/$_safe.srs"
        _json="$RULEDIR/$_safe.json"
        if [ -n "$_url" ]; then
            _refresh=1
            if [ -s "$_srs" ]; then
                _mtime="$(stat -c %Y "$_srs" 2>/dev/null || echo 0)"
                _now="$(date +%s)"
                case "$_mtime" in *[!0-9]*|'') _mtime=0 ;; esac
                [ $((_now - _mtime)) -lt 86400 ] && _refresh=0
            fi
            if [ "$_refresh" = 1 ]; then
                if curl -fsSL --connect-timeout 10 --max-time 90 -o "$_srs.tmp" "$_url"; then
                    mv "$_srs.tmp" "$_srs"
                elif [ ! -s "$_srs" ]; then
                    rm -f "$_srs.tmp"
                    fail_worker "Не удалось скачать rule-set $_tag"
                else
                    rm -f "$_srs.tmp"
                fi
            fi
        elif [ -n "$_path" ]; then
            [ -s "$_path" ] || fail_worker "Не найден локальный rule-set $_tag: $_path"
            if [ "$_format" = source ]; then
                sing-box rule-set compile "$_path" -o "$_srs.tmp" >/dev/null 2>&1 || \
                    fail_worker "Не удалось скомпилировать локальный rule-set $_tag"
                mv "$_srs.tmp" "$_srs" || fail_worker "Не удалось сохранить локальный rule-set $_tag"
            else
                cp "$_path" "$_srs.tmp" || fail_worker "Не удалось скопировать локальный rule-set $_tag"
                mv "$_srs.tmp" "$_srs" || fail_worker "Не удалось сохранить локальный rule-set $_tag"
            fi
        else
            fail_worker "Для rule-set $_tag не задан ни URL, ни локальный путь"
        fi
        sing-box rule-set decompile "$_srs" > "$_json" 2>/dev/null || fail_worker "Не удалось декомпилировать $_tag"
        jq -e '(.version == 2 or .version == 3) and (.rules | type == "array")' \
            "$_json" >/dev/null || fail_worker "Некорректный rule-set $_tag"
    done < "$RULES"

    write_status running 0 "Правила готовы. Проверка доменов…" ""
    mkdir -p "$TASKDIR" || fail_worker "Не удалось создать каталог результатов"
    rm -f "$TASKDIR"/*.json "$TASKDIR"/*.tmp
    _active=0
    _index=0
    while IFS='|' read -r _category _domain; do
        [ -n "$_domain" ] || continue
        _index=$((_index + 1))
        _id="$(printf '%02d' "$_index")"
        (
            if ! check_domain "$_category" "$_domain" "$_final" \
                > "$TASKDIR/$_id.tmp" 2> "$TASKDIR/$_id.log"; then
                jq -cn --arg category "$_category" --arg domain "$_domain" \
                    --arg route "$_final" --arg error "Ошибка обработки домена" \
                    '{category:$category,domain:$domain,route:$route,rule:"-",dns:"—",dns_type:"Не определён",http_code:"000",response_time:"",availability:$error}' \
                    > "$TASKDIR/$_id.tmp"
            fi
            mv "$TASKDIR/$_id.tmp" "$TASKDIR/$_id.json"
        ) &
        _active=$((_active + 1))
        if [ "$_active" -ge "$MAX_PARALLEL" ]; then
            wait -n || true
            _active=$((_active - 1))
            refresh_progress
        fi
    done < "$DOMAINS"

    while [ "$_active" -gt 0 ]; do
        wait -n || true
        _active=$((_active - 1))
        refresh_progress
    done
    _count="$(find "$TASKDIR" -type f -name '*.json' | wc -l | tr -d ' ')"
    [ "$_count" = 32 ] || fail_worker "Получены результаты для $_count из 32 доменов"
    collect_rows
    write_status completed 32 "Проверка завершена" ""
    rm -f "$PIDFILE"
}

case "${1:-status}" in
    start) start_check ;;
    status) status_check ;;
    worker) worker_check ;;
    *) jq -cn --arg e "Неизвестная команда" '{state:"error",progress:0,total:32,rows:[],message:"Ошибка",error:$e}'; exit 1 ;;
esac
