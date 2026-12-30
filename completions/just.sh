# Pluggable completion for just (justfile recipes).

_bbshell_comp_just() {
    local cur="${COMP_WORDS[COMP_CWORD]}"
    local prev=""
    if [ "$COMP_CWORD" -gt 0 ]; then
        prev="${COMP_WORDS[COMP_CWORD - 1]}"
    fi

    case "$prev" in
        -f|--justfile)
            COMPREPLY=( $(compgen -f -- "$cur") )
            return 0
            ;;
        -d|--working-directory)
            COMPREPLY=( $(compgen -d -- "$cur") )
            return 0
            ;;
    esac

    case "$cur" in
        -*)
            COMPREPLY=( $(compgen -W "--choose --dry-run --evaluate --justfile --list --quiet --show --summary --unstable --verbose --version --working-directory -d -f -l -n -q -s -v" -- "$cur") )
            return 0
            ;;
    esac

    local jf=""
    local cand
    for cand in justfile Justfile .justfile; do
        if [ -f "$cand" ]; then
            jf="$cand"
            break
        fi
    done

    COMPREPLY=()
    [ -n "$jf" ] || return 0

    local line lhs name
    while IFS= read -r line || [ -n "$line" ]; do
        case "$line" in
            ""|\#*|' '*|'	'*|\[*|alias\ *|export\ *|import\ *|mod\ *|set\ *)
                continue
                ;;
        esac
        case "$line" in
            *:*) ;;
            *) continue ;;
        esac
        lhs="${line%%:*}"
        # Skip `var := val`
        case "${line#*:}" in
            =*) continue ;;
        esac
        # Strip leading `@` and take recipe name before first space/param
        name="${lhs#@}"
        name="${name%% *}"
        name="${name%%	*}"
        case "$name" in
            ""|_*|*=*) continue ;;
            "$cur"*) COMPREPLY+=("$name") ;;
        esac
    done < "$jf"
}

complete -o default -F _bbshell_comp_just just
