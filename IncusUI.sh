#!/bin/bash
#
# Incus Web UI Installer v2.4
# Ubuntu 20.04+ | Debian 11+
#

set -e

export DEBIAN_FRONTEND=noninteractive
export DEBCONF_NONINTERACTIVE_SEEN=true

OS_ID=""; OS_VERSION=""; REPO_CODENAME=""; ARCH=""
# Файл os-release вынесен в переменную: так логику новых дистрибутивов можно
# проверить на симуляции (тест указывает свой файл), не имея самой системы.
OS_RELEASE_FILE="${OS_RELEASE_FILE:-/etc/os-release}"
# Ветки Zabbly в порядке предпочтения; первая доступная и используется.
ZABBLY_CANDIDATES=()
# incus ставим из самого дистрибутива (Debian), а не из чужой ветки Zabbly:
# так делаем, когда Zabbly ещё не публикует нашу ветку (например, Debian 14).
USE_DISTRO_INCUS=0
# Ветка Zabbly, из которой берём пакет UI (он лишь распаковывается в /opt).
UI_SUITE=""

# ─── Флаги ─────────────────────────────────────────
parse_flags() {
    while [[ $# -gt 0 ]]; do
        case $1 in --help|-h) echo "$HELP_USAGE"; echo "$HELP_NOFLAGS"; exit 0 ;;
        *) log_error "$MSG_UNKNOWN_FLAG $1"; exit 1 ;; esac
    done
}

# ─── Проверка root ─────────────────────────────────
check_root() { if [ "$EUID" -ne 0 ]; then log_error "$MSG_NO_ROOT"; exit 1; fi; }

# ─── Определение ОС ────────────────────────────────
check_os() {
    if [ ! -f "$OS_RELEASE_FILE" ]; then log_error "$MSG_NO_OS"; exit 1; fi
    # shellcheck disable=SC1090  # путь в переменной: так версии тестируются на симуляции
    . "$OS_RELEASE_FILE"
    OS_ID="$ID"; OS_VERSION="$VERSION_ID"
    log_info "$MSG_DETECTED $NAME $VERSION"

    ZABBLY_CANDIDATES=()
    case "$OS_ID" in
        debian)
            # Поддерживаются Debian 11 и новее; для будущих версий ветку не
            # угадываем, а проверяем реальное наличие в репозитории Zabbly.
            case "$OS_VERSION" in
                1[1-9]|[2-9][0-9]) : ;;
                *) log_error "$MSG_DEB_ONLY"; exit 1 ;;
            esac
            case "$OS_VERSION" in
                1[4-9]|[2-9][0-9])
                    log_warning "$MSG_NEW_DEB" "$OS_VERSION" "${VERSION_CODENAME:-?}"
                    ;;
            esac
            # Проверенные порядки для известных версий; для будущих — родная
            # ветка первой, дальше последние доступные.
            case "$OS_VERSION" in
                11) ZABBLY_CANDIDATES=(bullseye bookworm trixie) ;;
                12) ZABBLY_CANDIDATES=(bookworm trixie) ;;
                13) ZABBLY_CANDIDATES=(trixie bookworm) ;;
                *)
                    if [ -n "${VERSION_CODENAME:-}" ]; then
                        ZABBLY_CANDIDATES+=("$VERSION_CODENAME")
                    fi
                    ZABBLY_CANDIDATES+=(trixie bookworm)
                    ;;
            esac
            ;;
        ubuntu)
            case "$OS_VERSION" in
                20.04|22.04)
                    # Zabbly не публикует focal/bionic — ближайшая LTS-ветка jammy
                    ZABBLY_CANDIDATES=(jammy noble)
                    ;;
                24.04)
                    ZABBLY_CANDIDATES=(noble resolute)
                    ;;
                24.10|25.04|25.10)
                    # Не-LTS ветки Zabbly не публикует: родная → noble → jammy
                    if [ -n "${VERSION_CODENAME:-}" ]; then
                        ZABBLY_CANDIDATES+=("$VERSION_CODENAME")
                    fi
                    ZABBLY_CANDIDATES+=(noble jammy)
                    ;;
                26.04)
                    # 26.04 = resolute: у Zabbly уже есть, берём родную
                    ZABBLY_CANDIDATES=(resolute noble)
                    ;;
                2[7-9].*|3[0-9].*)
                    log_warning "$MSG_NEW_UBU" "$OS_VERSION"
                    if [ -n "${VERSION_CODENAME:-}" ]; then
                        ZABBLY_CANDIDATES+=("$VERSION_CODENAME")
                    fi
                    ZABBLY_CANDIDATES+=(resolute noble)
                    ;;
                *) log_error "$MSG_UBU_ONLY"; exit 1 ;;
            esac ;;
        *) log_error "$MSG_OS_ONLY"; exit 1 ;;
    esac

    ARCH=$(dpkg --print-architecture)
    if [ "$ARCH" != "amd64" ] && [ "$ARCH" != "arm64" ]; then
        log_error "$MSG_ARCH_UNSUP"; exit 1
    fi
}

# Есть ли у Zabbly ветка репозитория с таким кодовым именем.
zabbly_suite_available() {
    curl -fsSL --max-time 20 "https://pkgs.zabbly.com/incus/stable/dists/$1/Release" \
        -o /dev/null 2>/dev/null
}

# Выбираем источник пакетов.
# 1) Есть родная ветка Zabbly — идеальный случай (Debian 12/13, Ubuntu 22.04+).
# 2) Debian, для которой ветки ещё нет (например, 14/forky): пакеты из соседнего
#    релиза НЕ подходят — проверено на forky+trixie (не разрешаются libgpgme11t64
#    и другие библиотеки). Поэтому incus ставим из самого Debian, а UI берём
#    из архива Zabbly (он только распаковывается, зависимостей не требует).
# 3) Иначе — первая доступная ветка из списка (Ubuntu без своей ветки).
resolve_zabbly_suite() {
    local c native="${ZABBLY_CANDIDATES[0]:-}"
    if [ -n "$native" ] && zabbly_suite_available "$native"; then
        REPO_CODENAME="$native"
        UI_SUITE="$native"
        return 0
    fi
    if [ "$OS_ID" = "debian" ] && [ -n "$native" ]; then
        USE_DISTRO_INCUS=1
        for c in trixie bookworm jammy noble; do
            if zabbly_suite_available "$c"; then
                UI_SUITE="$c"
                break
            fi
        done
        log_warning "$MSG_DISTRO_INCUS" "$OS_VERSION" "$native" "${UI_SUITE:-?}"
        return 0
    fi
    for c in ${ZABBLY_CANDIDATES[@]+"${ZABBLY_CANDIDATES[@]}"}; do
        if [ -z "$c" ]; then
            continue
        fi
        if zabbly_suite_available "$c"; then
            REPO_CODENAME="$c"
            UI_SUITE="$c"
            if [ -n "$native" ] && [ "$c" != "$native" ]; then
                log_warning "$MSG_REPO_FALLBACK" "$native" "$c"
            fi
            return 0
        fi
    done
    log_error "$MSG_REPO_NO_SUITE" "${native:-?}"
    exit 1
}

# ─── Репозиторий Zabbly ────────────────────────────
add_zabbly_repo() {
    if [ "$USE_DISTRO_INCUS" -eq 1 ]; then
        log_info "$MSG_DISTRO_INCUS_SKIP_REPO"
        return 0
    fi
    log_info "$MSG_REPO_ADD"
    mkdir -p /etc/apt/keyrings
    curl -fsSL https://pkgs.zabbly.com/key.asc -o /etc/apt/keyrings/zabbly.asc
    resolve_zabbly_suite
    cat > /etc/apt/sources.list.d/zabbly-incus-stable.sources <<EOF
Enabled: yes
Types: deb
URIs: https://pkgs.zabbly.com/incus/stable
Suites: ${REPO_CODENAME}
Components: main
Architectures: ${ARCH}
Signed-By: /etc/apt/keyrings/zabbly.asc
EOF
    if ! apt-get update -qq; then
        log_error "$MSG_REPO_FAIL"
        exit 1
    fi
    log_success "$MSG_REPO_OK"
}

# ─── Установка Incus ───────────────────────────────
install_incus() {
    if [ "$USE_DISTRO_INCUS" -eq 1 ]; then
        log_info "$MSG_INSTALL_DISTRO_INCUS"
        if ! apt-get install -y incus; then
            log_error "$MSG_DISTRO_INCUS_FAIL"
            exit 1
        fi
        log_success "$MSG_INCUS_OK"
        return 0
    fi
    log_info "$MSG_INSTALL_INCUS"
    apt-get install -y incus
    log_success "$MSG_INCUS_OK"
}

# ─── Установка UI ──────────────────────────────────
install_ui() {
    log_info "$MSG_INSTALL_UI"

    # При установке incus из дистрибутива пакета UI в его репозиториях нет —
    # сразу идём путём «скачать архив Zabbly и распаковать» (файлы статические).
    if [ "$USE_DISTRO_INCUS" -eq 0 ]; then
        if apt-get install -y incus-ui-canonical 2>&1; then
            log_success "$MSG_UI_OK"
            return 0
        fi
    fi

    log_warning "$MSG_UI_FALLBACK"
    local TMPD="/tmp/incus-ui-work"
    mkdir -p "$TMPD" && cd "$TMPD"

    curl -fsSL https://pkgs.zabbly.com/key.asc | gpg --dearmor -o /etc/apt/keyrings/zabbly-ui-temp.gpg || {
        log_error "$MSG_UI_NO_GPG"; cd /; rm -rf "$TMPD"; exit 1
    }

    cat > /etc/apt/sources.list.d/zabbly-ui-temp.list <<EOF
deb [signed-by=/etc/apt/keyrings/zabbly-ui-temp.gpg] https://pkgs.zabbly.com/incus/stable ${UI_SUITE:-noble} main
EOF

    apt-get update -qq

    if ! apt-get download incus-ui-canonical 2>&1; then
        log_error "$MSG_UI_NO_PKG"
        cd /; rm -rf "$TMPD"
        rm -f /etc/apt/sources.list.d/zabbly-ui-temp.list /etc/apt/keyrings/zabbly-ui-temp.gpg
        exit 1
    fi

    mkdir -p extract
    dpkg-deb -x incus-ui-canonical*.deb extract

    if [ -d "extract/opt/incus/ui" ]; then
        mkdir -p /opt/incus/ui
        cp -r extract/opt/incus/ui/* /opt/incus/ui/
        log_success "$MSG_UI_OK"
    else
        log_error "$MSG_UI_NO_FILES"
        cd /; rm -rf "$TMPD"
        rm -f /etc/apt/sources.list.d/zabbly-ui-temp.list /etc/apt/keyrings/zabbly-ui-temp.gpg
        exit 1
    fi

    cd /; rm -rf "$TMPD"
    rm -f /etc/apt/sources.list.d/zabbly-ui-temp.list /etc/apt/keyrings/zabbly-ui-temp.gpg
    apt-get update -qq
}

# ─── Проверка ──────────────────────────────────────
verify() {
    log_info "$MSG_VERIFY"
    if ! command -v incus &>/dev/null; then log_error "$MSG_INCUS_MISSING"; exit 1; fi
    log_success "$MSG_VERIFY_OK"
}

# ─── Финальный вывод ──────────────────────────────
print_info() {
    echo ""
    echo -e "${GREEN}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
    echo -e "${GREEN}     $MSG_FINISHED     ${NC}"
    echo -e "${GREEN}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
    echo ""
    echo "$MSG_INIT:  incus admin init"
    echo "$MSG_LAUNCH: incus webui"
    echo ""
}

# ─── Cleanup ──────────────────────────────────────
cleanup() { local rc=$?; if [ $rc -ne 0 ]; then log_error "$MSG_ERROR $rc"; fi; }

# ─── Главная ──────────────────────────────────────
main() {
    init_lang
    trap cleanup EXIT
    parse_flags "$@"

    echo ""
    echo -e "${GREEN}╔════════════════════════════════════════╗${NC}"
    echo -e "${GREEN}║     Incus Web UI Installer v2.4        ║${NC}"
    echo -e "${GREEN}║     Ubuntu 20.04+ | Debian 11+         ║${NC}"
    echo -e "${GREEN}╚════════════════════════════════════════╝${NC}"
    echo ""

    check_root; check_os
    add_zabbly_repo; install_incus; install_ui
    verify; print_info
}

# ─── Оформление вывода ─────────────────────────────
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; NC='\033[0m'
log_info()    { echo -e "${GREEN}>>> [Incus]${NC} $1" >&2; }
log_success() { echo -e "${GREEN}>>> [Incus]${NC} ✅ $1" >&2; }
log_warning() { echo -e "${YELLOW}>>> [Incus]${NC} ⚠️  $1" >&2; }
log_error()   { echo -e "${RED}>>> [Incus]${NC} ❌ $1" >&2; }

# ─── Локализация ─────────────────────────────────────
init_lang() {
    if [[ "$LANG" == ru_RU* ]]; then
        HELP_USAGE="Использование: $0"
        HELP_NOFLAGS="  Устанавливает Incus + IncusUI"
        MSG_UNKNOWN_FLAG="Неизвестный флаг:"
        MSG_NO_ROOT="Требуется root (sudo)"
        MSG_NO_OS="Не удалось определить ОС"
        MSG_DETECTED="Обнаружена:"
        MSG_DEB_ONLY="Поддерживается Debian 11 и новее"
        MSG_UBU_ONLY="Поддерживается Ubuntu 20.04 и новее"
        MSG_OS_ONLY="Требуется Debian или Ubuntu"
        MSG_ARCH_UNSUP="Требуется amd64 или arm64"
        MSG_NEW_DEB="Debian %s (%s): новой ветки у Zabbly может ещё не быть — проверю и при необходимости откачусь на последнюю доступную"
        MSG_NEW_UBU="Ubuntu %s: используется последняя известная ветка Zabbly (noble)"
        MSG_REPO_FALLBACK="Zabbly не публикует ветку %s — использую %s"
        MSG_REPO_NO_SUITE="Zabbly не публикует ни одну подходящую ветку (%s) — установка невозможна"
        MSG_DISTRO_INCUS="Zabbly ещё не публикует ветку %s (%s): incus ставлю из самого Debian, UI — из архива Zabbly (%s)"
        MSG_DISTRO_INCUS_SKIP_REPO="Репозиторий Zabbly не нужен: incus ставится из репозиториев Debian"
        MSG_INSTALL_DISTRO_INCUS="Установка incus из репозиториев Debian..."
        MSG_DISTRO_INCUS_FAIL="Не удалось установить incus из репозиториев Debian"
        MSG_REPO_FAIL="Не удалось обновить список пакетов (сеть или сторонний репозиторий)"
        MSG_REPO_ADD="Добавление репозитория Zabbly..."
        MSG_REPO_OK="Репозиторий добавлен"
        MSG_INSTALL_INCUS="Установка Incus..."
        MSG_INCUS_OK="Incus установлен"
        MSG_INSTALL_UI="Установка UI..."
        MSG_UI_OK="UI установлен"
        MSG_UI_FALLBACK="apt install не сработал, пробую установку из архива..."
        MSG_UI_NO_GPG="Не удалось скачать GPG ключ"
        MSG_UI_NO_PKG="Не удалось скачать пакет incus-ui-canonical"
        MSG_UI_NO_FILES="Файлы UI не найдены в пакете"
        MSG_VERIFY="Проверка установки..."
        MSG_INCUS_MISSING="incus не найден"
        MSG_VERIFY_OK="Проверка завершена"
        MSG_FINISHED="Incus Web UI успешно установлен!"
        MSG_INIT="Инициализация"
        MSG_LAUNCH="UI запуск"
        MSG_ERROR="Ошибка установки (код:"
    else
        HELP_USAGE="Usage: $0"
        HELP_NOFLAGS="  Installs Incus + IncusUI"
        MSG_UNKNOWN_FLAG="Unknown flag:"
        MSG_NO_ROOT="Root required (sudo)"
        MSG_NO_OS="Failed to detect OS"
        MSG_DETECTED="Detected:"
        MSG_DEB_ONLY="Only Debian 11 or newer supported"
        MSG_UBU_ONLY="Only Ubuntu 20.04 or newer supported"
        MSG_OS_ONLY="Debian or Ubuntu required"
        MSG_ARCH_UNSUP="Only amd64 or arm64 supported"
        MSG_NEW_DEB="Debian %s (%s): Zabbly may not have this suite yet — will check and fall back to the newest available"
        MSG_NEW_UBU="Ubuntu %s: using the newest known Zabbly suite (noble)"
        MSG_REPO_FALLBACK="Zabbly does not publish suite %s — using %s instead"
        MSG_REPO_NO_SUITE="Zabbly publishes none of the suitable suites (%s) — cannot install"
        MSG_DISTRO_INCUS="Zabbly does not publish suite %s (%s) yet: installing incus from Debian itself, UI from the Zabbly archive (%s)"
        MSG_DISTRO_INCUS_SKIP_REPO="Zabbly repository not needed: incus comes from Debian repositories"
        MSG_INSTALL_DISTRO_INCUS="Installing incus from Debian repositories..."
        MSG_DISTRO_INCUS_FAIL="Failed to install incus from Debian repositories"
        MSG_REPO_FAIL="apt update failed (network or a third-party repository)"
        MSG_REPO_ADD="Adding Zabbly repository..."
        MSG_REPO_OK="Repository added"
        MSG_INSTALL_INCUS="Installing Incus..."
        MSG_INCUS_OK="Incus installed"
        MSG_INSTALL_UI="Installing UI..."
        MSG_UI_OK="UI installed"
        MSG_UI_FALLBACK="apt install failed, trying archive install..."
        MSG_UI_NO_GPG="Failed to download GPG key"
        MSG_UI_NO_PKG="Failed to download incus-ui-canonical package"
        MSG_UI_NO_FILES="UI files not found in package"
        MSG_VERIFY="Verifying installation..."
        MSG_INCUS_MISSING="incus not found"
        MSG_VERIFY_OK="Verification complete"
        MSG_FINISHED="Incus Web UI successfully installed!"
        MSG_INIT="Initialize"
        MSG_LAUNCH="Launch UI"
        MSG_ERROR="Installation error (code:"
    fi
}

main "$@"
