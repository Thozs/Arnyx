#!/usr/bin/env bash
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
FAIL=0

check() {
    if eval "$2"; then echo "ok   $1"; else echo "FAIL $1"; FAIL=1; fi
}

"$ROOT/tools/build-arn.sh" --backend=gentoo >/dev/null && cp "$ROOT/bin/arn" "$TMP/arn-gentoo"
"$ROOT/tools/build-arn.sh" --backend=arch >/dev/null && cp "$ROOT/bin/arn" "$TMP/arn-arch"

mkdir -p "$TMP/bin"
fake() { printf '#!/usr/bin/env bash\n%s\n' "$2" > "$TMP/bin/$1"; chmod +x "$TMP/bin/$1"; }
fake sudo '"$@"'
fake emerge 'echo "emerge $*" >> "$CALLS"; exit "${EMERGE_RC:-0}"'
fake qlist 'exit 0'
fake pacman 'echo "pacman $*" >> "$CALLS"; [[ $1 == -S ]] && exit "${PACMAN_RC:-1}"; exit 1'
export PATH="$TMP/bin:$PATH"

setup() {
    S="$TMP/$1"; mkdir -p "$S"/{config/arnyx,state,cache,db,repos/gentoo/licenses,etc}
    export XDG_CONFIG_HOME="$S/config" XDG_STATE_HOME="$S/state" XDG_CACHE_HOME="$S/cache"
    export ARN_PORTAGE_DB="$S/db" ARN_PORTAGE_REPOS="$S/repos" ARN_PORTAGE_ETC="$S/etc" ARN_PORTAGE_WORLD="$S/world"
    export CALLS="$S/calls"; : > "$CALLS"
    CONF="$S/config/arnyx/packages.conf"
}
ebuild_in() { mkdir -p "$S/repos/gentoo/$1"; : > "$S/repos/gentoo/$1/${1#*/}-1.0.ebuild"; }

setup migrate
ebuild_in app-editors/vim; ebuild_in dev-a/dup; ebuild_in dev-b/dup
printf '[portage]\nvim\ndup\nnada\n' > "$CONF"; cp "$CONF" "$S/orig"
"$TMP/arn-gentoo" list >"$S/out1" 2>&1
"$TMP/arn-gentoo" list >"$S/out2" 2>&1
check "list não reescreve o .conf" 'cmp -s "$CONF" "$S/orig"'
check "aviso de leitura aparece uma vez" 'grep -q "comp migrate" "$S/out1" && ! grep -q "comp migrate" "$S/out2"'
echo s | "$TMP/arn-gentoo" comp migrate >"$S/out3" 2>&1
check "nome único ganha categoria" 'grep -qx app-editors/vim "$CONF" && ! grep -qx vim "$CONF"'
check "ambíguo sem terminal fica intacto" 'grep -qx dup "$CONF"'
check "não resolvido é registrado" 'grep -qx nada "$S/state/arnyx/migrate-skip"'
check "backup criado" 'cmp -s "$CONF.antes-categoria" "$S/orig"'

setup decline
ebuild_in app-editors/vim
printf '[portage]\nvim\n' > "$CONF"; cp "$CONF" "$S/orig"
echo n | "$TMP/arn-gentoo" sync >"$S/out1" 2>&1
"$TMP/arn-gentoo" sync </dev/null >"$S/out2" 2>&1
check "recusar não altera nem pergunta de novo" 'cmp -s "$CONF" "$S/orig" && ! grep -q "sem categoria" "$S/out2"'

setup comp
printf '[portage]\n' > "$CONF"
mkdir -p "$S/etc/package.use"; echo 'app-a/x foo' > "$S/etc/package.use/x"
cat > "$S/etc/make.conf" <<'MK'
# USE="comentado"
COMMON_FLAGS="-O2 -pipe"
USE="a b
  c" # fim
USE="${USE} -* \
d"
X=$(touch "$ARN_PORTAGE_ETC/executado")
MK
( set -- help; source "$TMP/arn-gentoo" >/dev/null; [[ "$(_make_var USE)" == "a b c -* d" ]] ); check "make.conf lido com multilinha, referência e glob" "(( $? == 0 ))"
check "make.conf não é executado" '[[ ! -e "$S/etc/executado" ]]'
printf '[make.conf]\nUSE="planejado"\n\n[use]\napp-b/y bar\n' > "$S/config/arnyx/comp.conf"
( set -- help; source "$TMP/arn-gentoo" >/dev/null; _comp_save 1 ) >/dev/null
F="$S/config/arnyx/comp.conf"
check "merge preserva make.conf planejado" 'grep -qx "USE=\"planejado\"" "$F"'
check "merge completa o que faltava e une seções" 'grep -q "^COMMON_FLAGS=" "$F" && grep -qx "app-a/x foo" "$F" && grep -qx "app-b/y bar" "$F"'

setup licenses
printf '[portage]\n' > "$CONF"; : > "$S/etc/make.conf"
echo "TEXTO-DA-LICENCA" > "$S/repos/gentoo/licenses/EULA"
printf '[licenses]\napp-a/ok EULA\napp-a/semtexto SUMIDA\napp-a/grupo @BINARY\n' > "$S/config/arnyx/comp.conf"
printf 'n\n' | "$TMP/arn-gentoo" comp apply >"$S/out1" 2>&1
check "licença recusada não é gravada" '[[ ! -e "$S/etc/package.license/zz-arnyx" ]]'
printf 'a\ns\n' | "$TMP/arn-gentoo" comp apply >"$S/out2" 2>&1
F="$S/etc/package.license/zz-arnyx"
check "texto da licença é mostrado" 'grep -q TEXTO-DA-LICENCA "$S/out2"'
check "só a licença lida e aceita é gravada" '[[ "$(cat "$F")" == "app-a/ok EULA" ]]'

setup cancel
ebuild_in app-a/um; ebuild_in app-a/dois
printf '[portage]\napp-a/um\napp-a/dois\n' > "$CONF"; : > "$S/etc/make.conf"
EMERGE_RC=130 "$TMP/arn-gentoo" sync >"$S/out" 2>&1
check "cancelar no Gentoo não tenta um por um" '[[ "$(wc -l < "$CALLS")" == 1 ]]'
check "cancelar no sync mantém o .conf" '[[ "$(grep -c app-a "$CONF")" == 2 ]]'

setup arch
printf '[pacman]\num\ndois\n\n[yay]\n' > "$CONF"
echo n | "$TMP/arn-arch" sync >"$S/out" 2>&1
check "cancelar no Arch pergunta só uma vez" '[[ "$(grep -c "^pacman -S " "$CALLS")" == 1 ]]'

setup resolve
fake arn-query '[[ "$1 $2" == "gentoo resolve" ]] && { echo "arn-query $*" >> "$CALLS"; shift 2; for n; do printf "%s\tnone\n" "$n"; done; }'
printf '[portage]\n' > "$CONF"
"$TMP/arn-gentoo" install app-a/um app-a/dois >"$S/out" 2>&1
check "install usa resolve em lote" 'grep -qx "arn-query gentoo resolve app-a/um app-a/dois" "$CALLS"'
fake arn-query 'exit 1'
ebuild_in app-a/um
"$TMP/arn-gentoo" install app-a/um >"$S/out" 2>&1
check "helper com falha cai no caminho Bash" 'grep -q "encontrado no repo" "$S/out"'
rm "$TMP/bin/arn-query"

setup world
echo 'app-a/x:0' > "$S/world"
fake qlist 'echo app-a/x-1.0'
( set -- help; source "$TMP/arn-gentoo" >/dev/null; backend_populate_installed; [[ -n "${EXPLICIT_SET[app-a/x]:-}" && "$(pkg_install_reason app-a/x)" == Explicitly* ]] ); check "world com slot conta como explícito" "(( $? == 0 ))"

fake qsearch 'printf "app-a/x: um\napp-a/x: dois\n"'
( set -- help; source "$TMP/arn-gentoo" >/dev/null; [[ "$(portage_search x | wc -l)" == 1 ]] ); check "busca sem átomo duplicado" "(( $? == 0 ))"

exit "$FAIL"
