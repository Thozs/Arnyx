#!/usr/bin/env bash

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(dirname "$SCRIPT_DIR")"

BACKEND=""
VERSION_OVERRIDE=""

for arg in "$@"; do
    case "$arg" in
        --backend=*) BACKEND="${arg#--backend=}" ;;
        --version=*) VERSION_OVERRIDE="${arg#--version=}" ;;
        *) echo "Erro: argumento desconhecido '$arg' (use --backend=arch ou --backend=gentoo)." >&2; exit 1 ;;
    esac
done

if [[ -z "$BACKEND" ]]; then
    os_id=""; os_like=""
    if [[ -f /etc/os-release ]]; then
        os_id="$(sed -n 's/^ID=//p' /etc/os-release | head -n1 | tr -d "\"'")"
        os_like="$(sed -n 's/^ID_LIKE=//p' /etc/os-release | head -n1 | tr -d "\"'")"
    fi
    case " $os_id $os_like " in
        *" gentoo "*) BACKEND="gentoo" ;;
        *" arch "*|*" archlinux "*) BACKEND="arch" ;;
        *) echo "Erro: distro não suportada (ID='${os_id:-?}'). Backends: arch e gentoo." >&2; exit 1 ;;
    esac
fi

CORE="$REPO_ROOT/src/core.sh"
OUT="$REPO_ROOT/bin/arn"
GLUE_FILES=()

# Detect Arnyx version from Git tags or an explicit override.
BUILD_VERSION="${VERSION_OVERRIDE:-}"

if [[ -z "$BUILD_VERSION" ]]; then
    GIT_DESCRIBE="$(git -C "$REPO_ROOT" describe \
        --tags --long --dirty --match "v[0-9]*" 2>/dev/null || true)"

    if [[ "$GIT_DESCRIBE" =~ ^v([0-9]+\.[0-9]+\.[0-9]+)-([0-9]+)-g([[:xdigit:]]+)(-dirty)?$ ]]; then
        BASE_VERSION="${BASH_REMATCH[1]}"
        COMMITS_AHEAD="${BASH_REMATCH[2]}"
        COMMIT_HASH="${BASH_REMATCH[3]}"
        DIRTY="${BASH_REMATCH[4]}"

        if [[ "$COMMITS_AHEAD" == "0" && -z "$DIRTY" ]]; then
            BUILD_VERSION="$BASE_VERSION"
        else
            BUILD_VERSION="${BASE_VERSION}-dev.${COMMITS_AHEAD}+g${COMMIT_HASH}"
            [[ "$DIRTY" == "-dirty" ]] && BUILD_VERSION+=".dirty"
        fi
    else
        VERSION_LINE="$(grep -m1 "^VERSION=" "$CORE" || true)"
        BUILD_VERSION="${VERSION_LINE#VERSION=\"}"
        BUILD_VERSION="${BUILD_VERSION%\"}"
    fi
fi

if [[ ! "$BUILD_VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+([+-][0-9A-Za-z.+-]+)?$ ]]; then
    echo "Erro: versao invalida: $BUILD_VERSION" >&2
    exit 1
fi

case "$BACKEND" in
    arch)
        GLUE_FILES=(
            "$REPO_ROOT/backends/arch/arch.sh"
            "$REPO_ROOT/backends/arch/sources/pacman.sh"
            "$REPO_ROOT/backends/arch/sources/aur.sh"
        )
        ;;
    gentoo)
        GLUE_FILES=(
            "$REPO_ROOT/backends/gentoo/gentoo.sh"
            "$REPO_ROOT/backends/gentoo/conf.sh"
            "$REPO_ROOT/backends/gentoo/sources/portage.sh"
        )
        ;;
    *)
        echo "Erro: backend desconhecido '$BACKEND' (use arch ou gentoo)." >&2
        exit 1
        ;;
esac

for f in "${GLUE_FILES[@]}" "$CORE"; do
    [[ -f "$f" ]] || { echo "Erro: $f não encontrado." >&2; exit 1; }
done

mkdir -p "$(dirname "$OUT")"
{
    echo "#!/usr/bin/env bash"
    echo
    for f in "${GLUE_FILES[@]}"; do
        tail -n +2 "$f"
        echo
    done
    tail -n +2 "$CORE"
} > "$OUT"

chmod +x "$OUT"

# Stamp the detected version into the generated executable.
if ! grep -q "^VERSION=\"[^\"]*\"$" "$OUT"; then
    echo "Erro: variavel VERSION nao encontrada no executavel gerado." >&2
    exit 1
fi

sed -i "s/^VERSION=\"[^\"]*\"$/VERSION=\"$BUILD_VERSION\"/" "$OUT"

echo "✓ Arnyx version: $BUILD_VERSION"

if [[ "$BACKEND" == "gentoo" ]]; then
    # No core, "pacman" é só o rótulo da fonte primária (sem chamada ao
    # binário): a troca por "portage" e a limpeza do AUR são textuais.
    sed -i 's/\bpacman\b/portage/g' "$OUT"

    # Validação fixa [pacman]/[yay] não vale no Gentoo (seções são
    # repositórios); conf.sh traz o stub. Remove a do core gerado.
    awk '
        /^# Seção desconhecida/ { skip=1 }
        skip && /^}/ { skip=0; next }
        !skip { print }
    ' "$OUT" > "$OUT.tmp" && mv "$OUT.tmp" "$OUT"
    chmod +x "$OUT"

    sed -i \
        -e '/Seção \[yay\]/d' \
        -e '/^\[yay\]$/d' \
        -e '/echo "\[yay\]"/d' \
        -e 's/"\$manager" == "portage" || "\$manager" == "yay"/"$manager" == "portage"/' \
        -e 's/Uso: add <portage|yay>/Uso: add <portage>/' \
        -e 's#não encontrado nem no repo oficial nem no AUR\.#não encontrado no repo oficial.#' \
        -e 's#não encontrado com esse nome exato no repo/AUR#não encontrado com esse nome exato no repo oficial#' \
        -e 's#(repo/AUR pode ter renomeado)#(o repo pode ter renomeado)#' \
        -e 's#não verificado no repo/AUR ao adotar#não verificado no repo oficial ao adotar#' \
        -e 's/no repo oficial e no AUR/no repo oficial/' \
        -e 's/Uso: upgrade \[portage|yay\]/Uso: upgrade [portage]/' \
        -e 's#Detecta portage/AUR sozinho#Detecta portage sozinho#' \
        -e 's/Busca no repo oficial + AUR/Busca no repo oficial/' \
        -e 's/add <portage|yay> <pkg>/add <portage> <pkg>  /' \
        -e 's/Atualiza todos os pacotes (portage + AUR)/Atualiza todos os pacotes/' \
        -e '/upgrade yay .*Atualiza somente pacotes AUR/d' \
        "$OUT"

    # Remove o bloco "[yay / AUR]" do list: 11 linhas, do cabeçalho ao
    # fim do loop. Se o bloco mudar de tamanho, ajustar o skip.
    awk '
        /\[yay \/ AUR\]/ { skip=11 }
        skip>0 { skip--; next }
        { print }
    ' "$OUT" > "$OUT.tmp" && mv "$OUT.tmp" "$OUT"
    chmod +x "$OUT"

    sed -i \
        -e '/arnua *→ arn upgrade yay/d' \
        -e '/arnrb *→ arn rollback/a\  arnunmask               → arn unmask' \
        "$OUT"
fi

echo "✓ bin/arn gerado (backend: $BACKEND) a partir de backends/$BACKEND/* + src/core.sh"
