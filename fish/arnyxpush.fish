function arnyxpush
    set -l repo "$HOME/repos/Arnyx"

    git -C "$repo" add -A; or return 1

    if git -C "$repo" diff --cached --quiet
        set -l ahead (git -C "$repo" rev-list --count '@{u}..HEAD' 2>/dev/null)
        if test -n "$ahead"; and test "$ahead" -gt 0
            echo "Nada novo para commitar, mas há $ahead commit(s) local(is) sem push."
            git -C "$repo" push; or return 1
            echo ""
            echo "Arnyx atualizado com sucesso!"
            return 0
        end
        echo "Nenhuma alteração para enviar."
        return 0
    end

    echo "Alterações:"
    git -C "$repo" status -s
    echo ""

    set -l message
    read --prompt-str="Mensagem do commit: " message

    if test -z "$message"
        git -C "$repo" reset -q
        echo "Commit cancelado."
        return 1
    end

    git -C "$repo" commit -m "$message"; or return 1

    echo ""
    echo "Enviando Arnyx para o GitHub..."
    git -C "$repo" push; or return 1

    echo ""
    echo "Arnyx atualizado com sucesso!"
end
