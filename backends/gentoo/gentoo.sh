#!/usr/bin/env bash

GENTOO_SOURCES=(portage)

PKG_DB_PATH="/var/db/pkg"

backend_check_available() { command -v emerge >/dev/null 2>&1; }
backend_unavailable_msg() { echo "Isso não é um sistema Gentoo (emerge não encontrado)."; }

_install_pkg() {
    local manager="$1" pkg="$2" keep_on_fail="${3:-0}" rc
    if [[ "$manager" == "pacman" ]]; then
        portage_install "$pkg"
        rc=$?
        (( rc == 0 )) && return 0
        if (( rc == 2 )); then
            warn "'$pkg' está mascarado no Portage — não é 'não encontrado', só falta desmascarar."
            info "Rode: arn unmask $pkg"
            return 1
        fi
        if (( rc == 4 )); then
            info "Instalação de '$pkg' cancelada."
            (( keep_on_fail )) || _remove_from_conf "$pkg"
            return 1
        fi
        if (( rc == 3 )); then
            warn "Build de '$pkg' interrompido (Ctrl+C) — mantido no .conf."
            return 1
        fi
    else
        warn "Seção '[$manager]' não é suportada no backend Gentoo. Pulando '$pkg'."
        return 1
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

    if (( ${#pkgs[@]} == 1 )); then
        _install_pkg "$manager" "${pkgs[0]}" "${BATCH_KEEP:-0}"
        return
    fi

    if [[ "$manager" == "pacman" ]]; then
        local batch_rc=0
        portage_install_batch "${pkgs[@]}" || batch_rc=$?
        (( batch_rc == 0 )) && return 0
        if (( batch_rc == 130 )); then
            info "Instalação cancelada ou interrompida."
            return 1
        fi
    else
        warn "Seção '[$manager]' não é suportada no backend Gentoo. Pulando: ${pkgs[*]}"
        return 0
    fi

    warn "Instalação em lote falhou, tentando pacote a pacote pra achar o culpado..."
    local pkg rc=0
    for pkg in "${pkgs[@]}"; do
        pkg_installed_now "$pkg" || _install_pkg "$manager" "$pkg" "${BATCH_KEEP:-0}" || rc=1
    done
    return "$rc"
}

backend_resolve_batch() {
    RESOLVED=()
    command -v arn-query >/dev/null 2>&1 || return 0
    local _out _n _w
    _out="$(arn-query gentoo resolve "$@" 2>/dev/null)" || return 0
    while IFS=$'\t' read -r _n _w; do
        [[ -n "$_n" ]] && RESOLVED["$_n"]="$_w"
    done <<< "$_out"
}

primary_available() {
    if [[ "$1" == */* ]]; then compgen -G "$PORTAGE_REPOS/*/$1/*.ebuild" >/dev/null; else portage_available "$1"; fi
}
primary_search()      { portage_search "$@"; }
primary_upgrade()     { portage_upgrade "$@"; }

secondary_available() { return 1; }
secondary_search()    { :; }
secondary_upgrade()   { :; }
backend_has_secondary() { return 1; }
aur_detect_helper()   { echo ""; }

backend_foreign_list() { :; }

backend_populate_installed() {
    if command -v arn-query >/dev/null 2>&1; then
        local _out _n _v _e
        if _out="$(arn-query gentoo installed 2>/dev/null)" && [[ "$_out" == */* ]]; then
            while IFS=$'\t' read -r _n _v _e; do
                [[ -z "$_n" ]] && continue
                INSTALLED_SET["$_n"]=1
                INSTALLED_VER["$_n"]="$_v"
                [[ "$_e" == 1 ]] && EXPLICIT_SET["$_n"]=1
            done <<< "$_out"
            return 0
        fi
    fi

    command -v qlist >/dev/null 2>&1 || { warn "qlist não encontrado (pacote app-portage/portage-utils). Instale: sudo emerge --ask=n app-portage/portage-utils"; return; }

    declare -A world_set=()
    local world="${ARN_PORTAGE_WORLD:-/var/lib/portage/world}"
    if [[ -f "$world" ]]; then
        local w
        while IFS= read -r w; do
            w="${w%%:*}"
            [[ -n "$w" && "$w" != \#* ]] && world_set["$w"]=1
        done < "$world"
    fi

    local line cat_pkg
    while IFS= read -r line; do
        [[ "$line" =~ $PF_RE ]] || continue
        cat_pkg="${BASH_REMATCH[1]}"
        INSTALLED_SET["$cat_pkg"]=1
        INSTALLED_VER["$cat_pkg"]="${BASH_REMATCH[2]}"
        if [[ -n "${world_set[$cat_pkg]:-}" || -n "${world_set[${cat_pkg#*/}]:-}" ]]; then
            EXPLICIT_SET["$cat_pkg"]=1
        fi
    done < <(qlist -Iv 2>/dev/null)
}

pkg_installed_now() {
    command -v qlist >/dev/null 2>&1 || return 1
    [[ -n "$(qlist -Ie "$1" 2>/dev/null)" ]]
}

pkg_remove()       { sudo emerge --ask --depclean "$1"; }
pkg_remove_force() { sudo emerge --ask=n --quiet --depclean "$1"; }

pkg_install_reason() {
    local pkg="$1"
    if awk -v p="$pkg" '
        { sub(/:.*/, ""); n=split($0,a,"/"); last=a[n]
          if ($0==p || last==p) { found=1; exit } }
        END { exit !found }
    ' "${ARN_PORTAGE_WORLD:-/var/lib/portage/world}" 2>/dev/null; then
        echo "Explicitly installed"
    else
        echo "Installed as a dependency"
    fi
}

pkg_reverse_deps() {
    command -v qdepends &>/dev/null || return 1
    qdepends -C -N -Q "$1" 2>/dev/null
}

pkg_reverse_deps_tool_hint() {
    echo "qdepends não encontrado (pacote app-portage/portage-utils). Instale pra ver quem depende dele: sudo emerge --ask=n app-portage/portage-utils"
}

UNMASK_LOG="${XDG_STATE_HOME:-$HOME/.local/state}/arnyx/gentoo-unmasked.log"

pkg_outdated() {
    local manager="$1" pkg="$2"
    [[ "$manager" == "pacman" ]] || return 1
    local out
    out="$(emerge --pretend --update "$pkg" 2>/dev/null)"
    grep -q '^\[ebuild' <<< "$out"
}

_unmask_strip_installed() {
    awk '
        /^!!! The following installed packages are masked/ { skip=1; next }
        skip && (/^- / || /^A copy of the / || /^[[:space:]]*$/) { next }
        { skip=0; print }
    '
}

_unmask_plan_pkgs() {
    sed -nE 's/^\[(ebuild|binary)[^]]*\][[:space:]]+([^[:space:]]+).*/\2/p' \
        | sed -E 's/::.*$//; s/-[0-9][0-9A-Za-z._]*(_[a-z]+[0-9]*)*(-r[0-9]+)?(-[0-9]+)?$//' \
        | sort -u
}

_unmask_licenses() {
    local out="$1" line n p atom lic cp
    local -A seen=()
    local plan; plan="$(_unmask_plan_pkgs <<< "$out")"

    while IFS= read -r line; do
        n="$(grep -oP "(?<=A copy of the ')[^']+" <<< "$line")"
        p="$(grep -oP "(?<=located at ')[^']+" <<< "$line")"
        [[ -z "$n" || -n "${seen[$n]:-}" ]] && continue
        seen["$n"]=1
        printf '%s\t%s\n' "$n" "$p"
    done < <(grep -oP "A copy of the '[^']+' license is located at '[^']+'\." <<< "$out" | sort -u)

    while IFS=$'\t' read -r atom lic; do
        [[ -z "$atom" || -z "$lic" ]] && continue
        cp="$(sed -E 's/^[<>=~!]+//; s/-[0-9][0-9A-Za-z._*]*(_[a-z]+[0-9]*)*(-r[0-9]+)?(-[0-9]+)?$//' <<< "$atom")"
        grep -qxF "$cp" <<< "$plan" || continue
        [[ -n "${seen[$lic]:-}" ]] && continue
        seen["$lic"]=1
        p="$(_license_path "$lic")"
        printf '%s\t%s\n' "$lic" "$p"
    done < <(awk '
        /following license changes are necessary to proceed/ { grab=1; next }
        grab && /^[[:space:]]*$/ { exit }
        grab && /^[[:space:]]*#/ { next }
        grab && /^[[:space:]]*\(/ { next }
        grab {
            n = split($0, toks, /[[:space:]]+/)
            for (i = 2; i <= n; i++) if (toks[i] != "") print toks[1] "\t" toks[i]
        }
    ' <<< "$out")
}

pkg_unmask() {
    local pkg="$1"

    if [[ ! "$pkg" =~ ^[a-zA-Z0-9][a-zA-Z0-9+_.-]*(/[a-zA-Z0-9][a-zA-Z0-9+_.-]*)?$ ]]; then
        err "Nome de pacote inválido: '$pkg'"
        return 1
    fi

    header "Unmask — $pkg"

    if emerge --pretend "$pkg" &>/dev/null; then
        ok "'$pkg' já não está mascarado — nada a fazer."
        return 0
    fi

    info "Verificando o motivo do mask..."
    local pretend_out
    pretend_out="$(emerge --pretend --autounmask=y "$pkg" 2>&1 | _unmask_strip_installed)"
    local reason
    reason="$(grep -E 'masked by|keyword changes are necessary|^\[(ebuild|binary)' <<< "$pretend_out" | head -n 6)"

    if [[ -z "$reason" ]]; then
        err "Não consegui determinar o motivo (nome errado ou erro do emerge). Rode manualmente: emerge --pretend --autounmask=y $pkg"
        return 1
    fi

    echo -e "\n${BOLD}Motivo do mask:${NC}"
    echo "$reason" | sed 's/^/  /'
    echo

    local use_autounmask_license=0
    local has_license_issue=0
    local licenses=()
    mapfile -t licenses < <(_unmask_licenses "$pretend_out")
    (( ${#licenses[@]} > 0 )) && has_license_issue=1
    grep -q 'license(s)' <<< "$reason" && has_license_issue=1

    # Licença tem gate próprio: texto completo na tela e confirmação
    # separada antes de qualquer --autounmask-license.
    if (( has_license_issue )); then
        if (( ${#licenses[@]} == 0 )); then
            err "'$pkg' precisa de aceite de licença, mas não consegui identificar qual no output do emerge."
            info "Rode manualmente antes de continuar: emerge --pretend --autounmask=y $pkg"
            return 1
        fi

        echo -e "${BOLD}${YELLOW}══════════════════════════════════════════════════${NC}"
        echo -e "${BOLD}${YELLOW}  '$pkg' exige aceitar ${#licenses[@]} licença(s) pra instalar${NC}"
        echo -e "${BOLD}${YELLOW}══════════════════════════════════════════════════${NC}"

        local entry lic_name lic_path lic_reply
        for entry in "${licenses[@]}"; do
            lic_name="${entry%%$'\t'*}"
            lic_path="${entry#*$'\t'}"

            echo -e "\n${BOLD}Licença: $lic_name${NC}"

            if [[ -n "$lic_path" && -r "$lic_path" ]]; then
                echo "Arquivo: $lic_path"
                echo -e "\n${BOLD}── Texto completo da licença '$lic_name' ──${NC}\n"
                cat "$lic_path"
                echo -e "\n${BOLD}── Fim da licença '$lic_name' ──${NC}\n"
            else
                warn "Não localizei o arquivo da licença '$lic_name' em /var/db/repos/*/licenses/ pra mostrar o texto aqui."
                info "Procure manualmente antes de continuar, ex.: find /var/db/repos -name '$lic_name'"
                echo
            fi

            read -r -p "$(echo -e "${YELLOW}?${NC} Você leu e ACEITA os termos da licença '$lic_name'? [a/N] ")" lic_reply
            if [[ "$lic_reply" =~ ^[aA]$ ]]; then
                ok "Licença '$lic_name' aceita."
            else
                warn "Licença '$lic_name' NÃO aceita."
                info "'$pkg' continua mascarado — nada foi alterado em /etc/portage."
                return 0
            fi
        done

        use_autounmask_license=1
        echo
    fi

    local reply
    read -r -p "$(echo -e "${YELLOW}?${NC} Desmascarar '$pkg'? Isso grava em /etc/portage/package.* (só esse pacote). [s/N] ")" reply
    [[ "$reply" =~ ^[sS]$ ]] || { info "Cancelado — '$pkg' continua mascarado."; return 0; }

    local before_list after_list
    before_list="$(mktemp)"; after_list="$(mktemp)"
    find /etc/portage -type f -name '._cfg????_*' 2>/dev/null | sort > "$before_list"

    local -a autounmask_flags=(--autounmask=y --autounmask-write)
    (( use_autounmask_license )) && autounmask_flags+=(--autounmask-license=y)

    local unmask_out
    unmask_out="$(sudo emerge --ask=n "${autounmask_flags[@]}" "$pkg" 2>&1)"
    local unmask_status=$?
    echo "$unmask_out"

    find /etc/portage -type f -name '._cfg????_*' 2>/dev/null | sort > "$after_list"
    local cfg_files=()
    mapfile -t cfg_files < <(comm -13 "$before_list" "$after_list")
    rm -f "$before_list" "$after_list"

    if (( unmask_status == 0 )) || grep -q "Autounmask changes successfully written" <<< "$unmask_out"; then
        ok "'$pkg' desmascarado (alterações pendentes pra aplicar)."

        local applied_files=() skipped_files=()
        if (( ${#cfg_files[@]} > 0 )); then
            local cfg dir base orig
            for cfg in "${cfg_files[@]}"; do
                dir="$(dirname "$cfg")"
                base="$(basename "$cfg")"
                orig="$dir/${base#._cfg????_}"

                local py_helper; py_helper="$(mktemp)"
                cat > "$py_helper" << 'PYEXTRACT'
import difflib, re, sys
from pathlib import Path

orig_path = Path(sys.argv[1])
cfg_path = Path(sys.argv[2])
mode = sys.argv[3]

top_level = orig_path.parent == Path("/etc/portage")
is_legacy_file = top_level and orig_path.is_file()
config_dir = orig_path if top_level else orig_path.parent

if is_legacy_file or (orig_path.is_file() and not top_level):
    orig = orig_path.read_text().splitlines()
elif (config_dir / "_legacy").exists():
    orig = (config_dir / "_legacy").read_text().splitlines()
else:
    orig = []
cfg = cfg_path.read_text().splitlines()

added = []
for line in difflib.unified_diff(orig, cfg, n=0, lineterm=''):
    if line.startswith('+') and not line.startswith('+++'):
        added.append(line[1:])

def extract_pkg(atom_line):
    token = atom_line.strip().split()[0] if atom_line.strip() else ''
    m = re.match(r'^(?:>=|<=|==|[=<>~])?\s*[a-zA-Z0-9+_.-]+/([a-zA-Z0-9+_.-]+?)(?:-[0-9].*)?\*?$', token)
    return m.group(1) if m else None

chunks, current = [], []
for line in added:
    if not line.strip():
        continue
    current.append(line)
    if not line.strip().startswith('#'):
        chunks.append(current)
        current = []
if current:
    chunks.append(current)

plan = []
for chunk in chunks:
    atom = next((l for l in chunk if l.strip() and not l.strip().startswith('#')), None)
    pkg = extract_pkg(atom) if atom else None
    if not pkg:
        continue
    target = config_dir / pkg
    existing = target.read_text().splitlines() if target.exists() and not is_legacy_file else []
    to_write = [l for l in chunk if l not in existing]
    if to_write:
        plan.append((target, to_write))

if not plan:
    print("  (nada novo pra gravar)")
    sys.exit(0)

if mode == "apply":
    if is_legacy_file:
        content = orig_path.read_text()
        tmp = orig_path.with_name(orig_path.name + ".arnyx-tmp")
        orig_path.rename(tmp)
        try:
            orig_path.mkdir()
            (orig_path / "_legacy").write_text(content)
            tmp.unlink()
        except Exception:
            if orig_path.is_dir():
                for f in orig_path.iterdir():
                    f.unlink()
                orig_path.rmdir()
            tmp.rename(orig_path)
            raise
    for target, lines in plan:
        existing = target.read_text().splitlines() if target.exists() else []
        with target.open('a') as f:
            for l in lines:
                if l not in existing:
                    f.write(l + '\n')

print(f"{'Gravado' if mode == 'apply' else 'Vai gravar'} em {config_dir}:")
for target, lines in plan:
    print(f"  {target.name}")
    for l in lines:
        if not l.strip().startswith('#'):
            print(f"    + {l.strip()}")
if mode == "plan" and is_legacy_file:
    print(f"  (o arquivo {orig_path.name} será convertido em diretório; o conteúdo atual vai para _legacy)")
PYEXTRACT
                sudo python3 "$py_helper" "$orig" "$cfg" plan

                echo
                local apply_reply
                read -r -p "$(echo -e "${YELLOW}?${NC} Confirmar? [s/N] ")" apply_reply
                if [[ "$apply_reply" =~ ^[sS]$ ]]; then
                    if sudo python3 "$py_helper" "$orig" "$cfg" apply >/dev/null; then
                        sudo rm -f "$cfg"
                        applied_files+=("$orig (extraído por pacote)")
                        ok "Aplicado."
                    else
                        skipped_files+=("$orig")
                        err "Falha ao gravar — o ._cfg* foi mantido, nada foi perdido."
                    fi
                else
                    skipped_files+=("$orig")
                    info "Cancelado — nada foi alterado em /etc/portage (o ._cfg* ficou pendente)."
                fi
                rm -f "$py_helper"
            done
        fi

        mkdir -p "$(dirname "$UNMASK_LOG")"
        {
            printf '%s | %s | %s' \
                "$(date '+%Y-%m-%d %H:%M:%S')" \
                "$pkg" \
                "$(echo "$reason" | tr '\n' ' ' | sed 's/  */ /g')"
            if (( ${#applied_files[@]} > 0 )); then
                printf ' | arquivos: %s' "$(printf '%s ' "${applied_files[@]}")"
            fi
            if (( use_autounmask_license )); then
                printf ' | licença(s) aceita(s) explicitamente pelo usuário'
            fi
            printf '\n'
        } >> "$UNMASK_LOG"
        info "Registrado em: $UNMASK_LOG"
        [[ -f "$CONF" ]] && _comp_save 1

        if (( ${#skipped_files[@]} > 0 )); then
            warn "${#skipped_files[@]} arquivo(s) ficaram pendentes — rode 'sudo etc-update' (ou dispatch-conf) pra resolvê-los."
        fi

        info "Depois: arn install $pkg"
    else
        err "Falha ao desmascarar '$pkg'. Nada foi registrado no log."
        return 1
    fi
}
