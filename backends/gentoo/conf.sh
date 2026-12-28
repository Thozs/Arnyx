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

# Seções do Gentoo são repositórios: sem validação fixa de nomes.
_validate_conf_sections() { return 0; }

backend_get_section() {
    [[ "$1" == pacman ]] || return 0
    awk '
        /^[[:space:]]*\[/ {
            line = $0
            gsub(/^[[:space:]]*\[|\][[:space:]]*$/, "", line)
            gsub(/^[[:space:]]+|[[:space:]]+$/, "", line)
            in_sec = (line != "yay")
            next
        }
        in_sec && $0 !~ /^[[:space:]]*(#|$)/ { print $1 }
    ' "$CONF"
}

backend_conf_section() {
    local r="gentoo"
    [[ "$1" == */* ]] && r="$(pkg_repo "$1")"
    [[ "$r" == gentoo ]] && r="pacman"
    echo "$r"
}

declare -A _PICKED=() _UNRESOLVED=()
MIGRATE_NAMES=()
MIGRATE_SKIP="${XDG_STATE_HOME:-$HOME/.local/state}/arnyx/migrate-skip"

_bare_names() {
    local f
    for f in "$CONF" "$LOCK"; do
        [[ -f "$f" ]] || continue
        awk '/^[[:space:]]*\[/ { line=$0; gsub(/^[[:space:]]*\[|\][[:space:]]*$/, "", line); gsub(/^[[:space:]]+|[[:space:]]+$/, "", line); s = (line != "yay"); next } s && $0 !~ /^[[:space:]]*(#|$)/ && $1 !~ /\// { print $1 }' "$f"
    done | sort -u
}

_pending_names() {
    comm -23 <(_bare_names) <(sort -u "$MIGRATE_SKIP" 2>/dev/null)
}

_skip_names() {
    mkdir -p "${MIGRATE_SKIP%/*}" && printf '%s\n' "$@" >> "$MIGRATE_SKIP"
}

_convert_names() {
    local file="$1" name target tmp
    for name in "${MIGRATE_NAMES[@]}"; do
        awk -v n="$name" '$1 == n { f = 1 } END { exit !f }' "$file" || continue
        [[ -z "${_UNRESOLVED[$name]:-}" ]] || continue
        local found=()
        mapfile -t found < <(_installed_atoms "$name")
        (( ${#found[@]} )) || mapfile -t found < <(_tree_atoms "$name")
        CANON="${_PICKED[$name]:-}"
        if [[ -z "$CANON" ]] && ! { (( ${#found[@]} )) && _pick_atom "$name" "${found[@]}"; }; then
            _UNRESOLVED["$name"]=1
            if (( ${#found[@]} < 2 )) || [[ -t 0 ]]; then
                _skip_names "$name"
                warn "'$name' ficou sem categoria — corrija com 'arn edit' (não aviso de novo)."
            fi
            continue
        fi
        _PICKED["$name"]="$CANON"
        [[ -f "$file.antes-categoria" ]] || cp "$file" "$file.antes-categoria"
        target="$(backend_conf_section "$CANON")"
        grep -Fxq -- "$CANON" "$file" && target=""
        tmp="$(mktemp)"
        awk -v n="$name" -v new="$CANON" -v target="[$target]" '
            /^[[:space:]]*\[/ { sec = $0; gsub(/^[[:space:]]+|[[:space:]]+$/, "", sec) }
            /^# não verificado/ { if (held != "") print held; held = $0; next }
            $1 == n { held = ""; if (sec == target && !done) { print new; done = 1 } next }
            { if (held != "") { print held; held = "" } print }
            END { if (held != "") print held }
        ' "$file" > "$tmp" && mv "$tmp" "$file"
        grep -Fxq -- "$CANON" "$file" || CONF="$file" _add_to_conf pacman "$CANON"
        ok "${file##*/}: $name → $CANON"
    done
}

backend_migrate() {
    local force="${1:-0}" reply=""
    if (( force )); then
        mapfile -t MIGRATE_NAMES < <(_bare_names)
    else
        mapfile -t MIGRATE_NAMES < <(_pending_names)
    fi
    (( ${#MIGRATE_NAMES[@]} )) || return 0
    warn "Nomes sem categoria no .conf/lock: ${MIGRATE_NAMES[*]}"
    info "A conversão reescreve os arquivos; o original fica em *.antes-categoria."
    read -r -p "$(echo -e "${YELLOW}?${NC} Converter para categoria/nome? [s/N] ")" reply || return 0
    if [[ ! "$reply" =~ ^[sS]$ ]]; then
        _skip_names "${MIGRATE_NAMES[@]}"
        info "Nada alterado. Não pergunto de novo; rode 'arn comp migrate' quando quiser."
        return 0
    fi
    _convert_names "$CONF"
    [[ -f "$LOCK" ]] && _convert_names "$LOCK"
    return 0
}

backend_migrate_hint() {
    local names=()
    mapfile -t names < <(_pending_names)
    (( ${#names[@]} )) || return 0
    [[ -f "$MIGRATE_SKIP.avisado" ]] && return 0
    warn "Há nomes sem categoria no .conf (${names[*]}). Rode: arn comp migrate"
    mkdir -p "${MIGRATE_SKIP%/*}" && : > "$MIGRATE_SKIP.avisado"
}

backend_list() {
    local line ver
    while IFS= read -r line; do
        if [[ "$line" =~ ^[[:space:]]*\[ ]]; then
            echo -e "\n${BOLD}${line//[[:space:]]/}${NC}"
        elif [[ "$line" =~ ^[[:space:]]*[^#[:space:]] ]]; then
            line="${line#"${line%%[![:space:]]*}"}"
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
    awk -v sec="$1" '
        /^[[:space:]]*\[/ {
            line = $0
            gsub(/^[[:space:]]*\[|\][[:space:]]*$/, "", line)
            gsub(/^[[:space:]]+|[[:space:]]+$/, "", line)
            s = (line == sec)
            next
        }
        s && $0 !~ /^[[:space:]]*(#|$)/
    ' "$f"
}

_etc_lines() {
    local p="$PORTAGE_ETC/$1"
    [[ -e "$p" ]] || return 0
    find -L "$p" -type f ! -name '._cfg*' ! -name '*~' -print0 2>/dev/null | sort -z | xargs -0 -r cat \
        | sed -E 's/#.*$//; s/[[:space:]]+/ /g; s/^ //; s/ $//' | grep -v -e '^$' -e 'CPU_FLAGS_' || true
}

_make_var() {
    local mk="$PORTAGE_ETC/make.conf" files=()
    [[ -e "$mk" ]] || return 0
    mapfile -t files < <(find -L "$mk" -type f ! -name '._cfg*' ! -name '*~' | sort)
    (( ${#files[@]} )) || return 0
    awk -v want="$1" -v q="'" '
        function ref(    name, m) {
            m = substr(s, i)
            if (match(m, /^\$\{[A-Za-z_][A-Za-z0-9_]*\}/)) name = substr(m, 3, RLENGTH - 3)
            else if (match(m, /^\$[A-Za-z_][A-Za-z0-9_]*/)) name = substr(m, 2, RLENGTH - 1)
            else { i++; return "$" }
            i += RLENGTH
            return vars[name]
        }
        function value(    v, c, quote) {
            while (i <= len) {
                c = substr(s, i, 1)
                if (quote == q) { if (c == q) quote = ""; else v = v c; i++; continue }
                if (c == "\\") { c = substr(s, i + 1, 1); if (c != "\n") v = v c; i += 2; continue }
                if (c == "$") { v = v ref(); continue }
                if (quote == "\"") { if (c == "\"") quote = ""; else v = v c; i++; continue }
                if (c == "\"" || c == q) { quote = c; i++; continue }
                if (c ~ /[ \t\n;#]/) break
                v = v c; i++
            }
            return v
        }
        function parse(text,    s0, i0, l0, m, path, line, sub_text) {
            s0 = s; i0 = i; l0 = len
            s = text; i = 1; len = length(s)
            while (i <= len) {
                m = substr(s, i)
                if (match(m, /^[ \t\n;]+/)) { i += RLENGTH; continue }
                if (match(m, /^#[^\n]*/)) { i += RLENGTH; continue }
                if (match(m, /^(export|source)[ \t]+/)) {
                    i += RLENGTH
                    if (m ~ /^source/ && depth < 5) {
                        path = value(); sub_text = ""
                        while ((getline line < path) > 0) sub_text = sub_text line "\n"
                        close(path)
                        depth++; parse(sub_text); depth--
                    }
                    continue
                }
                if (match(m, /^[A-Za-z_][A-Za-z0-9_]*=/)) {
                    line = substr(m, 1, RLENGTH - 1)
                    i += RLENGTH
                    vars[line] = value()
                    continue
                }
                if (match(m, /^[^ \t\n;]+/)) i += RLENGTH; else i++
            }
            s = s0; i = i0; len = l0
        }
        { all = all $0 "\n" }
        END {
            parse(all)
            n = split(vars[want], t, /[ \t\n]+/)
            for (k = 1; k <= n; k++) if (t[k] != "") out = out (out == "" ? "" : " ") t[k]
            print out
        }
    ' "${files[@]}"
}

_comp_render() {
    local merge="$1" kind var v
    echo "[make.conf]"
    local kept=""
    (( merge )) && kept="$(_comp_section make.conf)"
    [[ -n "$kept" ]] && printf '%s\n' "$kept"
    for var in USE COMMON_FLAGS; do
        grep -q "^$var=" <<< "$kept" && continue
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

declare -A _LIC_REPLY=()

_license_path() { compgen -G "$PORTAGE_REPOS/*/licenses/$1" 2>/dev/null | head -n1; }

_license_ok() {
    local lic="$1" path reply=""
    if [[ ! "$lic" =~ ^[A-Za-z0-9][A-Za-z0-9+_.-]*$ ]]; then
        warn "'$lic' é grupo ou curinga: não aceito automaticamente. Resolva em $PORTAGE_ETC/package.license."
        return 1
    fi
    [[ -n "${_LIC_REPLY[$lic]:-}" ]] && return "${_LIC_REPLY[$lic]%% *}"
    path="$(_license_path "$lic")"
    if [[ -z "$path" || ! -r "$path" ]]; then
        warn "Texto da licença '$lic' não encontrado: não aceito. Resolva manualmente."
        _LIC_REPLY["$lic"]=1
        return 1
    fi
    echo -e "\n${BOLD}── Licença '$lic' ($path) ──${NC}\n"
    cat "$path"
    echo -e "\n${BOLD}── Fim da licença '$lic' ──${NC}\n"
    read -r -p "$(echo -e "${YELLOW}?${NC} Você leu e ACEITA a licença '$lic'? [a/N] ")" reply
    if [[ "$reply" =~ ^[aA]$ ]]; then _LIC_REPLY["$lic"]=0; return 0; fi
    _LIC_REPLY["$lic"]=1
    return 1
}

_comp_apply() {
    [[ -f "$(_comp_file)" ]] || return 0
    local kind sec file line rc=0
    for kind in "${COMP_KINDS[@]}"; do
        sec="${kind%%:*}" file="${kind#*:}"
        local missing=()
        mapfile -t missing < <(comm -23 <(_comp_section "$sec" | sed -E 's/#.*$//; s/[[:space:]]+/ /g; s/ $//' | sed '/^$/d' | sort -u) <(_etc_lines "$file" | sort -u))
        (( ${#missing[@]} )) || continue
        echo -e "\n${BOLD}Vai gravar em $PORTAGE_ETC/$file:${NC}"
        printf '  + %s\n' "${missing[@]}"
        if [[ "$sec" == licenses ]]; then
            local line lic ok_line accepted=() tok=()
            for line in "${missing[@]}"; do
                ok_line=1
                read -ra tok <<< "$line"
                for lic in "${tok[@]:1}"; do
                    [[ "$lic" == -* ]] || _license_ok "$lic" || ok_line=0
                done
                if (( ok_line )); then accepted+=("$line"); else warn "Não será gravado: $line"; rc=1; fi
            done
            (( ${#accepted[@]} )) || continue
            missing=("${accepted[@]}")
            printf '  + %s\n' "${missing[@]}"
        fi
        _ask_yes "Gravar?" || { rc=1; continue; }
        _write_etc "$file" "${missing[@]}" || rc=1
    done

    local mk="$PORTAGE_ETC/make.conf" want cur t add=()
    [[ -f "$mk" ]] || return "$rc"
    want="$(_comp_section make.conf | sed -n 's/^USE="\(.*\)"$/\1/p')"
    cur=" $(_make_var USE) "
    local want_use=()
    read -ra want_use <<< "$want"
    for t in "${want_use[@]}"; do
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
        if ! grep -qE '^COMMON_FLAGS="[^"\\]*"[[:space:]]*(#.*)?$' "$mk" || [[ "$want" == *['|&\"']* ]]; then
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
    mapfile -t repos < <(sed -n 's/^[[:space:]]*\[[[:space:]]*\(.*[^[:space:]]\)[[:space:]]*\][[:space:]]*$/\1/p' "$CONF" | grep -vx -e pacman -e yay -e gentoo | sort -u)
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
    (( $# == 1 )) || die "Uso: comp save|apply|migrate"
    need_conf
    case "${1:-}" in
        save)    _comp_save 0 ;;
        apply)   _comp_apply ;;
        migrate) backend_migrate 1 ;;
        *)       die "Uso: comp save|apply|migrate" ;;
    esac
}
