# Pluggable completion for yarn (subcommands + package.json scripts).

if [ -r "${BASH_SOURCE[0]%/*}/_pkg_scripts.sh" ]; then
    . "${BASH_SOURCE[0]%/*}/_pkg_scripts.sh"
fi

_bsh_comp_yarn() {
    local cur="${COMP_WORDS[COMP_CWORD]}"
    local sub="${COMP_WORDS[1]:-}"
    COMPREPLY=()

    if [ "$COMP_CWORD" -eq 1 ]; then
        local cmds="add audit autoclean bin cache check config create dlx exec global help info init install licenses link list login logout outdated owner pack policies publish remove run start tag team test unlink upgrade version versions why workspace workspaces"
        COMPREPLY=( $(compgen -W "$cmds" -- "$cur") )
        _bsh_pkg_json_scripts
        local s
        for s in "${_BSH_PKG_SCRIPTS[@]}"; do
            case "$s" in
                "$cur"*) COMPREPLY+=("$s") ;;
            esac
        done
        return 0
    fi

    case "$sub" in
        run)
            if [ "$COMP_CWORD" -eq 2 ]; then
                _bsh_pkg_json_scripts
                local s
                for s in "${_BSH_PKG_SCRIPTS[@]}"; do
                    case "$s" in
                        "$cur"*) COMPREPLY+=("$s") ;;
                    esac
                done
                return 0
            fi
            ;;
    esac
}

complete -o default -F _bsh_comp_yarn yarn
