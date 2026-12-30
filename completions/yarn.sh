# Pluggable completion for yarn (subcommands + package.json scripts).

if [ -r "${BASH_SOURCE[0]%/*}/_pkg_scripts.sh" ]; then
    . "${BASH_SOURCE[0]%/*}/_pkg_scripts.sh"
fi

_bbshell_comp_yarn() {
    local cur="${COMP_WORDS[COMP_CWORD]}"
    local sub="${COMP_WORDS[1]:-}"
    COMPREPLY=()

    if [ "$COMP_CWORD" -eq 1 ]; then
        local cmds="add audit autoclean bin cache check config create dlx exec global help info init install licenses link list login logout outdated owner pack policies publish remove run start tag team test unlink upgrade version versions why workspace workspaces"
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
        run)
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

complete -o default -F _bbshell_comp_yarn yarn
