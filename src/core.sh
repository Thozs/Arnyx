#!/usr/bin/env bash
# ============================================================
#  src/core.sh — núcleo do arn (editado à mão)
#
#  Este arquivo NÃO é o binário final. tools/build-arn.sh concatena
#  backends/arch/arch.sh + backends/arch/sources/{pacman,aur}.sh +
#  este arquivo, nessa ordem, e gera bin/arn. bin/arn NÃO é commitado
#  (está no .gitignore) — os bootstraps rodam build-arn.sh antes de
#  instalar. Editar aqui, rodar ./tools/build-arn.sh, testar via
#  ./bin/arn.
#
#  arn — Arnyx: gerenciador declarativo de pacotes para CachyOS
#  Inspirado no estilo NixOS: declare, sync, pronto.
# ============================================================

set -uo pipefail

CONF="${XDG_CONFIG_HOME:-$HOME/.config}/arnyx/packages.conf"
LOCK="${XDG_CONFIG_HOME:-$HOME/.config}/arnyx/packages.lock"

# Aspas ANSI-C ($'...') gravam o byte de ESC de verdade na variável,
# então funciona tanto em `echo -e` quanto em `cat` (heredoc do usage()).
RED=$'\033[0;31m'; GREEN=$'\033[0;32m'; YELLOW=$'\033[1;33m'
BLUE=$'\033[0;34m'; CYAN=$'\033[0;36m'; BOLD=$'\033[1m'; NC=$'\033[0m'

VERSION="0.8.0"

info()   { echo -e "${CYAN}::${NC} $*"; }
ok()     { echo -e "${GREEN}✓${NC} $*"; }
warn()   { echo -e "${YELLOW}⚠${NC}  $*"; }
err()    { echo -e "${RED}✗${NC}  $*" >&2; }
header() { echo -e "\n${BOLD}${BLUE}══ $* ══${NC}"; }
die()    { err "$*"; exit 1; }

backend_check_available || die "$(backend_unavailable_msg)"
[[ "$EUID" -ne 0 ]] || die "Não rode o arn como root — os arquivos de cache/config seriam criados como root e quebrariam as permissões pro uso normal (sem sudo) depois."

need_conf() {
    [[ -f "$CONF" ]] || die "Arquivo de configuração não encontrado: $CONF\n   Rode: arn init"
}

# Aviso passivo: se existirem ._cfg* pendentes em /etc/portage (Gentoo),
# avisa o usuário no fim dos comandos principais. No Arch nunca dispara
# (não tem /etc/portage). São propostas de alteração que o Portage
# gravou e ainda não foram aplicadas — o usuário decide quando/quais
# revisar (etc-update ou dispatch-conf).
_check_pending_cfg() {
    (( ${_CFG_CHECKED:-0} )) && return 0
    [[ -d /etc/portage ]] || return 0
    _CFG_CHECKED=1
    local n
    n="$(find /etc/portage -type f -name '._cfg*' 2>/dev/null | wc -l)"
    (( n > 0 )) || return 0
    echo
    warn "Existem $n arquivo(s) pendente(s) em /etc/portage pra revisar."
    info "Rode: sudo etc-update   (ou: sudo dispatch-conf)"
}

# Toda invocação do pacman -Q* recarrega o banco local inteiro (é
# assim que o libalpm funciona por baixo, independe das flags usadas)
# — caro em HDD. Guardamos o resultado em disco e só refazemos a
# varredura se o banco local do pacman mudou desde a última vez
# (instalou/removeu algo), usando o mtime do diretório como gatilho.
CACHE_DIR="${XDG_CACHE_HOME:-$HOME/.cache}/arnyx"
CACHE_FILE="$CACHE_DIR/installed.cache"
# PKG_DB_PATH é definido pelo backend (arch.sh/gentoo.sh), concatenado
# antes deste arquivo por tools/build-arn.sh.

declare -A INSTALLED_SET=()
declare -A INSTALLED_VER=()
declare -A EXPLICIT_SET=()
declare -A RESOLVED=()   # pkg -> pacman|aur|none|unknown (backend_resolve_batch, opcional)

_installed_cache_valid() {
    [[ -f "$CACHE_FILE" ]] || return 1
    local db_mtime cache_mtime
    db_mtime=$(stat -c %Y "$PKG_DB_PATH" 2>/dev/null) || return 1
    cache_mtime=$(head -n1 "$CACHE_FILE" 2>/dev/null)
    [[ -n "$cache_mtime" && "$db_mtime" == "$cache_mtime" ]]
}

_write_installed_cache() {
    mkdir -p "$CACHE_DIR" 2>/dev/null
    local db_mtime; db_mtime=$(stat -c %Y "$PKG_DB_PATH" 2>/dev/null) || return
    {
        echo "$db_mtime"
        local name exp
        for name in "${!INSTALLED_SET[@]}"; do
            exp=0
            [[ -n "${EXPLICIT_SET[$name]:-}" ]] && exp=1
            printf '%s\t%s\t%s\n' "$name" "${INSTALLED_VER[$name]}" "$exp"
        done
    } > "$CACHE_FILE" 2>/dev/null
}

_load_installed_set() {
    INSTALLED_SET=(); INSTALLED_VER=(); EXPLICIT_SET=()

    if _installed_cache_valid; then
        local name ver exp
        while IFS=$'\t' read -r name ver exp; do
            [[ -z "$name" ]] && continue
            INSTALLED_SET["$name"]=1
            INSTALLED_VER["$name"]="$ver"
            [[ "$exp" == 1 ]] && EXPLICIT_SET["$name"]=1
        done < <(tail -n +2 "$CACHE_FILE")
        return
    fi

    # backend_populate_installed (definido em backends/<distro>/*.sh) faz
    # o parsing específico do gerenciador e preenche INSTALLED_SET,
    # INSTALLED_VER e EXPLICIT_SET diretamente — o formato de "pacote
    # instalado" difere demais entre pacman -Qi e qlist -Iv pra ter um
    # parser genérico aqui.
    backend_populate_installed

    _write_installed_cache
}
_is_installed() { [[ -n "${INSTALLED_SET[$1]:-}" ]]; }

get_section() {
    local section="$1"
    awk -v sec="$section" '
        /^\[/ { in_sec = ($0 == "["sec"]") ; next }
        in_sec && /^[^#[:space:]]/ { print $1 }
    ' "$CONF"
}

_remove_from_conf() {
    local pkg="$1" tmp
    tmp="$(mktemp)"
    # grep retorna 1 quando nenhuma linha bate (i.e. o .conf era só
    # esse pacote) — sem o "|| true", o "&& mv" seria cortado e a
    # remoção não aconteceria. -- protege contra pkg começando com '-'.
    grep -Fxv -- "$pkg" "$CONF" > "$tmp" || true
    mv "$tmp" "$CONF"
}

# Insere a linha no fim da seção indicada, criando a seção se faltar.
# $3 opcional: comentário gravado na linha acima (ex: aviso de nome
# não verificado). Linhas de comentário são ignoradas por get_section.
_add_to_conf() {
    local manager="$1" pkg="$2" comment="${3:-}" tmp
    tmp="$(mktemp)"
    awk -v sec="$manager" -v pkg="$pkg" -v cmt="$comment" '
        function emit() { if (cmt != "") print "# " cmt; print pkg }
        $0 == "["sec"]" { print; in_sec=1; found=1; next }
        in_sec && /^\[/ { emit(); in_sec=0 }
        { print }
        END {
            if (in_sec) emit()
            # Seção nunca existiu no arquivo (ex: .conf criado antes do
            # backend atual, ou com nome de seção diferente) — sem isso
            # o pacote simplesmente sumia em silêncio, sem erro nenhum.
            else if (!found) { print "[" sec "]"; emit() }
        }
    ' "$CONF" > "$tmp" && mv "$tmp" "$CONF"
}

# _install_pkg e _install_batch agora vêm de backends/arch/arch.sh
# (concatenado aqui dentro por tools/build-arn.sh antes deste ponto).

cmd_init() {
    local dir; dir="$(dirname "$CONF")"
    mkdir -p "$dir"

    if [[ -f "$CONF" ]]; then
        warn "Configuração já existe em: $CONF"
        return
    fi

    cat > "$CONF" << 'EOF'
# arnyx — packages.conf
# Declare seus pacotes aqui e rode "sync" para instalar
# ou "rebuild" para sincronização completa (instala + remove).
#
# Regras:
#   • Um pacote por linha
#   • Linhas com # são comentários
#   • Seção [pacman] → instalado com pacman
#   • Seção [yay]    → instalado com yay (AUR)
# ─────────────────────────────────────────────────────────────

[pacman]

[yay]
EOF

    ok "Configuração criada em: $CONF"
    info "Rode 'arn manage' para adotar os pacotes já instalados no sistema,"
    info "ou edite o arquivo manualmente e rode 'sync' para aplicar."
}

cmd_add() {
    local manager="${1:-}"; shift || true
    local pkg
    [[ "$manager" == "pacman" || "$manager" == "yay" ]] \
        || die "Uso: add <pacman|yay> <pacote> [pacote2 ...]"
    (( $# )) || die "Informe ao menos um pacote."
    need_conf

    for pkg in "$@"; do
        if get_section "$manager" | grep -qx "$pkg"; then
            warn "'$pkg' já está na seção [$manager]"
            continue
        fi

        _add_to_conf "$manager" "$pkg"
        ok "Adicionado '$pkg' à seção [$manager] no .conf"

        info "Instalando $pkg..."
        _install_pkg "$manager" "$pkg" || true
    done

    _write_lock_from_conf
    _check_pending_cfg
}

_resolve_pkg_name() {
    local manager="$1" pkg="$2"
    if [[ "$manager" == "yay" ]]; then
        local helper; helper="$(aur_detect_helper)"
        command -v "$helper" >/dev/null 2>&1 || { err "'$helper' não encontrado. Instale o helper AUR antes de continuar."; return 1; }
        "$helper" -Si "$pkg" &>/dev/null && { echo "$pkg"; return 0; }
    else
        primary_available "$pkg" && { echo "$pkg"; return 0; }
    fi
    return 1
}

_search_similar_names() {
    local manager="$1" pkg="$2"
    if [[ "$manager" == "yay" ]]; then
        local helper; helper="$(aur_detect_helper)"
        command -v "$helper" >/dev/null 2>&1 || return 0
        "$helper" -Ss "$pkg" 2>/dev/null | awk '/^[a-zA-Z0-9_.+-]+\// {print $1}' | cut -d/ -f2 | head -n 8
    else
        primary_search "$pkg" 2>/dev/null | cut -f2 | head -n 8
    fi
}

# Usado pelo `manage` ao apertar A. Primeiro tenta confirmar que o
# nome ainda existe no repo/AUR (pacman -Si/yay -Si); se não existir
# mais (renomeado, órfão, ou instalado manualmente via pacman -U),
# busca nomes parecidos e deixa você escolher o certo, ou manter o
# original marcado como "não verificado", ou pular a adoção.
_adopt_pkg() {
    local manager="$1" pkg="$2"

    if get_section "$manager" | grep -qx "$pkg"; then
        warn "'$pkg' já está na seção [$manager]"
        return
    fi

    local resolved
    if resolved=$(_resolve_pkg_name "$manager" "$pkg"); then
        _add_to_conf "$manager" "$resolved"
        ok "Adotado '$resolved' na seção [$manager] (já estava instalado, sem reinstalar)"
        return
    fi

    warn "'$pkg' não encontrado com esse nome exato no repo/AUR. Buscando parecidos..."
    local candidates=()
    mapfile -t candidates < <(_search_similar_names "$manager" "$pkg")

    local options=() c
    for c in "${candidates[@]:-}"; do
        [[ -n "$c" && "$c" != "$pkg" ]] && options+=("$c")
    done
    options+=("$pkg   [manter nome original, sem verificar]")
    options+=("[pular — não adotar]")

    local chosen
    chosen=$(printf '%s\n' "${options[@]}" | fzf --header "Nome real pra '$pkg'? (repo/AUR pode ter renomeado)")
    [[ -z "$chosen" || "$chosen" == "[pular"* ]] && { warn "Adoção de '$pkg' pulada."; return; }

    local final_name="${chosen%% *}"

    if [[ "$final_name" == "$pkg" ]]; then
        _add_to_conf "$manager" "$pkg" "não verificado no repo/AUR ao adotar"
        ok "Adotado '$pkg' na seção [$manager] (marcado como não verificado)"
    else
        _add_to_conf "$manager" "$final_name"
        ok "Adotado como '$final_name' na seção [$manager]"
        warn "O pacote instalado no sistema ainda se chama '$pkg'. Rode 'pks' pra instalar '$final_name', e confira se são a mesma coisa antes de remover '$pkg' manualmente."
    fi
}

# Chamado pelo cmd_install quando o pacote JÁ está no .conf. Trata
# 3 situações: não instalado, instalado+desatualizado, instalado+ok.
# Em qualquer falha, NUNCA remove do .conf (keep_on_fail=1) — o
# usuário não pediu pra remover.
_try_upgrade_pkg() {
    local manager="$1" pkg="$2"

    if ! pkg_installed_now "$pkg"; then
        info "'$pkg' está no .conf mas não está instalado — instalando..."
        _install_pkg "$manager" "$pkg" 1 || true
        return
    fi

    if pkg_outdated "$manager" "$pkg"; then
        warn "'$pkg' está desatualizado."
        local reply
        read -r -p "$(echo -e "${YELLOW}?${NC} Atualizar agora? [s/N] ")" reply
        if [[ "$reply" =~ ^[sS]$ ]]; then
            info "Atualizando '$pkg'..."
            _install_pkg "$manager" "$pkg" 1 || true
        else
            info "Mantido como está — nada foi alterado."
        fi
    else
        ok "'$pkg' já está no .conf e atualizado."
    fi
}

# Instala vários pacotes NOVOS de uma fonte numa chamada só (uma única
# confirmação do pacman/yay em vez de uma por pacote). Grava todos no
# .conf antes; o que não ficar instalado depois (recusou, falhou) sai do
# .conf de novo. Sem fallback pacote-a-pacote: se você disse "não" no
# prompt, não faz sentido perguntar de novo.
_install_new_batch() {
    local manager="$1"; shift
    local pkgs=("$@") pkg
    (( ${#pkgs[@]} )) || return 0

    for pkg in "${pkgs[@]}"; do
        get_section "$manager" | grep -qx -- "$pkg" && continue
        _add_to_conf "$manager" "$pkg"
        ok "Adicionado '$pkg' à seção [$manager] no .conf"
    done

    info "Instalando ${#pkgs[@]} pacote(s) via $manager: ${pkgs[*]}"
    if [[ "$manager" == "pacman" ]]; then
        pacman_install_batch "${pkgs[@]}" || true
    else
        aur_install_batch "${pkgs[@]}" || true
    fi

    # Uma chamada só pra saber quais ficaram instalados (em vez de um
    # pacman -Q por pacote).
    local -A got=()
    local name
    while IFS= read -r name; do
        [[ -n "$name" ]] && got["$name"]=1
    done < <(LC_ALL=C pacman -Qq "${pkgs[@]}" 2>/dev/null)

    for pkg in "${pkgs[@]}"; do
        [[ -n "${got[$pkg]:-}" ]] && continue
        warn "'$pkg' não foi instalado. Removendo do .conf..."
        _remove_from_conf "$pkg"
    done
}

# Não precisa saber se o pacote é do repo oficial ou do AUR —
# o comando checa nos dois e adiciona no lugar certo sozinho.
# Pacotes novos são juntados e instalados em lote (1 confirmação por fonte).
cmd_install() {
    (( $# )) || die "Uso: install <pacote> [pacote2 ...]"
    need_conf

    # Backends que sabem resolver vários nomes de uma vez (arn-query) preenchem
    # RESOLVED; sem isso, cada pacote é checado um a um, como antes.
    RESOLVED=()
    declare -F backend_resolve_batch >/dev/null && backend_resolve_batch "$@"

    local pkg where new_pac=() new_yay=()
    for pkg in "$@"; do
        if get_section "pacman" | grep -qx -- "$pkg"; then
            _try_upgrade_pkg "pacman" "$pkg"
            continue
        fi
        if get_section "yay" | grep -qx -- "$pkg"; then
            _try_upgrade_pkg "yay" "$pkg"
            continue
        fi

        where="${RESOLVED[$pkg]:-}"
        if [[ "$where" != pacman && "$where" != aur && "$where" != none ]]; then
            if primary_available "$pkg"; then where=pacman
            elif secondary_available "$pkg"; then where=aur
            else where=none; fi
        fi

        case "$where" in
            pacman)
                info "'$pkg' encontrado no repo oficial → pacman"
                new_pac+=("$pkg") ;;
            aur)
                info "'$pkg' encontrado no AUR → yay"
                new_yay+=("$pkg") ;;
            *)
                err "'$pkg' não encontrado nem no repo oficial nem no AUR." ;;
        esac
    done

    (( ${#new_pac[@]} )) && _install_new_batch "pacman" "${new_pac[@]}"
    (( ${#new_yay[@]} )) && _install_new_batch "yay" "${new_yay[@]}"
    (( ${#new_pac[@]} + ${#new_yay[@]} )) && _write_lock_from_conf

    _check_pending_cfg
}

# _search_repo/_search_aur agora são pacman_search/aur_search, vindas
# de backends/arch/sources/{pacman,aur}.sh.

# Busca unificada repo oficial + AUR num menu fzf só. TAB/espaço marca
# vários, Enter instala os marcados delegando pro 'cmd_install' (que já
# resolve pacman vs AUR sozinho por pacote) — fecha o ciclo
# descobrir → declarar num comando só.
cmd_search() {
    (( $# )) || die "Uso: search <termo>"
    command -v fzf >/dev/null 2>&1 || die "fzf não encontrado. Instale com: arn install fzf"
    local term="$*"

    _load_installed_set

    info "Buscando '$term' no repo oficial e no AUR..."
    local results
    results="$( { primary_search "$term"; secondary_search "$term"; } )"
    [[ -n "$results" ]] || { warn "Nada encontrado pra '$term'."; return; }

    local lines=() manager name desc status
    while IFS=$'\t' read -r manager name desc; do
        [[ -z "$name" ]] && continue
        status="---"
        _is_installed "$name" && status="ok"
        lines+=("$(printf '%-7s %-4s %-30s %s' "$manager" "$status" "$name" "$desc")")
    done <<< "$results"

    (( ${#lines[@]} )) || { warn "Nada encontrado pra '$term'."; return; }

    local chosen
    chosen=$(printf '%s\n' "${lines[@]}" | sort -k3 | fzf \
        --multi \
        --bind 'space:toggle+up,tab:toggle+down' \
        --header 'TAB/espaço: marca vários  •  Enter: instala via arn install  •  ESC: cancela')

    [[ -z "$chosen" ]] && { info "Cancelado."; return; }

    local pkgs=()
    while IFS= read -r line; do
        [[ -z "$line" ]] && continue
        pkgs+=("$(awk '{print $3}' <<< "$line")")
    done <<< "$chosen"

    (( ${#pkgs[@]} )) && cmd_install "${pkgs[@]}"
}

# Menu interativo (fzf) que junta duas ações num só lugar:
#   TAB/espaço/enter → marca vários pacotes
#   D (maiúsculo)    → remove do .conf os marcados que já são gerenciados
#   A (maiúsculo)    → adota no .conf os marcados que estão soltos (manuais)
# Maiúsculo de propósito: letra minúscula digitada faria parte do
# filtro de busca do fzf (ex: digitar "docker" não pode disparar ação).
cmd_manage() {
    need_conf
    command -v fzf >/dev/null 2>&1 || die "fzf não encontrado. Instale com: arn install fzf"

    local show_all=0
    [[ "${1:-}" == "--all" || "${1:-}" == "-a" ]] && show_all=1

    _load_installed_set

    local pac_declared=() yay_declared=()
    mapfile -t pac_declared < <(get_section "pacman") || true
    mapfile -t yay_declared < <(get_section "yay")    || true

    declare -A declared_set=() declared_manager=()
    for p in "${pac_declared[@]:-}"; do
        [[ -n "$p" ]] && { declared_set["$p"]=1; declared_manager["$p"]="pacman"; }
    done
    for p in "${yay_declared[@]:-}"; do
        [[ -n "$p" ]] && { declared_set["$p"]=1; declared_manager["$p"]="yay"; }
    done

    # Descobre quais explícitos são "estrangeiros" (AUR) pra saber em
    # que seção cai ao adotar um pacote manual.
    declare -A foreign_set=()
    while read -r pkg; do
        [[ -n "$pkg" ]] && foreign_set["$pkg"]=1
    done < <(backend_foreign_list)

    # Por padrão só mostra o que precisa de decisão: pendente (declarado
    # mas não instalado) e manual (instalado mas não declarado). O que
    # já está redondo (gerenciado + instalado) fica escondido, a menos
    # que --all seja passado.
    local lines=()
    local pkg
    for pkg in "${!declared_set[@]}"; do
        if _is_installed "$pkg"; then
            (( show_all )) && lines+=("$(printf '%-11s %-7s %s' 'gerenciado' "${declared_manager[$pkg]}" "$pkg")")
        else
            lines+=("$(printf '%-11s %-7s %s' 'pendente' "${declared_manager[$pkg]}" "$pkg")")
        fi
    done
    for pkg in "${!EXPLICIT_SET[@]}"; do
        [[ -n "${declared_set[$pkg]:-}" ]] && continue
        local src="pacman"
        [[ -n "${foreign_set[$pkg]:-}" ]] && src="yay"
        lines+=("$(printf '%-11s %-7s %s' 'manual' "$src" "$pkg")")
    done

    if (( ${#lines[@]} == 0 )); then
        if (( show_all )); then
            info "Nada pra gerenciar."
        else
            ok "Tudo em ordem — nenhum pacote pendente ou manual."
            info "Use 'arn manage --all' pra ver a lista completa."
        fi
        return
    fi

    local raw
    raw=$(printf '%s\n' "${lines[@]}" | sort -k3 | fzf \
        --multi \
        --header 'TAB/espaço/enter: marca vários  •  D: remove do .conf  •  A: adota no .conf  •  ESC: cancela' \
        --bind 'space:toggle+up,tab:toggle+down' \
        --expect='D,A')

    [[ -z "$raw" ]] && { info "Cancelado."; return; }

    local key; key=$(head -n1 <<< "$raw")
    local chosen=(); mapfile -t chosen < <(tail -n +2 <<< "$raw")
    chosen=("${chosen[@]//$'\r'/}")

    (( ${#chosen[@]} )) || { warn "Nenhum pacote marcado."; return; }

    case "$key" in
        D)
            local to_remove=()
            local line
            for line in "${chosen[@]}"; do
                [[ -z "$line" ]] && continue
                if [[ "$line" == manual* ]]; then
                    warn "Ignorando (não está gerenciado): $(awk '{print $NF}' <<< "$line")"
                else
                    to_remove+=("$(awk '{print $NF}' <<< "$line")")
                fi
            done
            (( ${#to_remove[@]} )) && cmd_remove "${to_remove[@]}"
            ;;
        A)
            local line src pkg adopted_any=0
            for line in "${chosen[@]}"; do
                [[ -z "$line" ]] && continue
                if [[ "$line" == manual* ]]; then
                    src=$(awk '{print $2}' <<< "$line")
                    pkg=$(awk '{print $NF}' <<< "$line")
                    _adopt_pkg "$src" "$pkg"
                    adopted_any=1
                else
                    warn "Ignorando (já está gerenciado): $(awk '{print $NF}' <<< "$line")"
                fi
            done
            (( adopted_any )) && _write_lock_from_conf
            ;;
        *)
            info "Nenhuma ação escolhida (use D pra remover ou A pra adotar)."
            ;;
    esac
}

cmd_remove() {
    (( $# )) || die "Uso: remove <pacote> [pacote2 ...]"
    need_conf

    local pkg
    for pkg in "$@"; do
        local found_in=""
        get_section "pacman" | grep -qx "$pkg" && found_in="pacman"
        get_section "yay"    | grep -qx "$pkg" && found_in="yay"

        if [[ -z "$found_in" ]]; then
            warn "'$pkg' não está no .conf"
            if pkg_installed_now "$pkg"; then
                info "Pacote encontrado no sistema. Removendo..."
                pkg_remove "$pkg" && ok "Removido: $pkg" || err "Falha ao remover: $pkg"
            else
                err "'$pkg' não está instalado nem no .conf."
            fi
            continue
        fi

        _remove_from_conf "$pkg"
        ok "Removido '$pkg' do .conf [$found_in]"

        if pkg_installed_now "$pkg"; then
            info "Desinstalando $pkg e dependências órfãs..."
            pkg_remove "$pkg" && ok "Desinstalado: $pkg" || warn "Falha ao desinstalar. Remova manualmente."
        else
            info "'$pkg' já não estava instalado no sistema."
        fi
    done

    _write_lock_from_conf
}

# Instala o que está no .conf e não está instalado.
# NÃO remove pacotes que saíram do .conf (use rebuild para isso).
cmd_sync() {
    need_conf
    header "Sync — instalando pacotes pendentes"
    _load_installed_set

    local pac_declared=() yay_declared=()
    mapfile -t pac_declared < <(get_section "pacman") || true
    mapfile -t yay_declared < <(get_section "yay")    || true

    local pac_missing=() yay_missing=()
    for pkg in "${pac_declared[@]:-}"; do
        [[ -z "$pkg" ]] && continue
        _is_installed "$pkg" || pac_missing+=("$pkg")
    done
    for pkg in "${yay_declared[@]:-}"; do
        [[ -z "$pkg" ]] && continue
        _is_installed "$pkg" || yay_missing+=("$pkg")
    done

    if (( ${#pac_missing[@]} == 0 && ${#yay_missing[@]} == 0 )); then
        ok "Tudo já está instalado."
    else
        if (( ${#pac_missing[@]} )); then
            info "Instalando via pacman: ${pac_missing[*]}"
            _install_batch "pacman" "${pac_missing[@]}"
        fi
        if (( ${#yay_missing[@]} )); then
            info "Instalando via yay: ${yay_missing[*]}"
            _install_batch "yay" "${yay_missing[@]}"
        fi
        ok "Sync concluído!"
    fi

    _write_lock_from_conf
    _snapshot_generation "sync"
    _check_pending_cfg
}

# Sincronização completa: instala novos + remove o que saiu do .conf.
# --dry-run/-n: só mostra o que seria feito, não aplica nada.
cmd_rebuild() {
    need_conf

    local dry_run=0
    [[ "${1:-}" == "--dry-run" || "${1:-}" == "-n" ]] && dry_run=1

    header "Rebuild — sincronização completa$( (( dry_run )) && echo ' (dry-run)' )"
    _load_installed_set

    local pac_declared=() yay_declared=()
    mapfile -t pac_declared < <(get_section "pacman") || true
    mapfile -t yay_declared < <(get_section "yay")    || true

    local pac_installed=() yay_installed=()
    if [[ -f "$LOCK" ]]; then
        mapfile -t pac_installed < <(awk '/^\[pacman\]/{f=1;next}/^\[/{f=0}f&&/\S/{print $1}' "$LOCK") || true
        mapfile -t yay_installed < <(awk '/^\[yay\]/{f=1;next}/^\[/{f=0}f&&/\S/{print $1}' "$LOCK")    || true
    fi

    local pac_missing=() yay_missing=()
    for pkg in "${pac_declared[@]:-}"; do
        [[ -z "$pkg" ]] && continue
        _is_installed "$pkg" || pac_missing+=("$pkg")
    done
    for pkg in "${yay_declared[@]:-}"; do
        [[ -z "$pkg" ]] && continue
        _is_installed "$pkg" || yay_missing+=("$pkg")
    done

    # Set dos pacotes declarados, pra checagem O(1) em vez de loop aninhado
    declare -A declared_set=()
    for d in "${pac_declared[@]:-}" "${yay_declared[@]:-}"; do
        [[ -n "$d" ]] && declared_set["$d"]=1
    done

    local to_remove=()
    for pkg in "${pac_installed[@]:-}" "${yay_installed[@]:-}"; do
        [[ -z "$pkg" ]] && continue
        if [[ -z "${declared_set[$pkg]:-}" ]] && _is_installed "$pkg"; then
            to_remove+=("$pkg")
        fi
    done

    echo -e "\n${BOLD}Vai instalar:${NC}"
    if (( ${#pac_missing[@]} == 0 && ${#yay_missing[@]} == 0 )); then
        echo "  (nenhum)"
    else
        for pkg in "${pac_missing[@]:-}" "${yay_missing[@]:-}"; do
            [[ -n "$pkg" ]] && echo -e "  ${GREEN}+${NC} $pkg"
        done
    fi

    echo -e "\n${BOLD}Vai remover (órfão, saiu do .conf):${NC}"
    if (( ${#to_remove[@]} == 0 )); then
        echo "  (nenhum)"
    else
        for pkg in "${to_remove[@]}"; do
            echo -e "  ${RED}−${NC} $pkg"
        done
    fi
    echo

    if (( dry_run )); then
        info "Dry-run — nada foi alterado. Rode 'arn rebuild' sem --dry-run pra aplicar."
        return
    fi

    (( ${#pac_missing[@]} )) && _install_batch "pacman" "${pac_missing[@]}"
    (( ${#yay_missing[@]} )) && _install_batch "yay" "${yay_missing[@]}"

    # Recarrega o cache pra refletir o que acabou de ser instalado
    _load_installed_set

    local removed_any=0
    if (( ${#to_remove[@]} )); then
        local reply
        read -r -p "$(echo -e "${YELLOW}?${NC} Remover os ${#to_remove[@]} pacote(s) órfão(s) listados acima? [s/N] ")" reply
        if [[ "$reply" =~ ^[sS]$ ]]; then
            for pkg in "${to_remove[@]}"; do
                if _is_installed "$pkg"; then
                    warn "Removendo (saiu do .conf): $pkg"
                    pkg_remove_force "$pkg" 2>/dev/null && removed_any=1 || true
                fi
            done
        else
            info "Remoção cancelada. Nada foi removido."
        fi
    else
        info "Nenhum pacote órfão para remover."
    fi

    _write_lock_from_conf
    _snapshot_generation "rebuild"
    (( removed_any || (${#to_remove[@]} == 0) )) && ok "Rebuild concluído!" || warn "Rebuild concluído (remoção pulada)."
    _check_pending_cfg
}

cmd_upgrade() {
    local target="${1:-all}"
    local rc_primary=0 rc_secondary=0
    local did_primary=0 did_secondary=0

    case "$target" in
        pacman|portage)
            header "Upgrade — repositório principal"
            info "Atualizando..."
            primary_upgrade
            rc_primary=$?
            did_primary=1
            ;;
        yay|aur)
            header "Upgrade — fonte secundária (AUR/overlay)"
            info "Atualizando fonte secundária..."
            secondary_upgrade
            rc_secondary=$?
            did_secondary=1
            ;;
        all)
            header "Upgrade — atualizando todos os pacotes"
            info "Atualizando repositório principal..."
            primary_upgrade
            rc_primary=$?
            did_primary=1
            info "Atualizando fonte secundária..."
            secondary_upgrade
            rc_secondary=$?
            did_secondary=1
            ;;
        *)
            die "Uso: upgrade [pacman|yay]"
            ;;
    esac

    _write_lock_from_conf

    if (( rc_primary != 0 || rc_secondary != 0 )); then
        (( did_primary && rc_primary != 0 )) && \
            err "Upgrade do repositório principal falhou (rc=$rc_primary)."
        (( did_secondary && rc_secondary != 0 )) && \
            err "Upgrade da fonte secundária falhou (rc=$rc_secondary)."
        _check_pending_cfg
        return 1
    fi

    ok "Upgrade concluído!"
    _check_pending_cfg
}

cmd_list() {
    need_conf
    header "Pacotes declarados em $CONF"
    _load_installed_set

    echo -e "\n${BOLD}[pacman]${NC}"
    local pac=()
    mapfile -t pac < <(get_section "pacman") || true
    for pkg in "${pac[@]:-}"; do
        [[ -z "$pkg" ]] && continue
        if _is_installed "$pkg"; then
            echo -e "  ${GREEN}✓${NC} $pkg ${CYAN}(${INSTALLED_VER[$pkg]})${NC}"
        else
            echo -e "  ${YELLOW}○${NC} $pkg ${YELLOW}(não instalado)${NC}"
        fi
    done

    echo -e "\n${BOLD}[yay / AUR]${NC}"
    local aur=()
    mapfile -t aur < <(get_section "yay") || true
    for pkg in "${aur[@]:-}"; do
        [[ -z "$pkg" ]] && continue
        if _is_installed "$pkg"; then
            echo -e "  ${GREEN}✓${NC} $pkg ${CYAN}(${INSTALLED_VER[$pkg]})${NC}"
        else
            echo -e "  ${YELLOW}○${NC} $pkg ${YELLOW}(não instalado)${NC}"
        fi
    done
    echo
}

cmd_diff() {
    need_conf
    header "Diff — declarado vs instalado"
    _load_installed_set

    local all_declared=()
    mapfile -t all_declared < <({ get_section "pacman"; get_section "yay"; }) || true

    declare -A declared_set=()
    for d in "${all_declared[@]:-}"; do
        [[ -n "$d" ]] && declared_set["$d"]=1
    done

    echo -e "\n${BOLD}No .conf mas NÃO instalado:${NC}"
    local missing=0
    for pkg in "${all_declared[@]:-}"; do
        [[ -z "$pkg" ]] && continue
        _is_installed "$pkg" || { echo -e "  ${YELLOW}○${NC} $pkg"; missing=1; }
    done
    (( missing )) || echo "  (nenhum)"

    if [[ -f "$LOCK" ]]; then
        echo -e "\n${BOLD}No lock mas removidos do .conf (serão removidos no rebuild):${NC}"
        local lock_pkgs=()
        mapfile -t lock_pkgs < <(awk '/^\[/{next}/\S/{print $1}' "$LOCK") || true
        local orphan=0
        for pkg in "${lock_pkgs[@]:-}"; do
            [[ -z "$pkg" ]] && continue
            [[ -n "${declared_set[$pkg]:-}" ]] || { echo -e "  ${RED}−${NC} $pkg"; orphan=1; }
        done
        (( orphan )) || echo "  (nenhum)"
    fi

    echo -e "\n${BOLD}Instalado manualmente (não está no .conf):${NC}"
    local extra=0
    while read -r pkg; do
        [[ -z "$pkg" ]] && continue
        [[ -n "${declared_set[$pkg]:-}" ]] || { echo -e "  ${CYAN}+${NC} $pkg"; extra=1; }
    done < <(printf '%s\n' "${!EXPLICIT_SET[@]}" | sort)
    (( extra )) || echo "  (nenhum)"
    echo
}

cmd_why() {
    (( $# == 1 )) || die "Uso: why <pacote>"
    local pkg="$1"

    pkg_installed_now "$pkg" || die "'$pkg' não está instalado."

    header "Why — $pkg"

    if get_section "pacman" | grep -qx "$pkg"; then
        ok "Declarado no .conf, seção [pacman] — você escolheu instalar."
    elif get_section "yay" | grep -qx "$pkg"; then
        ok "Declarado no .conf, seção [yay] — você escolheu instalar."
    else
        warn "NÃO está no .conf do Arnyx (instalado manualmente ou como dependência solta)."
    fi

    local reason
    reason="$(pkg_install_reason "$pkg")"
    echo -e "\n${BOLD}Install Reason:${NC} $reason"

    if [[ "$reason" == Explicitly* ]]; then
        info "Foi instalado diretamente — não é dependência de nada."
        return
    fi

    local rev_deps
    rev_deps="$(pkg_reverse_deps "$pkg" 2>/dev/null)"
    if [[ -z "$rev_deps" ]] && ! command -v pactree &>/dev/null && ! command -v qdepends &>/dev/null; then
        warn "$(pkg_reverse_deps_tool_hint)"
        return
    fi
    echo -e "\n${BOLD}Quem depende de '$pkg' (árvore reversa):${NC}"
    if [[ -n "$rev_deps" ]]; then
        echo "$rev_deps" | sed 's/^/  /'
    else
        echo "  (nada depende diretamente dele)"
        warn "Dependência sem nada usando — candidato a órfão. 'arn rebuild' já limpa isso se ele saiu do .conf."
    fi
    echo
}

cmd_unmask() {
    (( $# )) || die "Uso: unmask <pacote> [pacote2 ...]"
    local pkg
    for pkg in "$@"; do
        pkg_unmask "$pkg"
    done
    _check_pending_cfg
}

cmd_edit() {
    need_conf
    local -a editor
    read -ra editor <<< "${EDITOR:-nano}"
    "${editor[@]}" "$CONF"
    info "Rode 'sync' para instalar novos ou 'rebuild' para sincronização completa."
}

_write_lock_from_conf() {
    local pac=(); mapfile -t pac < <(get_section "pacman") || true
    local aur=(); mapfile -t aur < <(get_section "yay")    || true
    {
        echo "[pacman]"
        printf '%s\n' "${pac[@]:-}"
        echo ""
        echo "[yay]"
        printf '%s\n' "${aur[@]:-}"
    } > "$LOCK"
}

# ── Generations (rollback) ──────────────────────────────────────
# Cada sync/rebuild bem-sucedido salva uma "geração": uma cópia do
# .conf daquele momento, mais um log (informativo) das versões que
# estavam instaladas na hora. O pacman não reinstala versão antiga
# sozinho, então "rollback" aqui restaura o CONJUNTO de pacotes
# declarado — não trava versão. O log de versão é só referência.
GEN_DIR="${XDG_STATE_HOME:-$HOME/.local/state}/arnyx/generations"
GEN_KEEP=20   # gerações mais antigas que isso são podadas

# Lista "N<TAB>caminho/do/N_timestamp.conf", ordenado numericamente
# crescente (a mais antiga primeiro).
_gen_list() {
    mkdir -p "$GEN_DIR"
    local f n
    for f in "$GEN_DIR"/*.conf; do
        [[ -e "$f" ]] || continue
        n="$(basename "$f" .conf)"; n="${n%%_*}"
        printf '%s\t%s\n' "$n" "$f"
    done | sort -n -k1,1
}

_next_gen_num() {
    local last=0 n
    while IFS=$'\t' read -r n _; do
        (( n > last )) && last=$n
    done < <(_gen_list)
    echo $((last + 1))
}

_prune_generations() {
    local entries=(); mapfile -t entries < <(_gen_list)
    local total=${#entries[@]}
    (( total > GEN_KEEP )) || return

    local excess=$(( total - GEN_KEEP )) i base
    for (( i=0; i<excess; i++ )); do
        base="${entries[$i]#*$'\t'}"; base="${base%.conf}"
        rm -f "${base}.conf" "${base}.meta" "${base}.versions"
    done
}

# $1 = motivo (sync|rebuild), só pra aparecer no "rollback" depois
_snapshot_generation() {
    local trigger="$1"
    mkdir -p "$GEN_DIR"

    local last_conf; last_conf="$(_gen_list | tail -n1 | cut -f2)"
    if [[ -n "$last_conf" ]] && diff -q "$last_conf" "$CONF" &>/dev/null; then
        return  # nada mudou desde a última geração — não duplica
    fi

    local n ts base
    n="$(_next_gen_num)"; ts="$(date +%Y%m%d-%H%M%S)"
    base="$GEN_DIR/${n}_${ts}"

    cp "$CONF" "${base}.conf"
    {
        echo "trigger: $trigger"
        echo "date: $(date '+%d/%m/%Y %H:%M:%S')"
    } > "${base}.meta"

    local pac_declared=() yay_declared=()
    mapfile -t pac_declared < <(get_section "pacman") || true
    mapfile -t yay_declared < <(get_section "yay")    || true
    {
        for pkg in "${pac_declared[@]:-}" "${yay_declared[@]:-}"; do
            [[ -z "$pkg" ]] && continue
            _is_installed "$pkg" && printf '%s\t%s\n' "$pkg" "${INSTALLED_VER[$pkg]}"
        done
    } > "${base}.versions"

    _prune_generations
}

cmd_rollback() {
    local entries=(); mapfile -t entries < <(_gen_list)
    (( ${#entries[@]} )) || die "Nenhuma geração salva ainda. Rode 'sync' ou 'rebuild' ao menos uma vez."

    local target="${1:-}"

    if [[ -z "$target" ]]; then
        command -v fzf >/dev/null 2>&1 || die "fzf não encontrado. Informe o número direto: arn rollback <N>"

        local lines=() e n f base meta trigger date pkgcount i
        for (( i=${#entries[@]}-1; i>=0; i-- )); do   # mais recente primeiro
            e="${entries[$i]}"; n="${e%%$'\t'*}"; f="${e#*$'\t'}"
            base="${f%.conf}"; meta="${base}.meta"
            trigger="?"; date="?"
            if [[ -f "$meta" ]]; then
                trigger="$(awk -F': ' '/^trigger/{print $2}' "$meta")"
                date="$(awk -F': ' '/^date/{print $2}' "$meta")"
            fi
            pkgcount=$(grep -c . "$f" 2>/dev/null || echo 0)
            lines+=("$(printf '%-4s %-20s %-8s %s pacotes' "$n" "$date" "$trigger" "$pkgcount")")
        done

        local chosen
        chosen=$(printf '%s\n' "${lines[@]}" | fzf --header 'Geração pra restaurar (ESC cancela)')
        [[ -z "$chosen" ]] && { info "Cancelado."; return; }
        target="$(awk '{print $1}' <<< "$chosen")"
    fi

    local base
    base="$(ls -1 "$GEN_DIR/${target}_"*.conf 2>/dev/null | head -n1)"
    [[ -n "$base" ]] || die "Geração '$target' não encontrada. Rode 'arn rollback' sem argumento pra listar."
    base="${base%.conf}"

    header "Rollback → geração $target"
    [[ -f "${base}.meta" ]] && cat "${base}.meta"

    echo -e "\n${BOLD}Diferenças em relação ao .conf atual:${NC}"
    # diff retorna !=0 quando os arquivos diferem (comportamento normal
    # dele, não um erro) — com pipefail isso dispararia o "||" errado,
    # então captura a saída primeiro e decide pelo conteúdo, não pelo status.
    local gen_diff
    gen_diff="$(diff -u "$CONF" "${base}.conf" 2>/dev/null | grep -E '^[+-]' | grep -Ev '^(\+\+\+|---)' || true)"
    if [[ -n "$gen_diff" ]]; then
        echo "$gen_diff"
    else
        echo "  (nenhuma — .conf idêntico)"
    fi

    if [[ -f "${base}.versions" && -s "${base}.versions" ]]; then
        echo -e "\n${BOLD}Versões instaladas na época (referência — não são reaplicadas):${NC}"
        cat "${base}.versions"
    fi

    echo
    warn "Isso restaura a LISTA de pacotes, não a versão exata (pacman não faz downgrade sozinho)."
    local reply
    read -r -p "$(echo -e "${YELLOW}?${NC} Restaurar .conf da geração $target? [s/N] ")" reply
    [[ "$reply" =~ ^[sS]$ ]] || { info "Cancelado."; return; }

    cp "$CONF" "${CONF}.antes-rollback-${target}"
    cp "${base}.conf" "$CONF"
    ok "Restaurado. Backup do .conf anterior em: ${CONF}.antes-rollback-${target}"
    info "Rode 'arn rebuild --dry-run' pra ver o impacto, ou 'arn sync' pra só instalar o que falta."
}

# Extrai os pares "nome:comando" direto da seção ALIASES FISH do
# próprio script ($0) — o help embutido é a fonte única da verdade,
# tanto pro build-aliases.sh (no repo) quanto pra instalação em runtime.
_aliases_pairs() {
    local marker='${BOLD}ALIASES FISH${NC}'
    awk -v marker="$marker" '
        $0 == marker { capture=1; next }
        capture && /^[[:space:]]*$/ { exit }
        capture && /→/ {
            line=$0
            sub(/^[ \t]+/, "", line)
            n=split(line, parts, /[ \t]+→[ \t]+/)
            if (n==2) print parts[1] ":" parts[2]
        }
    ' "$0"
}

_detect_shell() {
    ps -p "$PPID" -o comm= 2>/dev/null | tr -d '[:space:]'
}

# Pergunta pro próprio fish (em runtime) se o alias já existe, sem ler
# ou logar o conteúdo do config.fish do usuário — cobre qualquer forma
# que a pessoa tenha definido o alias (nosso arquivo, escrita manual,
# function custom), sem depender de grep no arquivo dela.
_aliases_already_present() {
    command -v fish >/dev/null 2>&1 || return 1
    fish -c 'functions -q arni' 2>/dev/null
}

_aliases_render() {
    local pairs="$1" name cmd
    echo "# Gerado automaticamente — não edite este arquivo diretamente."
    echo "# Fonte: seção ALIASES FISH em src/core.sh (via bin/arn)"
    while IFS=: read -r name cmd; do
        [[ -z "$name" ]] && continue
        echo "alias $name '$cmd'"
    done <<< "$pairs"
}

_aliases_install() {
    local shell_name; shell_name="$(_detect_shell)"

    if [[ "$shell_name" != "fish" ]]; then
        warn "Instalação automática só é suportada pra fish shell por enquanto (detectado: ${shell_name:-desconhecido})."
        info "Pra bash/zsh, copie manualmente os aliases de: aliases/sh/aliases.sh (no repositório)."
        return 1
    fi

    local target="${XDG_CONFIG_HOME:-$HOME/.config}/fish/conf.d/arnyx-aliases.fish"

    local pairs; pairs="$(_aliases_pairs)"
    [[ -n "$pairs" ]] || die "Não consegui extrair os aliases do próprio script."
    local expected; expected="$(_aliases_render "$pairs")"

    if [[ -f "$target" ]]; then
        if diff -q <(echo "$expected") "$target" &>/dev/null; then
            info "Aliases já instalados e atualizados."
            return 0
        fi

        warn "Arquivo de aliases existe, mas está desatualizado:"
        echo
        diff -u "$target" <(echo "$expected") | grep -E '^[+-]' | grep -Ev '^(\+\+\+|---)' | sed \
            -e "s/^-/  ${RED}-${NC} /" \
            -e "s/^+/  ${GREEN}+${NC} /"
        echo

        local reply
        read -r -p "$(echo -e "${YELLOW}?${NC} Atualizar $target com os aliases atuais? [s/N] ")" reply
        [[ "$reply" =~ ^[sS]$ ]] || { info "Cancelado."; return 0; }

        echo "$expected" > "$target"
        ok "Aliases atualizados em: $target"
        info "Abra um terminal novo (ou rode: source $target) pra usar."
        return 0
    fi

    if _aliases_already_present; then
        info "Aliases já definidos de outra forma no seu fish."
        return 0
    fi

    echo
    info "Isso vai criar: $target"
    local name cmd
    while IFS=: read -r name cmd; do
        [[ -z "$name" ]] && continue
        echo "  alias $name '$cmd'"
    done <<< "$pairs"

    local reply
    read -r -p "$(echo -e "${YELLOW}?${NC} Confirma a criação desse arquivo? [s/N] ")" reply
    if [[ ! "$reply" =~ ^[sS]$ ]]; then
        info "Cancelado."
        return 0
    fi

    mkdir -p "$(dirname "$target")"
    echo "$expected" > "$target"

    ok "Aliases instalados em: $target"
    info "Abra um terminal novo (ou rode: source $target) pra usar."
}

cmd_aliases() {
    case "${1:-}" in
        install) _aliases_install ;;
        *) die "Uso: arn aliases install" ;;
    esac
}

# Aviso único (por dia, até ser dispensado ou instalado) sugerindo a
# instalação dos aliases, se ainda não existir e o shell for fish.
_check_aliases_nag() {
    [[ -t 0 ]] || return 0   # sem tty — não pergunta
    [[ -f "$CACHE_DIR/.alias_nag_dismissed" ]] && return 0

    local shell_name; shell_name="$(_detect_shell)"
    [[ "$shell_name" == "fish" ]] || return 0

    local target="${XDG_CONFIG_HOME:-$HOME/.config}/fish/conf.d/arnyx-aliases.fish"
    [[ -f "$target" ]] && return 0
    _aliases_already_present && return 0

    local today; today="$(date +%Y-%m-%d)"
    local last=""
    [[ -f "$CACHE_DIR/.alias_nag_last_shown" ]] && last="$(cat "$CACHE_DIR/.alias_nag_last_shown" 2>/dev/null)"
    [[ "$last" == "$today" ]] && return 0

    mkdir -p -m 700 "$CACHE_DIR"
    echo "$today" > "$CACHE_DIR/.alias_nag_last_shown"
    chmod 600 "$CACHE_DIR/.alias_nag_last_shown" 2>/dev/null

    echo
    warn "Você ainda não tem os aliases do arn instalados (arni, arns, arnr...)."
    local reply
    read -r -p "$(echo -e "${YELLOW}?${NC} Instalar agora? [s/n/x=não perguntar novamente] ")" reply
    case "$reply" in
        s|S) _aliases_install ;;
        x|X)
            touch "$CACHE_DIR/.alias_nag_dismissed"
            chmod 600 "$CACHE_DIR/.alias_nag_dismissed" 2>/dev/null
            info "Ok, não vou perguntar de novo. Rode 'arn aliases install' quando quiser."
            ;;
        *)
            info "Ok, pergunto de novo amanhã. Rode 'arn aliases install' quando quiser."
            ;;
    esac
    echo
}

usage() {
cat << EOF
${BOLD}arn${NC} — Arnyx v$VERSION, gerenciador declarativo de pacotes (Arch / Gentoo)

${BOLD}COMANDOS${NC}
  init                    Cria o arquivo packages.conf inicial
  install <pkg>           Detecta pacman/AUR sozinho, adiciona e instala
  search <termo>          Busca no repo oficial + AUR, menu fzf pra instalar direto
  manage                  Menu fzf: só pendentes+manuais (o que precisa de decisão)
  manage --all            Menu fzf: lista completa, incluindo já 100% ok
  add <pacman|yay> <pkg>  Adiciona ao .conf e instala numa seção específica
  remove <pkg>            Remove do .conf e desinstala
  sync                    Instala pendentes do .conf (não remove nada)
  rebuild                 Sincronização completa: instala + remove órfãos (pede confirmação antes de remover)
  rebuild --dry-run       Mostra o que seria instalado/removido, sem aplicar nada
  upgrade                 Atualiza todos os pacotes (pacman + AUR)
  upgrade pacman          Atualiza somente repositórios oficiais
  upgrade yay             Atualiza somente pacotes AUR
  list                    Lista pacotes com versão e status
  diff                    Mostra divergências entre .conf, lock e sistema
  why <pkg>               Por que está instalado: declarado por você ou dependência de quê
  edit                    Abre o .conf no \$EDITOR
  unmask <pkg> [pkg2...]  [Gentoo] Desmascara pacote(s) específico(s) e registra o motivo (não tem alias na tabela comum — veja aliases/fish/gentoo.fish)
  rollback                Menu fzf com as gerações salvas (snapshots de sync/rebuild)
  rollback <N>            Restaura o .conf da geração N direto
  aliases install         Instala os aliases automaticamente (fish, via conf.d)

${BOLD}ALIASES FISH${NC}
  arni                    → arn install
  arnf                    → arn search
  arnrm                   → arn remove
  arns                    → arn sync
  arnr                    → arn rebuild
  arnu                    → arn upgrade
  arnup                   → arn upgrade pacman
  arnua                   → arn upgrade yay
  arnl                    → arn list
  arnd                    → arn diff
  arnw                    → arn why
  arne                    → arn edit
  arnm                    → arn manage
  arnma                   → arn manage --all
  arnrb                   → arn rollback

${BOLD}CONF${NC}: $CONF
${BOLD}LOCK${NC}: $LOCK
${BOLD}GENERATIONS${NC}: $GEN_DIR
EOF
}

case "${1:-help}" in
    aliases|help|-h|--help|version|-v|--version) ;;
    *) _check_aliases_nag ;;
esac

case "${1:-help}" in
    init)    cmd_init ;;
    install) shift; cmd_install "$@" ;;
    search)  shift; cmd_search "$@" ;;
    manage)  shift; cmd_manage "$@" ;;
    add)     shift; cmd_add "$@" ;;
    remove)  shift; cmd_remove "$@" ;;
    sync)    cmd_sync ;;
    rebuild) shift; cmd_rebuild "$@" ;;
    upgrade) shift; cmd_upgrade "$@" ;;
    list)    cmd_list ;;
    diff)    cmd_diff ;;
    why)     shift; cmd_why "$@" ;;
    edit)    cmd_edit ;;
    unmask)  shift; cmd_unmask "$@" ;;
    rollback) shift; cmd_rollback "$@" ;;
    aliases) shift; cmd_aliases "$@" ;;
    version|-v|--version) echo "arn $VERSION"; exit 0 ;;
    help|-h|--help) usage ;;
    *) err "Comando desconhecido: $1"; usage; exit 1 ;;
esac
