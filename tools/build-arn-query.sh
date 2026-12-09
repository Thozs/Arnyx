#!/usr/bin/env bash
# build-arn-query.sh — compila o acelerador opcional em Go (go/) pra bin/arn-query.
# Instalar: sudo install -Dm755 bin/arn-query /usr/local/bin/arn-query
# Sem ele o arn funciona igual, só mais devagar nas consultas.
set -euo pipefail
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
command -v go >/dev/null 2>&1 || { echo "Erro: go não encontrado (pacman -S go)." >&2; exit 1; }
mkdir -p "$REPO_ROOT/bin"
(cd "$REPO_ROOT/go" && go build -trimpath -ldflags="-s -w" -o "$REPO_ROOT/bin/arn-query" .)
echo "✓ bin/arn-query gerado"
