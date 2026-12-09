#!/usr/bin/env bash
set -euo pipefail
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
command -v go >/dev/null 2>&1 || { echo "Erro: go não encontrado (pacman -S go)." >&2; exit 1; }
mkdir -p "$REPO_ROOT/bin"
(cd "$REPO_ROOT/go" && go build -trimpath -ldflags="-s -w" -o "$REPO_ROOT/bin/arn-query" .)
echo "✓ bin/arn-query gerado"
