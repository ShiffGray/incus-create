#!/bin/bash
#
# ssh-keys v2.0
# Генерация ed25519 SSH-ключей + authorized_keys + HTTP экспорт
#

NAME=""
PASSPHRASE=""
OUTDIR="$HOME/.ssh/keys"
HOSTNAME=$(hostname -s 2>/dev/null || echo "host")
COUNT=1
BASE_NAME=""
SERVE_ALL=0
EXPORT_DIR=""
GENERATED_NAMES=()
SSHD_CONFIG="/etc/ssh/sshd_config"
AUTH_KEYS_FILE="$HOME/.ssh/authorized_keys"
GENERATE="yes" # yes = генерировать, no = только синхронизация
SSH_PORTS=() # активные SSH-порты из sshd_config (для UFW-правила)
OLD_SSH_PORTS=() # порты, бывшие активными до смены (закрываются в UFW после открытия нового)
# Что делать с ключами в authorized_keys, которых нет файлами в OUTDIR:
# ask (по умолчанию) — спросить, ответ по умолчанию «нет» (сохранить);
# yes — удалить с резервной копией; no — сохранить без вопроса.
CLEAN_FOREIGN="ask"

# ─── Флаги ─────────────────────────────────────────
parse_flags() {
    while [[ $# -gt 0 ]]; do
        case $1 in
            -n) if [ $# -lt 2 ]; then log_error "$MSG_UNKNOWN_FLAG -n"; exit 1; fi; NAME="$2"; shift 2 ;;
            -o) OUTDIR="$2"; shift 2 ;;
            --serve|-s) SERVE_ALL=1; shift ;;
            --clean-foreign) CLEAN_FOREIGN=yes; shift ;;
            --keep-foreign) CLEAN_FOREIGN=no; shift ;;
            --help|-h) echo "$HELP_USAGE"; echo "$HELP_FLAGS"; exit 0 ;;
            *) log_error "$MSG_UNKNOWN_FLAG $1"; exit 1 ;;
        esac
    done
}

# ─── Запрос данных ─────────────────────────────────
ask_name() {
    if [ -z "$NAME" ]; then
        read -r -p "$(printf "$MSG_ASK_NAME" "$HOSTNAME")" INPUT
        if [ -z "$INPUT" ]; then INPUT="$HOSTNAME"; fi
        NAME="$INPUT"
    fi

    COUNT=1
    if [[ "$NAME" =~ ^(.+)\*([0-9]+)$ ]]; then
        NAME="${BASH_REMATCH[1]}"
        COUNT="${BASH_REMATCH[2]}"
    elif [[ "$NAME" =~ ^\*([0-9]+)$ ]]; then
        NAME="$HOSTNAME"
        COUNT="${BASH_REMATCH[1]}"
    fi

    if [ "$COUNT" -lt 1 ] 2>/dev/null; then
        log_error "$MSG_COUNT_INVALID"
        exit 1
    fi

    BASE_NAME="$NAME"
}
ask_passphrase() {
    while true; do
        read -s -p "$MSG_ASK_PASS" PASSPHRASE; echo ""
        # без пароля — сразу выход
        if [ -z "$PASSPHRASE" ]; then
            return
        fi
        local PASS2=""
        read -s -p "$MSG_ASK_PASS_CONFIRM: " PASS2; echo ""
        # пропуск подтверждения — принимаем введённый пароль
        if [ -z "$PASS2" ]; then
            return
        fi
        if [ "$PASSPHRASE" = "$PASS2" ]; then
            return
        fi
        log_warning "$MSG_PASS_MISMATCH"
        # не совпало — вводим пароль по новой
    done
}
ask_generate() {
    while true; do
        read -r -p "$MSG_ASK_GENERATE" ANSWER
        case "${ANSWER,,}" in
            exit|close|clear)
                log_info "$MSG_GEN_CANCEL"
                exit 0
                ;;
            n|no)
                GENERATE="no"
                return
                ;;
            y|yes|"")
                GENERATE="yes"
                return
                ;;
            *)
                log_warning "$MSG_GEN_INVALID"
                ;;
        esac
    done
}

# ─── Установка зависимостей ────────────────────────
install_deps() {
    if command -v ssh-keygen &>/dev/null; then
        return
    fi

    log_warning "$MSG_KEYGEN_MISSING"
    read -r -p "$MSG_ASK_INSTALL_KEYGEN" ANSWER
    if [[ "$ANSWER" =~ ^[Nn]$ ]]; then
        log_error "$MSG_INSTALL_ABORTED"
        exit 1
    fi

    apt-get update
    apt-get install -y openssh-client
    if ! command -v ssh-keygen &>/dev/null; then
        log_error "$MSG_KEYGEN_STILL_MISSING"
        exit 1
    fi
    log_success "$MSG_KEYGEN_INSTALLED"
}

# ─── Генерация ─────────────────────────────────────
gen_key() {
    log_info "$MSG_GEN_START $NAME"
    mkdir -p "$OUTDIR"
    local KEY="$OUTDIR/$NAME"
    local PUB="$OUTDIR/$NAME.pub"
    rm -f "$KEY" "$PUB"
    if ! ssh-keygen -t ed25519 -f "$KEY" -N "$PASSPHRASE" -C "$NAME@$HOSTNAME" -a 120 -q; then
        log_error "$MSG_GEN_FAIL" "$NAME"
        return 1
    fi
    chmod 600 "$KEY"
    chmod 644 "$PUB"
    log_success "$MSG_GEN_KEY $KEY"
    log_success "$MSG_GEN_PUB $PUB"
}

# ─── Настройка sshd (authorized_keys) ─────────────
# sshd читает один файл authorized_keys. Мы пересобираем его из папки ключей:
# для каждого *.pub пишем строку-маркер "# ssh-keys: <имя>" и сам ключ.
# По маркеру видно, какой строке какой ключ соответствует, а строки для
# файлов, которых больше нет в папке, исчезают автоматически.
reload_sshd() {
    systemctl reload ssh 2>/dev/null || systemctl reload sshd 2>/dev/null || service ssh reload 2>/dev/null || service sshd reload 2>/dev/null
}

# Добавляет/заменяет директиву в sshd_config. Возвращает 1, если что-то изменилось.
set_sshd_opt() {
    local key="$1" value="$2"
    local line="${key} ${value}"
    # 1) активная директива уже есть — заменяем её значение
    if grep -qE "^[[:space:]]*${key}[[:space:]]" "$SSHD_CONFIG"; then
        local cur
        cur=$(sed -nE "s|^[[:space:]]*${key}[[:space:]]+||p" "$SSHD_CONFIG" | tail -1)
        if [ "$cur" = "$value" ]; then
            return 0
        fi
        sed -i "s|^[[:space:]]*${key}[[:space:]]\+.*|${line}|" "$SSHD_CONFIG"
        return 1
    fi
    # 2) активной нет — вставляем после комментария #key, если такой есть
    local anchor
    anchor=$(grep -nE "^[[:space:]]*#${key}([[:space:]]|$)" "$SSHD_CONFIG" | tail -1 | cut -d: -f1)
    if [ -n "$anchor" ]; then
        sed -i "${anchor}a ${line}" "$SSHD_CONFIG"
        return 1
    fi
    # 3) ни активной, ни комментария — добавляем в конец
    echo "${line}" >> "$SSHD_CONFIG"
    return 1
}

# Строки authorized_keys, которые НЕ принадлежат этому скрипту (добавлены
# вручную или другими средствами). Свои строки идут блоком:
#   "# ssh-keys: <имя>" + следующая строка (сам ключ).
# Такой блок при пересборке заменяется/удаляется скриптом, а всё остальное
# по умолчанию сохраняется — иначе первый запуск молча стирал чужие ключи.
auth_keys_foreign_lines() {
    [ -f "$AUTH_KEYS_FILE" ] || return 0
    awk '
        /^# ssh-keys: / { skip = 1; next }
        {
            if (skip) { skip = 0; next }
            print
        }
    ' "$AUTH_KEYS_FILE"
}

# Резервная копия authorized_keys перед любой перезаписью (рядом, chmod 600).
backup_auth_keys() {
    [ -f "$AUTH_KEYS_FILE" ] || return 0
    local bak="$AUTH_KEYS_FILE.bak"
    if cp -a "$AUTH_KEYS_FILE" "$bak" 2>/dev/null; then
        chmod 600 "$bak" 2>/dev/null || true
        log_info "$MSG_AUTH_KEYS_BACKUP" "$bak"
        return 0
    fi
    log_error "$MSG_AUTH_KEYS_BACKUP_FAIL"
    return 1
}

# Пересобирает authorized_keys из папки ключей: для каждого *.pub пишет
# строку-маркер "# ssh-keys: <имя>" и сам ключ. Строки для файлов, которых
# больше нет в папке, исчезают автоматически.
# Сторонние ключи (не из папки) по умолчанию СОХРАНЯЮТСЯ: удалить их можно,
# только ответив «да» на вопрос (или флагом --clean-foreign), и перед любым
# изменением файла создаётся резервная копия authorized_keys.bak.
sync_auth_keys() {
    mkdir -p "$OUTDIR"
    mkdir -p "$(dirname "$AUTH_KEYS_FILE")"

    # 1) «Свои» блоки из папки ключей
    local managed="" pub base managed_cnt=0
    for pub in "$OUTDIR"/*.pub; do
        [ -f "$pub" ] || continue
        base=$(basename "$pub" .pub)
        managed+="# ssh-keys: $base"$'\n'
        managed+="$(cat "$pub")"$'\n'
        managed_cnt=$((managed_cnt + 1))
    done

    # 2) Сторонние строки и их количество
    local foreign="" fcount=0
    foreign=$(auth_keys_foreign_lines 2>/dev/null || true)
    if [ -n "$foreign" ]; then
        fcount=$(printf '%s\n' "$foreign" | grep -cvE '^[[:space:]]*(#|$)' || true)
        [ -z "$fcount" ] && fcount=0
    fi

    # 3) Удалять ли сторонние ключи: по умолчанию нет
    local drop_foreign=0
    if [ "$fcount" -gt 0 ]; then
        case "$CLEAN_FOREIGN" in
            yes)
                drop_foreign=1
                ;;
            no)
                log_info "$MSG_CLEAN_FOREIGN_KEPT" "$fcount"
                ;;
            *)
                if [ -t 0 ] && [ -t 1 ]; then
                    local ans=""
                    read -r -p "$(printf "$MSG_ASK_CLEAN_FOREIGN" "$fcount")" ans
                    case "${ans,,}" in
                        y|yes) drop_foreign=1 ;;
                        *) log_info "$MSG_CLEAN_FOREIGN_KEPT" "$fcount" ;;
                    esac
                else
                    # без терминала (cron/пайп) вопрос не задаём — безопасный дефолт
                    log_info "$MSG_CLEAN_FOREIGN_AUTO" "$fcount"
                fi
                ;;
        esac
    fi

    # 4) Итоговое содержимое
    local content="$managed"
    if [ "$fcount" -gt 0 ] && [ "$drop_foreign" -eq 0 ]; then
        content+="$foreign"$'\n'
    fi

    # 5) Пишем только если реально изменилось (идемпотентность).
    # Сравниваем ПОБАЙТОВО: $(cat) съедает хвостовые переводы строк, из-за чего
    # одинаковые файлы выглядели бы разными и перезаписывались каждый запуск.
    if [ -f "$AUTH_KEYS_FILE" ] && printf '%s' "$content" | cmp -s - "$AUTH_KEYS_FILE"; then
        log_info "$MSG_SYNC_NO_CHANGES"
        return 0
    fi

    # 6) Бэкап перед перезаписью — только если было что терять
    if [ -s "$AUTH_KEYS_FILE" ]; then
        backup_auth_keys || return 1
    fi

    # 7) Атомарная запись
    local tmp="$AUTH_KEYS_FILE.tmp.$$"
    if ! printf '%s' "$content" > "$tmp" 2>/dev/null; then
        log_error "$MSG_AUTH_KEYS_WRITE_FAIL"
        rm -f "$tmp" 2>/dev/null || true
        return 1
    fi
    chmod 600 "$tmp" 2>/dev/null || true
    if ! mv -f "$tmp" "$AUTH_KEYS_FILE" 2>/dev/null; then
        log_error "$MSG_AUTH_KEYS_WRITE_FAIL"
        rm -f "$tmp" 2>/dev/null || true
        return 1
    fi
    chmod 600 "$AUTH_KEYS_FILE" 2>/dev/null || true

    if [ "$fcount" -gt 0 ] && [ "$drop_foreign" -eq 1 ]; then
        log_success "$MSG_CLEAN_FOREIGN_REMOVED" "$fcount"
    fi
    log_success "$MSG_AUTH_KEYS_UPDATED" "$managed_cnt"
    return 0
}

setup_sshd() {
    if ! sync_auth_keys; then
        log_error "$MSG_SYNC_FAILED"
        return 1
    fi
    local changed=0
    set_sshd_opt "PubkeyAuthentication" "yes" || changed=1

    if [ "$changed" -eq 1 ]; then
        if reload_sshd; then
            log_success "$MSG_SSHD_SETUP"
        else
            log_warning "$MSG_SSHD_RELOAD_FAIL"
        fi
    else
        log_info "$MSG_SSHD_ALREADY"
    fi
}

# ─── Определение активных SSH-портов ───────────────
# sshd может слушать несколько портов; drop-in'ы перекрывают основной конфиг.
detect_ssh_port() {
    SSH_PORTS=()
    local conf port
    for conf in "$SSHD_CONFIG" /etc/ssh/sshd_config.d/*.conf; do
        [ -f "$conf" ] || continue
        while read -r port; do
            [ -z "$port" ] && continue
            case " ${SSH_PORTS[*]} " in
                *" $port "*) ;;
                *) SSH_PORTS+=("$port") ;;
            esac
        done < <(sed -n 's/^[[:space:]]*Port[[:space:]]\+\([0-9][0-9]*\).*/\1/p' "$conf")
    done
    if [ "${#SSH_PORTS[@]}" -eq 0 ]; then
        SSH_PORTS=(22)
    fi
}

# ─── Смена SSH порта (без UFW) ─────────────────────
change_ssh_port() {
    local new_port="$1"
    local op anchor found=0
    detect_ssh_port
    for op in "${SSH_PORTS[@]}"; do
        [ "$op" = "$new_port" ] && found=1
    done

    if [ "$found" -eq 1 ]; then
        log_info "$MSG_SSH_ALREADY" "$new_port"
        return 0
    fi

    # запоминаем старые порты, чтобы закрыть их в UFW после открытия нового
    OLD_SSH_PORTS=("${SSH_PORTS[@]}")

    if ! sshd -t 2>/dev/null; then
        log_error "$MSG_SSH_CONFIG_INVALID"
        return 1
    fi

    log_warning "$MSG_SSH_CHANGE_WARN" "$new_port"

    # Проверка ДО изменений: если порт занят НЕ sshd — отказ (иначе после
    # ребута sshd не поднимется: Address already in use; аудит-ssh-лок-аут)
    if ss -tln 2>/dev/null | grep -q ":$new_port\b" \
       && ! ss -tlnp 2>/dev/null | grep -E ":$new_port\b" | grep -q sshd; then
        log_error "$MSG_SSH_PORT_BUSY" "$new_port"
        return 1
    fi

    # Фаза 1: добавляем новый порт (старые остаются), reload — соединение сохраняется
    # Вставляем рядом с последней строкой Port (активной или закомментированной)
    anchor=$(grep -nE '^[[:space:]]*#?[[:space:]]*Port[[:space:]]' "$SSHD_CONFIG" | tail -1 | cut -d: -f1)
    if [ -n "$anchor" ]; then
        sed -i "${anchor}a Port $new_port" "$SSHD_CONFIG"
    else
        echo "Port $new_port" >> "$SSHD_CONFIG"
    fi
    if ! sshd -t 2>/dev/null; then
        log_error "$MSG_SSH_CONFIG_INVALID"
        return 1
    fi
    if ! reload_sshd; then
        log_error "$MSG_SSH_RELOAD_FAIL"
        return 1
    fi
    sleep 1
    if ! ss -tlnp 2>/dev/null | grep -E ":$new_port\b" | grep -q sshd; then
        # Слушает не sshd (или не слушает вовсе) — откатываем добавленную строку
        sed -i "\|^Port ${new_port}$|d" "$SSHD_CONFIG"
        if ! sshd -t 2>/dev/null; then
            log_error "$MSG_SSH_CONFIG_INVALID"
        else
            reload_sshd 2>/dev/null || true
        fi
        log_error "$MSG_SSH_LISTEN_FAIL" "$new_port"
        return 1
    fi
    log_success "$MSG_SSH_LISTENING" "$new_port"

    # Фаза 2: убираем старые порты (новый оставляем активным), reload
    for conf in "$SSHD_CONFIG" /etc/ssh/sshd_config.d/*.conf; do
        [ -f "$conf" ] || continue
        sed -i "/^[[:space:]]*Port[[:space:]]\+${new_port}[[:space:]]*$/!s/^\([[:space:]]*Port[[:space:]]\+\)/#\1/" "$conf"
    done
    if ! sshd -t 2>/dev/null; then
        log_error "$MSG_SSH_CONFIG_INVALID"
        return 1
    fi
    if ! reload_sshd; then
        log_error "$MSG_SSH_RELOAD_FAIL"
        return 1
    fi
    log_success "$MSG_SSH_CHANGED" "$new_port"
}

# ─── Промпты SSH ───────────────────────────────────
ask_ssh_port() {
    read -r -p "$MSG_ASK_SSH_PORT" ANSWER
    if [ -z "$ANSWER" ]; then
        return
    fi
    if [[ "$ANSWER" =~ ^[0-9]+$ ]] && [ "$ANSWER" -ge 1 ] && [ "$ANSWER" -le 65535 ]; then
        change_ssh_port "$ANSWER" || log_warning "$MSG_SSH_CHANGE_FAIL"
    else
        log_error "$MSG_PORT_INVALID"
    fi
}

# ─── Установка UFW при необходимости ──────────────
# Если ufw отсутствует и он реально нужен — ставим (как в incus-firewall.sh).
ensure_ufw() {
    if command -v ufw &>/dev/null; then
        return 0
    fi
    log_info "$MSG_UFW_INSTALLING"
    if apt-get install -y ufw >/dev/null 2>&1; then
        log_success "$MSG_UFW_INSTALLED"
    else
        log_warning "$MSG_UFW_INSTALL_FAIL"
        return 1
    fi
}

# ─── Открытие SSH-порта в UFW ─────────────────────
# Чтобы не потерять доступ после ufw enable (как в incus-firewall.sh).
ask_ufw_ssh() {
    if ! ensure_ufw; then
        return
    fi
    detect_ssh_port
    local sp
    read -r -p "$(printf "$MSG_ASK_UFW_SSH" "${SSH_PORTS[*]}")" ANSWER
    case "${ANSWER,,}" in
        n|no)
            log_info "$MSG_UFW_SSH_SKIP"
            ;;
        *)
            for sp in "${SSH_PORTS[@]}"; do
                if ufw allow in proto tcp to any port "$sp" 2>&1; then
                    log_success "$MSG_UFW_SSH_OPEN" "$sp"
                else
                    log_warning "$MSG_UFW_SSH_FAIL" "$sp"
                fi
            done
            # закрываем старые порты (после смены), чтобы не оставлять открытыми
            if [ "${#OLD_SSH_PORTS[@]}" -gt 0 ]; then
                for sp in "${OLD_SSH_PORTS[@]}"; do
                    case " ${SSH_PORTS[*]} " in
                        *" $sp "*) ;;
                        *)
                            if ufw status 2>/dev/null | grep -qE "(^|[[:space:]])${sp}/tcp([[:space:]]|$)"; then
                                if ufw delete allow in proto tcp to any port "$sp" 2>&1; then
                                    log_success "$MSG_UFW_SSH_CLOSED" "$sp"
                                else
                                    log_warning "$MSG_UFW_SSH_CLOSE_FAIL" "$sp"
                                fi
                            fi
                            ;;
                    esac
                done
            fi
            # SSH-порт открыт — можно безопасно включить ufw
            ask_ufw_enable
            ;;
    esac
}

# ─── Включение UFW ────────────────────────────────
# Вызывается только после открытия SSH-порта, чтобы не потерять доступ.
ask_ufw_enable() {
    if ! ensure_ufw; then
        return
    fi
    if ufw status 2>/dev/null | grep -qi "Status: active"; then
        log_info "$MSG_UFW_ALREADY_ACTIVE"
        return
    fi
    read -r -p "$MSG_ASK_UFW_ENABLE" ANSWER
    case "${ANSWER,,}" in
        n|no)
            log_info "$MSG_UFW_ENABLE_SKIP"
            ;;
        *)
            if ufw enable 2>&1; then
                log_success "$MSG_UFW_ENABLED"
            else
                log_warning "$MSG_UFW_ENABLE_FAIL"
            fi
            ;;
    esac
}

ask_password_auth() {
    read -r -p "$MSG_ASK_PASSWORD_AUTH" ANSWER
    case "${ANSWER,,}" in
        n|no)
            log_info "$MSG_PASSWORD_AUTH_KEEP"
            ;;
        *)
            if set_sshd_opt "PasswordAuthentication" "no"; then
                log_info "$MSG_PASSWORD_AUTH_ALREADY"
            else
                reload_sshd
                log_success "$MSG_PASSWORD_AUTH_DISABLED"
            fi
            ;;
    esac
}

# ─── HTTP экспорт ──────────────────────────────────
export_http() {
    if ! command -v python3 &>/dev/null; then
        log_warning "$MSG_EXPORT_HTTP_NO_PYTHON"
        return
    fi

    while true; do
        read -r -p "$MSG_EXPORT_HTTP_PORT" PORT
        if [ -z "$PORT" ]; then
            return
        fi

        if ! [[ "$PORT" =~ ^[0-9]+$ ]] || [ "$PORT" -lt 1024 ] || [ "$PORT" -gt 65535 ]; then
            log_error "$MSG_EXPORT_HTTP_INVALID_PORT"
            continue
        fi

        if command -v ss &>/dev/null && ss -tlnp | grep -qE "[:.]$PORT\b"; then
            log_error "$MSG_EXPORT_HTTP_PORT_BUSY"
            continue
        elif command -v lsof &>/dev/null && lsof -i :"$PORT" &>/dev/null; then
            log_error "$MSG_EXPORT_HTTP_PORT_BUSY"
            continue
        fi

        break
    done

    log_info "$MSG_EXPORT_HTTP_START" "$PORT"
    if [ "$SERVE_ALL" -eq 1 ]; then
        ( cd "$OUTDIR" && exec python3 -m http.server "$PORT" --bind 127.0.0.1 ) &
    else
        EXPORT_DIR="$OUTDIR/.export-$$"
        mkdir -p "$EXPORT_DIR"
        local FNAME
        for FNAME in "${GENERATED_NAMES[@]}"; do
            cp "$OUTDIR/$FNAME" "$EXPORT_DIR/" 2>/dev/null || true
            cp "$OUTDIR/$FNAME.pub" "$EXPORT_DIR/" 2>/dev/null || true
        done
        ( cd "$EXPORT_DIR" && exec python3 -m http.server "$PORT" --bind 127.0.0.1 ) &
    fi
    local PID=$!
    trap 'kill "$PID" 2>/dev/null || true; [ -n "$EXPORT_DIR" ] && rm -rf "$EXPORT_DIR"' INT TERM EXIT
    log_success "$MSG_EXPORT_HTTP_RUNNING" "http://localhost:$PORT"
    log_info "$MSG_EXPORT_HTTP_TUNNEL" "$PORT" "$PORT"
    echo ""
    read -r -p "$MSG_EXPORT_HTTP_STOP" _
    kill "$PID" 2>/dev/null || true
    trap - INT TERM EXIT
    log_success "$MSG_EXPORT_HTTP_STOPPED"
}

# ─── Главная ──────────────────────────────────────
main() {
    init_lang
    echo ""
    echo -e "${GREEN}╔═══════════════════════════╗${NC}"
    echo -e "${GREEN}║       ssh-keys v2.0       ║${NC}"
    echo -e "${GREEN}║ ed25519 + authorized_keys ║${NC}"
    echo -e "${GREEN}╚═══════════════════════════╝${NC}"
    echo ""
    parse_flags "$@"

    if [ "$SERVE_ALL" -eq 1 ]; then
        export_http
        exit 0
    fi

    if [ "$EUID" -ne 0 ]; then
        log_error "$MSG_ROOT_REQUIRED"
        exit 1
    fi

    ask_generate

    install_deps
    if [ "$GENERATE" = "yes" ]; then
        ask_name; ask_passphrase
        mkdir -p "$OUTDIR"
        for i in $(seq 1 "$COUNT"); do
            candidate="$BASE_NAME"
            idx=0
            while true; do
                if [ -e "$OUTDIR/$candidate" ] || [ -e "$OUTDIR/$candidate.pub" ]; then
                    idx=$((idx + 1))
                    candidate="${BASE_NAME}${idx}"
                else
                    break
                fi
            done
            NAME="$candidate"
            GENERATED_NAMES+=("$NAME")
            gen_key || { log_error "$MSG_GEN_FAIL_N" "$NAME" "$i" "$COUNT"; exit 1; }
        done
        setup_sshd
        ask_ssh_port
        ask_ufw_ssh
        ask_password_auth
        export_http
        if [ "$COUNT" -eq 1 ]; then
            log_success "$MSG_DONE" "$OUTDIR/$NAME" "$OUTDIR/$NAME.pub"
        else
            log_success "$MSG_DONE_MULTI" "$COUNT" "$OUTDIR" "$BASE_NAME"
        fi
    else
        # только синхронизация: пересобираем authorized_keys из папки ключей
        log_info "$MSG_SYNC_ONLY"
        if ! sync_auth_keys; then
            log_error "$MSG_SYNC_FAILED"
            exit 1
        fi
        log_success "$MSG_SYNC_DONE"
    fi
    echo ""
}

# ─── Оформление вывода ────────────────────────────────
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m'

log_info() { printf "${GREEN}>>> [SSH]${NC} $1\n" "${@:2}" >&2; }
log_success() { printf "${GREEN}>>> [SSH]${NC} ✅ $1\n" "${@:2}" >&2; }
log_warning() { printf "${YELLOW}>>> [SSH]${NC} ⚠️ $1\n" "${@:2}" >&2; }
log_error() { printf "${RED}>>> [SSH]${NC} ❌ $1\n" "${@:2}" >&2; }

# ─── Локализация ─────────────────────────────────────
init_lang() {
    if [[ "$LANG" == ru_RU* ]]; then
        HELP_USAGE="ssh-keys -n <имя> [-o <папка>] [-s|--serve]"
        HELP_FLAGS=" -n <имя>     префикс имени файлов ключей (обязательно)\n -o <папка>   каталог для ключей (по умолчанию: ~/.ssh/keys)\n -s|--serve  только HTTP-экспорт всей папки ключей\n --clean-foreign  удалить из authorized_keys ключи, которых нет файлами (по умолчанию спрашивается, ответ «нет»)\n --keep-foreign   сохранять такие ключи без вопроса"
        MSG_UNKNOWN_FLAG="Неизвестный флаг:"
        MSG_ASK_NAME="Имя файла ключа (Enter = %s): "
        MSG_ASK_PASS="Парольная фраза для ключа (Enter = без пароля): "
        MSG_ASK_PASS_CONFIRM="Повторите парольную фразу (Enter = пропустить)"
        MSG_PASS_MISMATCH="Парольные фразы не совпадают — попробуйте ещё раз"
        MSG_ASK_GENERATE="Сгенерировать ключ? [Y/n] (exit/close/clear = отмена): "
        MSG_GEN_CANCEL="Отменено, ничего не изменено"
        MSG_GEN_INVALID="Некорректный ответ (допустимо: y/n/exit/close/clear)"
        MSG_SYNC_ONLY="Синхронизация без генерации"
        MSG_SYNC_DONE="Синхронизация завершена"
        MSG_ASK_CLEAN_FOREIGN="В authorized_keys есть ключи, которых нет в виде файлов (%s шт.). Удалить их? [y/N]: "
        MSG_CLEAN_FOREIGN_KEPT="Сторонние ключи сохранены: %s"
        MSG_CLEAN_FOREIGN_AUTO="Сторонние ключи сохранены (нет терминала для вопроса): %s"
        MSG_CLEAN_FOREIGN_REMOVED="Удалено сторонних ключей: %s"
        MSG_AUTH_KEYS_BACKUP="Резервная копия authorized_keys: %s"
        MSG_AUTH_KEYS_BACKUP_FAIL="Не удалось создать резервную копию authorized_keys — запись отменена"
        MSG_AUTH_KEYS_WRITE_FAIL="Не удалось записать authorized_keys"
        MSG_AUTH_KEYS_UPDATED="authorized_keys обновлён, ключей из папки: %s"
        MSG_SYNC_NO_CHANGES="authorized_keys без изменений"
        MSG_SYNC_FAILED="Синхронизация authorized_keys не выполнена"
        MSG_GEN_START="Генерация ключа:"
        MSG_GEN_KEY="Приватный ключ:"
        MSG_GEN_PUB="Публичный ключ:"
        MSG_GEN_FAIL="Не удалось сгенерировать ключ %s"
        MSG_GEN_FAIL_N="Не удалось сгенерировать ключ %s (шаг %s/%s)"
        MSG_ROOT_REQUIRED="Требуются права root (sudo)"
        MSG_KEYGEN_MISSING="ssh-keygen не найден"
        MSG_ASK_INSTALL_KEYGEN="Установить openssh-client автоматически? [Y/n]: "
        MSG_INSTALL_ABORTED="Установка отменена"
        MSG_KEYGEN_STILL_MISSING="ssh-keygen всё ещё не найден после установки"
        MSG_KEYGEN_INSTALLED="ssh-keygen установлен"
        MSG_SSHD_SETUP="sshd настроен на чтение authorized_keys"
        MSG_SSHD_ALREADY="sshd уже настроен на чтение authorized_keys"
        MSG_SSHD_RELOAD_FAIL="Не удалось перезагрузить sshd"
        MSG_SSH_RELOAD_FAIL="Не удалось перезагрузить sshd"
        MSG_ASK_SSH_PORT="Сменить SSH-порт? (Enter = пропустить, число = сменить): "
        MSG_PORT_INVALID="Некорректный порт (1-65535)"
        MSG_SSH_ALREADY="Порт %s уже активен"
        MSG_SSH_CONFIG_INVALID="Конфиг sshd невалиден — смена порта отменена"
        MSG_SSH_CHANGE_WARN="Меняю SSH-порт на %s: текущее соединение сохранится, новые подключения пойдут на новый порт."
        MSG_SSH_CHANGE_FAIL="Не удалось сменить SSH-порт, продолжаю"
        MSG_SSH_CHANGED="SSH-порт изменён на %s"
        MSG_SSH_LISTENING="sshd слушает порт %s"
        MSG_SSH_LISTEN_FAIL="sshd не подтверждён на порту %s"
        MSG_SSH_PORT_BUSY="Порт %s занят другим сервисом (не sshd) — смена отменена, иначе после перезагрузки SSH не поднимется"
        MSG_ASK_UFW_SSH="Открыть SSH-порт %s в UFW? [Y/n]: "
        MSG_UFW_SSH_SKIP="Правило для SSH не добавлено"
        MSG_UFW_SSH_OPEN="SSH-порт %s открыт в UFW"
        MSG_UFW_SSH_FAIL="Не удалось открыть SSH-порт %s в UFW"
        MSG_UFW_SSH_CLOSED="SSH-порт %s закрыт в UFW"
        MSG_UFW_SSH_CLOSE_FAIL="Не удалось закрыть SSH-порт %s в UFW"
        MSG_ASK_UFW_ENABLE="Включить UFW? [Y/n]: "
        MSG_UFW_ENABLE_SKIP="UFW не включён"
        MSG_UFW_ENABLED="UFW включён"
        MSG_UFW_ENABLE_FAIL="Не удалось включить UFW"
        MSG_UFW_ALREADY_ACTIVE="UFW уже активен"
        MSG_UFW_INSTALLING="UFW не установлен — устанавливаю..."
        MSG_UFW_INSTALLED="UFW установлен"
        MSG_UFW_INSTALL_FAIL="Не удалось установить UFW"
        MSG_ASK_PASSWORD_AUTH="Запретить вход по паролю? [Y/n]: "
        MSG_PASSWORD_AUTH_DISABLED="Вход по паролю запрещён"
        MSG_PASSWORD_AUTH_ALREADY="Вход по паролю уже запрещён"
        MSG_PASSWORD_AUTH_KEEP="Вход по паролю оставлен"
        MSG_DONE="Готово: %s (приватный ключ) и %s (публичный ключ)"
        MSG_DONE_MULTI="Готово: сгенерировано %s ключей в каталоге %s, имена от %s"
        MSG_COUNT_INVALID="Количество должно быть не меньше 1"
        MSG_EXPORT_HTTP_PORT="Порт для HTTP-экспорта (Enter = пропустить): "
        MSG_EXPORT_HTTP_INVALID_PORT="Некорректный порт (1024-65535)"
        MSG_EXPORT_HTTP_PORT_BUSY="Порт занят — выберите другой"
        MSG_EXPORT_HTTP_NO_PYTHON="python3 не найден — HTTP-экспорт недоступен"
        MSG_EXPORT_HTTP_START="Запускаю HTTP-сервер на порту %s"
        MSG_EXPORT_HTTP_RUNNING="HTTP-сервер запущен: %s"
        MSG_EXPORT_HTTP_TUNNEL="Доступ с компьютера: ssh -L %s:127.0.0.1:%s user@server -N"
        MSG_EXPORT_HTTP_STOP="Нажмите Enter, чтобы остановить сервер..."
        MSG_EXPORT_HTTP_STOPPED="HTTP-сервер остановлен"
    else
        HELP_USAGE="ssh-keys -n <name> [-o <dir>] [-s|--serve]"
        HELP_FLAGS=" -n <name>  key filename prefix (required)\n -o <dir>   directory for keys (default: ~/.ssh/keys)\n -s|--serve serve whole keys folder over HTTP only\n --clean-foreign  remove authorized_keys entries that have no key file (asks first, default No)\n --keep-foreign   keep such entries without asking"
        MSG_UNKNOWN_FLAG="Unknown flag:"
        MSG_ASK_NAME="Key filename (Enter = %s): "
        MSG_ASK_PASS="Key passphrase (Enter = none): "
        MSG_ASK_PASS_CONFIRM="Confirm passphrase (Enter = skip)"
        MSG_PASS_MISMATCH="Passphrases do not match — try again"
        MSG_ASK_GENERATE="Generate keys? [Y/n] (exit/close/clear = cancel): "
        MSG_GEN_CANCEL="Cancelled, nothing changed"
        MSG_GEN_INVALID="Invalid answer (y/n/exit/close/clear)"
        MSG_SYNC_ONLY="Sync only, no generation"
        MSG_SYNC_DONE="Sync complete"
        MSG_ASK_CLEAN_FOREIGN="authorized_keys contains keys with no matching file (%s). Delete them? [y/N]: "
        MSG_CLEAN_FOREIGN_KEPT="Foreign keys kept: %s"
        MSG_CLEAN_FOREIGN_AUTO="Foreign keys kept (no terminal to ask): %s"
        MSG_CLEAN_FOREIGN_REMOVED="Foreign keys removed: %s"
        MSG_AUTH_KEYS_BACKUP="authorized_keys backup: %s"
        MSG_AUTH_KEYS_BACKUP_FAIL="Failed to back up authorized_keys — write aborted"
        MSG_AUTH_KEYS_WRITE_FAIL="Failed to write authorized_keys"
        MSG_AUTH_KEYS_UPDATED="authorized_keys updated, keys from folder: %s"
        MSG_SYNC_NO_CHANGES="authorized_keys unchanged"
        MSG_SYNC_FAILED="authorized_keys sync failed"
        MSG_GEN_START="Generating key:"
        MSG_GEN_KEY="Private key:"
        MSG_GEN_PUB="Public key:"
        MSG_GEN_FAIL="Failed to generate key %s"
        MSG_GEN_FAIL_N="Failed to generate key %s (step %s/%s)"
        MSG_ROOT_REQUIRED="Root privileges required (sudo)"
        MSG_KEYGEN_MISSING="ssh-keygen not found"
        MSG_ASK_INSTALL_KEYGEN="Install openssh-client automatically? [Y/n]: "
        MSG_INSTALL_ABORTED="Installation aborted"
        MSG_KEYGEN_STILL_MISSING="ssh-keygen still not found after install"
        MSG_KEYGEN_INSTALLED="ssh-keygen installed"
        MSG_SSHD_SETUP="sshd configured to read authorized_keys"
        MSG_SSHD_ALREADY="sshd already configured to read authorized_keys"
        MSG_SSHD_RELOAD_FAIL="Failed to reload sshd"
        MSG_SSH_RELOAD_FAIL="Failed to reload sshd"
        MSG_ASK_SSH_PORT="Change SSH port? (Enter = skip, number = change): "
        MSG_PORT_INVALID="Invalid port (1-65535)"
        MSG_SSH_ALREADY="Port %s is already active"
        MSG_SSH_CONFIG_INVALID="sshd config invalid — port change aborted"
        MSG_SSH_CHANGE_WARN="Changing SSH port to %s: current connection stays, new connections go to the new port."
        MSG_SSH_CHANGE_FAIL="Failed to change SSH port, continuing"
        MSG_SSH_CHANGED="SSH port changed to %s"
        MSG_SSH_LISTENING="sshd is listening on port %s"
        MSG_SSH_LISTEN_FAIL="sshd not confirmed on port %s"
        MSG_SSH_PORT_BUSY="Port %s is in use by another service (not sshd) — change aborted, otherwise SSH would not start after reboot"
        MSG_ASK_UFW_SSH="Allow SSH port %s in UFW? [Y/n]: "
        MSG_UFW_SSH_SKIP="SSH rule not added"
        MSG_UFW_SSH_OPEN="SSH port %s opened in UFW"
        MSG_UFW_SSH_FAIL="Failed to open SSH port %s in UFW"
        MSG_UFW_SSH_CLOSED="SSH port %s closed in UFW"
        MSG_UFW_SSH_CLOSE_FAIL="Failed to close SSH port %s in UFW"
        MSG_ASK_UFW_ENABLE="Enable UFW? [Y/n]: "
        MSG_UFW_ENABLE_SKIP="UFW not enabled"
        MSG_UFW_ENABLED="UFW enabled"
        MSG_UFW_ENABLE_FAIL="Failed to enable UFW"
        MSG_UFW_ALREADY_ACTIVE="UFW is already active"
        MSG_UFW_INSTALLING="UFW not installed — installing..."
        MSG_UFW_INSTALLED="UFW installed"
        MSG_UFW_INSTALL_FAIL="Failed to install UFW"
        MSG_ASK_PASSWORD_AUTH="Disable password login? [Y/n]: "
        MSG_PASSWORD_AUTH_DISABLED="Password login disabled"
        MSG_PASSWORD_AUTH_ALREADY="Password login already disabled"
        MSG_PASSWORD_AUTH_KEEP="Password login kept"
        MSG_DONE="Done: %s (private key) and %s (public key)"
        MSG_DONE_MULTI="Done: %s keys generated in %s, names starting with %s"
        MSG_COUNT_INVALID="Count must be at least 1"
        MSG_EXPORT_HTTP_PORT="Port for HTTP export (Enter = skip): "
        MSG_EXPORT_HTTP_INVALID_PORT="Invalid port (1024-65535)"
        MSG_EXPORT_HTTP_PORT_BUSY="Port is in use — pick another"
        MSG_EXPORT_HTTP_NO_PYTHON="python3 not found — HTTP export unavailable"
        MSG_EXPORT_HTTP_START="Starting HTTP server on port %s"
        MSG_EXPORT_HTTP_RUNNING="HTTP server running at: %s"
        MSG_EXPORT_HTTP_TUNNEL="Access from your PC: ssh -L %s:127.0.0.1:%s user@server -N"
        MSG_EXPORT_HTTP_STOP="Press Enter to stop the server..."
        MSG_EXPORT_HTTP_STOPPED="HTTP server stopped"
    fi
}

main "$@"
