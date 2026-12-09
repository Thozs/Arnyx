#!/usr/bin/env bash
# backends/arch/arch.sh — dispatch: decide pacman vs aur, chama a função certa.
# "yay" é o nome da seção no .conf do usuário (não muda); "aur" é o vocabulário
# interno do código.

ARCH_SOURCES=(pacman aur)

PKG_DB_PATH="/var/lib/pacman/local"

backend_check_available() { command -v pacman >/dev/null 2>&1; }
backend_unavailable_msg() { echo "Isso não é um sistema Arch-based (pacman não encontrado)."; }

# Nomes genéricos que core.sh chama sempre (independente de manager
# escolhido) — aqui só apontam pras funções pacman_*/aur_* que já
# existem em sources/{pacman,aur}.sh.
primary_available()   { pacman_available "$@"; }
primary_search()      { pacman_search "$@"; }
primary_upgrade()     { pacman_upgrade "$@"; }
secondary_available() { aur_available "$@"; }
secondary_search()    { aur_search "$@"; }
secondary_upgrade()   { aur_upgrade "$@"; }

# Preenche INSTALLED_SET/INSTALLED_VER/EXPLICIT_SET a partir de
# `pacman -Qi` — parsing idêntico ao que core.sh fazia inline antes.
backend_populate_installed() {
    # Acelerador opcional em Go (tools/build-arn-query.sh): lê o banco local
    # direto. Se não existir ou falhar, segue pro parsing em Bash abaixo.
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
    # o último pacote da lista não tem linha em branco depois dele
    if [[ -n "$name" ]]; then
        INSTALLED_SET["$name"]=1
        INSTALLED_VER["$name"]="$ver"
        [[ "$reason" == Explicitly* ]] && EXPLICIT_SET["$name"]=1
    fi
}

# Pacotes "estrangeiros" (instalados via AUR/manual) — usado pelo
# `manage` pra rotular corretamente pacotes soltos.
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

# Retorna 0 se pkg tem versão mais nova disponível, 1 se está atualizado
# (ou se não foi possível checar). $1 = manager (pacman|yay/AUR).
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

    if [[ "$manager" == "pacman" ]]; then
        pacman_install_batch "${pkgs[@]}" && return 0
    else
        aur_install_batch "${pkgs[@]}" && return 0
    fi

    warn "Instalação em lote falhou, tentando pacote a pacote pra achar o culpado..."
    local pkg
    for pkg in "${pkgs[@]}"; do
        _is_installed "$pkg" || _install_pkg "$manager" "$pkg" || true
    done
}

# Descobre de uma vez onde cada pacote mora (repo oficial / AUR / nenhum),
# preenchendo RESOLVED[pkg]=pacman|aur|none|unknown. Sem o arn-query, deixa
# RESOLVED vazio e o core usa primary_available/secondary_available.
backend_resolve_batch() {
    RESOLVED=()
    command -v arn-query >/dev/null 2>&1 || return 0
    local _n _w
    while IFS=$'\t' read -r _n _w; do
        [[ -n "$_n" ]] && RESOLVED["$_n"]="$_w"
    done < <(arn-query resolve "$@" 2>/dev/null)
}
