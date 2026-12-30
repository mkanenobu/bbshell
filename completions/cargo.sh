# Pluggable completion for cargo (subcommands + Cargo.toml bins/examples).

_bbshell_comp_cargo() {
    local cur="${COMP_WORDS[COMP_CWORD]}"
    local prev=""
    if [ "$COMP_CWORD" -gt 0 ]; then
        prev="${COMP_WORDS[COMP_CWORD - 1]}"
    fi
    COMPREPLY=()

    if [ "$COMP_CWORD" -eq 1 ]; then
        local cmds="add bench build check clean clippy doc fetch fix fmt help init install locate-project login logout metadata new owner package publish remove report run rustc rustdoc search test tree uninstall update vendor verify-project version yank"
        COMPREPLY=( $(compgen -W "$cmds" -- "$cur") )
        return 0
    fi

    case "$prev" in
        --bin)
            if [ -d "src/bin" ]; then
                local f base
                for f in src/bin/*.rs; do
                    [ -f "$f" ] || continue
                    base="${f##*/}"
                    base="${base%.rs}"
                    case "$base" in
                        "$cur"*) COMPREPLY+=("$base") ;;
                    esac
                done
            fi
            return 0
            ;;
        --example)
            if [ -d "examples" ]; then
                local f base
                for f in examples/*.rs; do
                    [ -f "$f" ] || continue
                    base="${f##*/}"
                    base="${base%.rs}"
                    case "$base" in
                        "$cur"*) COMPREPLY+=("$base") ;;
                    esac
                done
            fi
            return 0
            ;;
    esac
}

complete -o default -F _bbshell_comp_cargo cargo
