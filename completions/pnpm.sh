# Pluggable completion for pnpm (subcommands + package.json scripts).

if [ -r "${BASH_SOURCE[0]%/*}/_pkg_scripts.sh" ]; then
    . "${BASH_SOURCE[0]%/*}/_pkg_scripts.sh"
fi

_bbshell_comp_pnpm() {
    local cur="${COMP_WORDS[COMP_CWORD]}"
    local sub="${COMP_WORDS[1]:-}"
    COMPREPLY=()

    if [ "$COMP_CWORD" -eq 1 ]; then
        local cmds="add audit config create dlx env exec fetch import init install licenses link list outdated pack patch prune publish rebuild remove run server setup start store test unlink update why"
        COMPREPLY=( $(compgen -W "$cmds" -- "$cur") )
        _bbshell_pkg_json_scripts
        local s
        for s in "${_BBSHELL_PKG_SCRIPTS[@]}"; do
            case "$s" in
                "$cur"*) COMPREPLY+=("$s") ;;
            esac
        done
        return 0
    fi

    case "$sub" in
        run|run-script)
            if [ "$COMP_CWORD" -eq 2 ]; then
                _bbshell_pkg_json_scripts
                local s
                for s in "${_BBSHELL_PKG_SCRIPTS[@]}"; do
                    case "$s" in
                        "$cur"*) COMPREPLY+=("$s") ;;
                    esac
                done
                return 0
            fi
            ;;
    esac
}

complete -o default -F _bbshell_comp_pnpm pnpm
