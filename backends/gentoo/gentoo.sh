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

    if [[ "$manager" == "pacman" ]]; then
        portage_install_batch "${pkgs[@]}" && return 0
    else
        warn "Seção '[$manager]' não é suportada no backend Gentoo. Pulando: ${pkgs[*]}"
        return 0
    fi

    warn "Instalação em lote falhou, tentando pacote a pacote pra achar o culpado..."
    local pkg
    for pkg in "${pkgs[@]}"; do
        pkg_installed_now "$pkg" || _install_pkg "$manager" "$pkg" || true
    done
}

primary_available()   { portage_available "$@"; }
primary_search()      { portage_search "$@"; }
primary_upgrade()     { portage_upgrade "$@"; }

secondary_available() { return 1; }
secondary_search()    { :; }
secondary_upgrade()   { :; }
aur_detect_helper()   { echo ""; }

backend_foreign_list() { :; }

backend_populate_installed() {
    command -v qlist >/dev/null 2>&1 || { warn "qlist não encontrado (pacote app-portage/portage-utils). Instale: sudo emerge --ask=n app-portage/portage-utils"; return; }

    declare -A world_set=()
    if [[ -f /var/lib/portage/world ]]; then
        local w
        while IFS= read -r w; do
            [[ -n "$w" && "$w" != \#* ]] && world_set["$w"]=1
        done < /var/lib/portage/world
    fi

    local line cat_pkg ver name
    while IFS= read -r line; do
        [[ -z "$line" ]] && continue
        if [[ "$line" =~ ^(.+)-([0-9][0-9A-Za-z_.]*(-r[0-9]+)?)$ ]]; then
            cat_pkg="${BASH_REMATCH[1]}"
            ver="${BASH_REMATCH[2]}"
        else
            continue
        fi
        name="${cat_pkg#*/}"
        INSTALLED_SET["$name"]=1
        INSTALLED_VER["$name"]="$ver"
        if [[ -n "${world_set[$cat_pkg]:-}" || -n "${world_set[$name]:-}" ]]; then
            EXPLICIT_SET["$name"]=1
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
        { n=split($0,a,"/"); last=a[n]
          if ($0==p || last==p) { found=1; exit } }
        END { exit !found }
    ' /var/lib/portage/world 2>/dev/null; then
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
    pretend_out="$(emerge --pretend --autounmask=y "$pkg" 2>&1)"
    local reason
    reason="$(grep -E 'masked by|keyword changes are necessary|^\[ebuild' <<< "$pretend_out" | head -n 6)"

    if [[ -z "$reason" ]]; then
        err "Não consegui determinar o motivo (nome errado ou erro do emerge). Rode manualmente: emerge --pretend --autounmask=y $pkg"
        return 1
    fi

    echo -e "\n${BOLD}Motivo do mask:${NC}"
    echo "$reason" | sed 's/^/  /'
    echo

    local use_autounmask_license=0
    local has_license_issue=0
    grep -q 'license(s)' <<< "$reason" && has_license_issue=1
    grep -q 'following license changes are necessary to proceed' <<< "$pretend_out" && has_license_issue=1

    if (( has_license_issue )); then
        local -A seen_lic=()
        local licenses=()

        local lic_a_lines=() lic_line n p
        mapfile -t lic_a_lines < <(grep -oP "A copy of the '[^']+' license is located at '[^']+'\." <<< "$pretend_out" | sort -u)
        for lic_line in "${lic_a_lines[@]}"; do
            n="$(grep -oP "(?<=A copy of the ')[^']+" <<< "$lic_line")"
            p="$(grep -oP "(?<=located at ')[^']+" <<< "$lic_line")"
            [[ -n "${seen_lic[$n]:-}" ]] && continue
            seen_lic["$n"]=1
            licenses+=("$n"$'\t'"$p")
        done

        local lic_b_names=()
        mapfile -t lic_b_names < <(awk '
            /following license changes are necessary to proceed/ { grab=1; next }
            grab && /^[[:space:]]*$/ { exit }
            grab && /^[[:space:]]*#/ { next }
            grab && /^[[:space:]]*\(/ { next }
            grab {
                n = split($0, toks, /[[:space:]]+/)
                for (i = 2; i <= n; i++) if (toks[i] != "") print toks[i]
            }
        ' <<< "$pretend_out" | sort -u)
        for n in "${lic_b_names[@]}"; do
            [[ -n "${seen_lic[$n]:-}" ]] && continue
            seen_lic["$n"]=1
            p="$(compgen -G "/var/db/repos/*/licenses/$n" 2>/dev/null | head -n1)"
            licenses+=("$n"$'\t'"$p")
        done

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

raw_orig = orig_path
if raw_orig.parent == Path("/etc/portage"):
    config_dir = raw_orig
    if raw_orig.is_file():
        legacy_content = raw_orig.read_text()
        raw_orig.unlink()
        raw_orig.mkdir(parents=True, exist_ok=True)
        (raw_orig / "_legacy").write_text(legacy_content)
    elif not raw_orig.exists():
        raw_orig.mkdir(parents=True, exist_ok=True)
else:
    config_dir = raw_orig.parent

orig = (config_dir / "_legacy").read_text().splitlines() if (config_dir / "_legacy").exists() else []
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
    s = line.strip()
    if not s:
        continue
    if s.startswith('#'):
        current.append(line)
    else:
        current.append(line)
        chunks.append(current)
        current = []
if current:
    chunks.append(current)

if not chunks:
    print("  (nenhuma linha nova — ._cfg* idêntico ao original)")
    sys.exit(0)

dir_ = config_dir
wrote = []
for chunk in chunks:
    atom = next((l for l in chunk if l.strip() and not l.strip().startswith('#')), None)
    if not atom:
        continue
    pkg = extract_pkg(atom)
    if not pkg:
        continue
    target = dir_ / pkg
    existing = target.read_text().splitlines() if target.exists() else []
    to_write = [l for l in chunk if l not in existing]
    if to_write:
        with target.open('a') as f:
            for l in to_write:
                f.write(l + '\n')
        wrote.append((str(target), to_write))

if not wrote:
    print("  (nada novo pra gravar)")
    sys.exit(0)

print(f"Vai gravar em {dir_}:")
for path, lines in wrote:
    print(f"  {Path(path).name}")
    for l in lines:
        if not l.strip().startswith('#'):
            print(f"    + {l.strip()}")
PYEXTRACT
                sudo python3 "$py_helper" "$orig" "$cfg"
                rm -f "$py_helper"

                echo
                local apply_reply
                read -r -p "$(echo -e "${YELLOW}?${NC} Confirmar? [s/N] ")" apply_reply
                if [[ "$apply_reply" =~ ^[sS]$ ]]; then
                    sudo rm -f "$cfg"
                    applied_files+=("$orig (extraído por pacote)")
                    ok "Aplicado."
                else
                    skipped_files+=("$orig")
                    info "Cancelado — nada foi alterado."
                fi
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

        if (( ${#skipped_files[@]} > 0 )); then
            warn "${#skipped_files[@]} arquivo(s) ficaram pendentes — rode 'sudo etc-update' (ou dispatch-conf) pra resolvê-los."
        fi

        info "Depois: arn install $pkg"
    else
        err "Falha ao desmascarar '$pkg'. Nada foi registrado no log."
        return 1
    fi
}
