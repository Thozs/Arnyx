#!/usr/bin/env bash
# Busca via qsearch (portage-utils): rápido, 1 linha por pacote e
# enxerga mascarados; emerge -s é multi-linha e esconde alguns.

_portage_strip_color() { sed 's/\x1b\[[0-9;]*m//g'; }

portage_available() {
    local pkg="$1"
    command -v qsearch >/dev/null 2>&1 || { warn "qsearch não encontrado (pacote app-portage/portage-utils)."; return 1; }
    qsearch "$pkg" 2>/dev/null | _portage_strip_color | awk -F': ' -v p="$pkg" '
        NF>=2 { n=$1; sub(/.*\//, "", n); if (n == p) { found=1; exit } }
        END { exit !found }
    '
}

portage_search() {
    local term="$1"
    command -v qsearch >/dev/null 2>&1 || return 0
    qsearch "$term" 2>/dev/null | _portage_strip_color | awk -F': ' -v mgr="pacman" '
        NF>=2 {
            n=$1; sub(/.*\//, "", n)
            desc=$0; sub(/^[^:]*: /, "", desc)
            printf "%s\t%s\t%s\n", mgr, n, desc
        }
    '
}

portage_install() {
    local pkg="$1"
    local log; log="$(mktemp)"

    sudo emerge --ask=n --update --newuse "$pkg" 2>&1 | tee "$log"
    local status="${PIPESTATUS[0]}"

    local masked=0
    if (( status != 0 )) && grep -q "have been masked" "$log"; then
        masked=1
    fi
    rm -f "$log"

    (( masked )) && return 2
    (( status == 130 )) && return 3
    return "$status"
}

portage_install_batch() {
    local pkgs=("$@")
    (( ${#pkgs[@]} )) || return 0
    sudo emerge --ask=n --update --newuse "${pkgs[@]}"
}

portage_upgrade() {
    sudo emerge --sync || return
    sudo emerge --ask=n --verbose --update --deep --newuse @world
}
