#!/usr/bin/env bash

ARCH_SOURCES=(pacman aur)

PKG_DB_PATH="/var/lib/pacman/local"

backend_check_available() { command -v pacman >/dev/null 2>&1; }
backend_unavailable_msg() { echo "Isso não é um sistema Arch-based (pacman não encontrado)."; }

primary_available()   { pacman_available "$@"; }
primary_search()      { pacman_search "$@"; }
primary_upgrade()     { pacman_upgrade "$@"; }
secondary_available() { aur_available "$@"; }
secondary_search()    { aur_search "$@"; }
secondary_upgrade()   { aur_upgrade "$@"; }
backend_has_secondary() { return 0; }

backend_populate_installed() {
    if command -v arn-query >/dev/null 2>&1; then
        local _out _n _v _e
        if _out="$(arn-query installed 2>/dev/null)" && [[ -n "$_out" ]]; then
            while IFS=$'\t' read -r _n _v _e; do
                [[ -z "$_n" ]] && continue
                INSTALLED_SET["$_n"]=1
                INSTALLED_VER["$_n"]="$_v"
                [[ "$_e" == 1 ]] && EXPLICIT_SET["$_n"]=1
            done <<< "$_out"
            return 0
        fi
    fi

    local name="" ver="" reason=""
    while IFS= read -r line; do
        case "$line" in
            Name*)              name="${line#*: }" ;;
            Version*)           ver="${line#*: }"  ;;
            "Install Reason"*)  reason="${line#*: }" ;;
            "")
                if [[ -n "$name" ]]; then
                    INSTALLED_SET["$name"]=1
                    INSTALLED_VER["$name"]="$ver"
                    [[ "$reason" == Explicitly* ]] && EXPLICIT_SET["$name"]=1
                fi
                name=""; ver=""; reason=""
                ;;
        esac
    done < <(LC_ALL=C pacman -Qi)
    if [[ -n "$name" ]]; then
        INSTALLED_SET["$name"]=1
        INSTALLED_VER["$name"]="$ver"
        [[ "$reason" == Explicitly* ]] && EXPLICIT_SET["$name"]=1
    fi
}

backend_foreign_list() { LC_ALL=C pacman -Qmq 2>/dev/null; }

pkg_installed_now() { pacman -Q "$1" &>/dev/null; }
pkg_remove()        { sudo pacman -Rns "$1"; }
pkg_remove_force()  { sudo pacman -Rns --noconfirm "$1"; }

pkg_install_reason() {
    LC_ALL=C pacman -Qi "$1" 2>/dev/null | awk -F': ' '/^Install Reason/{print $2; exit}'
}

pkg_reverse_deps() {
    command -v pactree &>/dev/null || return 1
    pactree -r "$1" 2>/dev/null | tail -n +2
}

pkg_reverse_deps_tool_hint() {
    echo "pactree não encontrado (pacote pacman-contrib). Instale pra ver quem depende dele: arn install pacman-contrib"
}

pkg_unmask() {
    die "'arn unmask' não se aplica ao Arch — pacman não tem o conceito de mask/unmask do Portage."
}

pkg_outdated() {
    local manager="$1" pkg="$2"
    if [[ "$manager" == "pacman" ]]; then
        [[ -n "$(LC_ALL=C pacman -Qu "$pkg" 2>/dev/null)" ]]
    else
        local helper; helper="$(aur_detect_helper)"
        [[ -n "$helper" ]] && command -v "$helper" >/dev/null 2>&1 && \
            [[ -n "$(LC_ALL=C "$helper" -Qu "$pkg" 2>/dev/null)" ]]
    fi
}

_install_pkg() {
    local manager="$1" pkg="$2" keep_on_fail="${3:-0}"
    if [[ "$manager" == "pacman" ]]; then
        pacman_install "$pkg" && return 0
    else
        aur_install "$pkg" && return 0
    fi

    if (( keep_on_fail )); then
        warn "Falha ao instalar/atualizar '$pkg' (mantido no .conf)."
        return 1
    fi

    warn "Instalação de '$pkg' falhou. Removendo do .conf..."
    _remove_from_conf "$pkg"
    err "'$pkg' não foi encontrado ou houve erro. Nome removido da lista."
    return 1
}

_install_batch() {
    local manager="$1"; shift
    local pkgs=("$@")
    (( ${#pkgs[@]} )) || return 0

    local batch_rc=0
    if [[ "$manager" == "pacman" ]]; then
        pacman_install_batch "${pkgs[@]}" || batch_rc=$?
    else
        aur_install_batch "${pkgs[@]}" || batch_rc=$?
    fi
    (( batch_rc == 0 )) && return 0
    if (( batch_rc == 130 )); then
        info "Instalação cancelada ou interrompida."
        return 1
    fi

    local reply=""
    read -r -p "$(echo -e "${YELLOW}?${NC} Lote não concluído. Tentar um por um? [s/N] ")" reply
    [[ "$reply" =~ ^[sS]$ ]] || { info "Instalação cancelada."; return 1; }
    local pkg rc=0
    for pkg in "${pkgs[@]}"; do
        _is_installed "$pkg" || _install_pkg "$manager" "$pkg" "${BATCH_KEEP:-0}" || rc=1
    done
    return "$rc"
}

backend_resolve_batch() {
    RESOLVED=()
    command -v arn-query >/dev/null 2>&1 || return 0
    local _n _w
    while IFS=$'\t' read -r _n _w; do
        [[ -n "$_n" ]] && RESOLVED["$_n"]="$_w"
    done < <(arn-query resolve "$@" 2>/dev/null)
}
