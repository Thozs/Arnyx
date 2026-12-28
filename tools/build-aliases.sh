#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(dirname "$SCRIPT_DIR")"
OUT_DIR="$REPO_ROOT/aliases"
TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/arnyx-aliases.XXXXXX")"
TMP_REPO="$TMP_DIR/repo"

trap 'rm -rf -- "$TMP_DIR"' EXIT

mkdir -p "$TMP_REPO/tools"
cp -a "$REPO_ROOT/src" "$REPO_ROOT/backends" "$TMP_REPO/"
cp "$REPO_ROOT/tools/build-arn.sh" "$TMP_REPO/tools/build-arn.sh"

# Compila os dois backends em uma cópia temporária; não altera bin/arn do repo.
for backend in arch gentoo; do
    bash "$TMP_REPO/tools/build-arn.sh" --backend="$backend" >/dev/null
    cp "$TMP_REPO/bin/arn" "$TMP_DIR/$backend-arn"
done

extract_pairs() {
    awk -v marker='${BOLD}ALIASES FISH${NC}' '
        $0 == marker { capture=1; next }
        capture && /^[[:space:]]*$/ { exit }
        capture && /→/ {
            line=$0
            sub(/^[ \t]+/, "", line)
            n=split(line, parts, /[ \t]+→[ \t]+/)
            if (n == 2) print parts[1] "\t" parts[2]
        }
    ' "$1" | LC_ALL=C sort -u
}

arch_pairs="$(extract_pairs "$TMP_DIR/arch-arn")"
gentoo_pairs="$(extract_pairs "$TMP_DIR/gentoo-arn")"

[[ -n "$arch_pairs" && -n "$gentoo_pairs" ]] || {
    echo "Erro: não consegui extrair os aliases dos dois backends." >&2
    exit 1
}

common_pairs="$(comm -12 <(printf '%s\n' "$arch_pairs") <(printf '%s\n' "$gentoo_pairs"))"
arch_only="$(comm -23 <(printf '%s\n' "$arch_pairs") <(printf '%s\n' "$gentoo_pairs"))"
gentoo_only="$(comm -13 <(printf '%s\n' "$arch_pairs") <(printf '%s\n' "$gentoo_pairs"))"

write_pair_files() {
    local pairs="$1" fish_out="$2" sh_out="$3"
    : > "$fish_out"
    : > "$sh_out"

    while IFS=$'\t' read -r name cmd; do
        [[ -n "$name" && -n "$cmd" ]] || continue
        printf "alias %s '%s'\n" "$name" "$cmd" >> "$fish_out"
        printf "alias %s='%s'\n" "$name" "$cmd" >> "$sh_out"
    done <<< "$pairs"
}

mkdir -p "$OUT_DIR/fish" "$OUT_DIR/sh"

write_pair_files "$common_pairs" "$OUT_DIR/fish/aliases.fish" "$OUT_DIR/sh/aliases.sh"
write_pair_files "$arch_only" "$OUT_DIR/fish/arch.fish" "$OUT_DIR/sh/arch.sh"
write_pair_files "$gentoo_only" "$OUT_DIR/fish/gentoo.fish" "$OUT_DIR/sh/gentoo.sh"

printf '✓ Aliases comuns: %s\n' "$(printf '%s\n' "$common_pairs" | wc -l)"
printf '✓ Aliases Arch:   %s\n' "$(printf '%s\n' "$arch_only" | wc -l)"
printf '✓ Aliases Gentoo: %s\n' "$(printf '%s\n' "$gentoo_only" | wc -l)"
echo "✓ Arquivos Fish e Bash/Zsh gerados por backend."
