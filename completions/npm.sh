# Pluggable completion for npm (subcommands + package.json scripts).

if [ -r "${BASH_SOURCE[0]%/*}/_pkg_scripts.sh" ]; then
    . "${BASH_SOURCE[0]%/*}/_pkg_scripts.sh"
fi

_bbshell_comp_npm() {
    local cur="${COMP_WORDS[COMP_CWORD]}"
    local sub="${COMP_WORDS[1]:-}"
    COMPREPLY=()

    if [ "$COMP_CWORD" -eq 1 ]; then
        local cmds="access adduser audit bugs cache ci completion config dedupe deprecate diff dist-tag docs doctor edit exec explain explore find-dupes fund help init install link ls outdated owner pack ping pkg prefix profile prune publish query rebuild repo restart root run run-script sbom search set shrinkwrap star stars start stop team test token uninstall unpublish unstar update version view whoami"
        COMPREPLY=( $(compgen -W "$cmds" -- "$cur") )
        return 0
    fi

    case "$sub" in
        run|run-script|rum|urn)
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

complete -o default -F _bbshell_comp_npm npm
