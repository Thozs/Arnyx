#!/usr/bin/env bash
set -uo pipefail

[[ "${1:-}" == "before" || "${1:-}" == "after" ]] || {
    echo "Uso: $0 <before|after>" >&2
    exit 1
}

OUT="/tmp/arnyx-snapshot-$1.txt"
ARN="${ARN_BIN:-arn}"

{
    echo "=== list ==="
    "$ARN" list 2>&1

    echo
    echo "=== diff ==="
    "$ARN" diff 2>&1

    echo
    echo "=== manage --all (só leitura — cancela com ESC assim que abrir) ==="
    echo "(rodar manualmente: '$ARN' manage --all — comparar visualmente a lista mostrada, não dá pra automatizar sem interação)"

    echo
    echo "=== rebuild --dry-run ==="
    "$ARN" rebuild --dry-run 2>&1
} > "$OUT"

echo "Salvo em $OUT"
