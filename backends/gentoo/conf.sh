#!/usr/bin/env bash

CACHE_NAME="installed-atoms.cache"
PORTAGE_DB="${ARN_PORTAGE_DB:-/var/db/pkg}"
PORTAGE_REPOS="${ARN_PORTAGE_REPOS:-/var/db/repos}"
PORTAGE_ETC="${ARN_PORTAGE_ETC:-/etc/portage}"
PF_RE='^(.+)-([0-9][0-9A-Za-z_.]*(-r[0-9]+)?)$'
COMP_KINDS=(use:package.use keywords:package.accept_keywords licenses:package.license unmask:package.unmask)

_ask_yes() {
    local reply=""
    read -r -p "$(echo -e "${YELLOW}?${NC} $1 [s/N] ")" reply
    [[ "$reply" =~ ^[sS]$ ]]
}

_repo_name() {
    local n=""
    [[ -r "$1/profiles/repo_name" ]] && read -r n < "$1/profiles/repo_name"
    echo "${n:-${1##*/}}"
}

_installed_atoms() {
    local d pf
    for d in "$PORTAGE_DB"/*/"$1"-[0-9]*; do
        [[ -d "$d" ]] || continue
        pf="${d##*/}"
        [[ "$pf" =~ $PF_RE && "${BASH_REMATCH[1]}" == "$1" ]] || continue
        d="${d%/*}"
        echo "${d##*/}/$1"
    done | sort -u
}

_tree_atoms() {
    local d c
    for d in "$PORTAGE_REPOS"/*/*/"$1"; do
        compgen -G "$d/*.ebuild" >/dev/null || continue
        c="${d%/*}"
        echo "${c##*/}/$1"
    done | sort -u
}

pkg_repo() {
    local atom="$1" f r first=""
    for f in "$PORTAGE_DB/$atom"-[0-9]*/repository; do
        [[ -r "$f" ]] && { cat "$f"; return; }
    done
    for f in "$PORTAGE_REPOS"/*/"$atom"; do
        [[ -d "$f" ]] || continue
        r="$(_repo_name "${f%/*/*}")"
        [[ "$r" == gentoo ]] && { echo gentoo; return; }
        first="${first:-$r}"
    done
    echo "${first:-gentoo}"
}

_pick_atom() {
    local name="$1"; shift
    local i=1 a reply=""
    CANON=""
    (( $# == 1 )) && { CANON="$1"; return 0; }
    [[ -t 0 ]] || { err "'$name' existe em várias categorias: $*"; return 1; }
    warn "'$name' existe em várias categorias:"
    for a in "$@"; do echo "  $i) $a  ::$(pkg_repo "$a")"; i=$((i+1)); done
    read -r -p "Número (Enter pula): " reply
    [[ "$reply" =~ ^[0-9]+$ ]] && (( reply >= 1 && reply <= $# )) || return 1
    CANON="${!reply}"
}

_canon() {
    local name="$1" found=()
    CANON="$name"
    [[ "$name" == */* ]] && return 0
    [[ "$name" =~ ^[A-Za-z0-9_][A-Za-z0-9+_.-]*$ ]] || return 0
    [[ -f "$CONF" ]] && mapfile -t found < <(backend_get_section portage | awk -F/ -v n="$name" 'NF==2 && $2==n' | sort -u)
    (( ${#found[@]} )) || mapfile -t found < <(_installed_atoms "$name")
    (( ${#found[@]} )) || mapfile -t found < <(_tree_atoms "$name")
    (( ${#found[@]} )) || return 0
    _pick_atom "$name" "${found[@]}"
}

backend_canon_args() {
    local a
    CANON_ARGS=()
    for a in "$@"; do
        if _canon "$a"; then CANON_ARGS+=("$CANON"); else warn "Pulando '$a'."; fi
    done
}

backend_get_section() {
    [[ "$1" == pacman ]] || return 0
    awk '
        /^\[/ { in_sec = ($0 != "[yay]"); next }
        in_sec && /^[^#[:space:]]/ { print $1 }
    ' "$CONF"
}

backend_conf_section() {
    local r="gentoo"
    [[ "$1" == */* ]] && r="$(pkg_repo "$1")"
    [[ "$r" == gentoo ]] && r="pacman"
    echo "$r"
}

declare -A _PICKED=()

_convert_names() {
    local file="$1" name
    local bare=()
    mapfile -t bare < <(awk '/^\[/ { s = ($0 != "[yay]"); next } s && /^[^#[:space:]]/ && $1 !~ /\// { print $1 }' "$file" | sort -u)
    (( ${#bare[@]} )) || return 0
    [[ -f "$file.antes-categoria" ]] || cp "$file" "$file.antes-categoria"
    for name in "${bare[@]}"; do
        local found=()
        mapfile -t found < <(_installed_atoms "$name")
        (( ${#found[@]} )) || mapfile -t found < <(_tree_atoms "$name")
        CANON="${_PICKED[$name]:-}"
        if [[ -n "$CANON" ]] || { (( ${#found[@]} )) && _pick_atom "$name" "${found[@]}"; }; then
            _PICKED["$name"]="$CANON"
            local tmp; tmp="$(mktemp)"
            awk -v n="$name" '
                /^# não verificado/ { if (held != "") print held; held = $0; next }
                $1 == n { held = ""; next }
                { if (held != "") { print held; held = "" } print }
                END { if (held != "") print held }
            ' "$file" > "$tmp" && mv "$tmp" "$file"
            grep -Fxq -- "$CANON" "$file" || CONF="$file" _add_to_conf pacman "$CANON"
            ok "$name → $CANON"
        else
            warn "'$name' ficou sem categoria em $file — corrija com 'arn edit'."
        fi
    done
}

backend_migrate() {
    (( ${_MIGRATED:-0} )) && return 0
    _MIGRATED=1
    _convert_names "$CONF"
    [[ -f "$LOCK" ]] && _convert_names "$LOCK"
    return 0
}

backend_list() {
    local line ver
    while IFS= read -r line; do
        if [[ "$line" == \[* ]]; then
            echo -e "\n${BOLD}$line${NC}"
        elif [[ "$line" =~ ^[^#[:space:]] ]]; then
            line="${line%% *}"
            ver="${INSTALLED_VER[$line]:-}"
            if [[ -n "$ver" ]]; then
                echo -e "  ${GREEN}✓${NC} $line ${CYAN}($ver)${NC}"
            else
                echo -e "  ${YELLOW}○${NC} $line ${YELLOW}(não instalado)${NC}"
            fi
        fi
    done < "$CONF"
    echo
}

_comp_file() { echo "${CONF%/*}/comp.conf"; }

_comp_section() {
    local f; f="$(_comp_file)"
    [[ -f "$f" ]] || return 0
    awk -v sec="[$1]" '/^\[/ { s = ($0 == sec); next } s && /^[^#[:space:]]/' "$f"
}

_etc_lines() {
    local p="$PORTAGE_ETC/$1"
    [[ -e "$p" ]] || return 0
    find -L "$p" -type f ! -name '._cfg*' ! -name '*~' -print0 2>/dev/null | sort -z | xargs -0 -r cat \
        | sed -E 's/#.*$//; s/[[:space:]]+/ /g; s/^ //; s/ $//' | grep -v -e '^$' -e 'CPU_FLAGS_' || true
}

_make_var() (
    set +u
    unset USE COMMON_FLAGS
    [[ -f "$PORTAGE_ETC/make.conf" ]] && source "$PORTAGE_ETC/make.conf" >/dev/null 2>&1
    v="${!1}"
    echo $v
)

_comp_render() {
    local merge="$1" kind var v
    echo "[make.conf]"
    for var in USE COMMON_FLAGS; do
        v="$(_make_var "$var")"
        [[ -n "$v" ]] && echo "$var=\"$v\""
    done
    for kind in "${COMP_KINDS[@]}"; do
        printf '\n[%s]\n' "${kind%%:*}"
        { (( merge )) && _comp_section "${kind%%:*}"; _etc_lines "${kind#*:}"; } | awk '!seen[$0]++'
    done
}

_comp_save() {
    local merge="${1:-0}" f tmp
    f="$(_comp_file)"; tmp="$(mktemp)"
    _comp_render "$merge" > "$tmp"
    if [[ -f "$f" ]] && cmp -s "$f" "$tmp"; then rm -f "$tmp"; ok "comp.conf já está em dia."; return 0; fi
    if [[ -f "$f" ]] && (( ! merge )); then
        diff -u "$f" "$tmp" | tail -n +3
        _ask_yes "Substituir o comp.conf pelo que está neste sistema?" || { rm -f "$tmp"; info "Mantido."; return 0; }
    fi
    mv "$tmp" "$f"
    ok "Salvo em $f"
}

_write_etc() {
    local p="$PORTAGE_ETC/$1"; shift
    if [[ ! -f "$p" ]]; then
        sudo mkdir -p "$p" || return 1
        p="$p/zz-arnyx"
    fi
    printf '%s\n' "$@" | sudo tee -a "$p" >/dev/null
}

_comp_apply() {
    [[ -f "$(_comp_file)" ]] || return 0
    local kind sec file line rc=0
    for kind in "${COMP_KINDS[@]}"; do
        sec="${kind%%:*}" file="${kind#*:}"
        local missing=()
        mapfile -t missing < <(comm -23 <(_comp_section "$sec" | sed -E 's/[[:space:]]+/ /g; s/ $//' | sort -u) <(_etc_lines "$file" | sort -u))
        (( ${#missing[@]} )) || continue
        echo -e "\n${BOLD}Vai gravar em $PORTAGE_ETC/$file:${NC}"
        printf '  + %s\n' "${missing[@]}"
        if [[ "$sec" == licenses ]]; then
            _ask_yes "ACEITA essas licenças?" || { rc=1; continue; }
        else
            _ask_yes "Gravar?" || { rc=1; continue; }
        fi
        _write_etc "$file" "${missing[@]}" || rc=1
    done

    local mk="$PORTAGE_ETC/make.conf" want cur t add=()
    [[ -f "$mk" ]] || return "$rc"
    want="$(_comp_section make.conf | sed -n 's/^USE="\(.*\)"$/\1/p')"
    cur=" $(_make_var USE) "
    for t in $(printf '%s' "$want"); do
        [[ "$cur" == *" $t "* ]] || add+=("$t")
    done
    if (( ${#add[@]} )); then
        echo -e "\n${BOLD}Vai adicionar ao USE do make.conf:${NC} ${add[*]}"
        if _ask_yes "Gravar?"; then
            printf '\nUSE="${USE} %s"\n' "${add[*]}" | sudo tee -a "$mk" >/dev/null || rc=1
        else rc=1; fi
    fi
    want="$(_comp_section make.conf | sed -n 's/^COMMON_FLAGS="\(.*\)"$/\1/p')"
    cur="$(_make_var COMMON_FLAGS)"
    if [[ -n "$want" && "$want" != "$cur" ]]; then
        echo -e "\n${BOLD}COMMON_FLAGS:${NC} '$cur' → '$want'"
        if ! grep -q '^COMMON_FLAGS=' "$mk" || [[ "$want" == *['|&\"']* ]]; then
            warn "Ajuste o COMMON_FLAGS no make.conf manualmente."; rc=1
        elif _ask_yes "Gravar?"; then
            sudo sed -i "s|^COMMON_FLAGS=.*|COMMON_FLAGS=\"$want\"|" "$mk" || rc=1
        else rc=1; fi
    fi
    return "$rc"
}

_apply_overlays() {
    local repo d have rc=0
    local repos=()
    mapfile -t repos < <(sed -n 's/^\[\(.*\)\]$/\1/p' "$CONF" | grep -vx -e pacman -e yay -e gentoo | sort -u)
    for repo in "${repos[@]:-}"; do
        [[ -n "$repo" ]] || continue
        have=0
        for d in "$PORTAGE_REPOS"/*; do
            [[ -d "$d" && "$(_repo_name "$d")" == "$repo" ]] && have=1
        done
        (( have )) && continue
        if ! eselect repository list >/dev/null 2>&1; then
            warn "Falta o overlay '$repo'. Instale app-eselect/eselect-repository e rode de novo."; rc=1
        elif _ask_yes "Habilitar e sincronizar o overlay '$repo'?"; then
            sudo eselect repository enable "$repo" && sudo emaint sync -r "$repo" || rc=1
        else rc=1; fi
    done
    return "$rc"
}

backend_presync() {
    _apply_overlays || warn "Há overlay do .conf não habilitado."
    _comp_apply || warn "Parte do comp.conf não foi aplicada."
}

cmd_comp() {
    need_conf
    case "${1:-}" in
        save)  _comp_save 0 ;;
        apply) _comp_apply ;;
        *)     die "Uso: comp save|apply" ;;
    esac
}
