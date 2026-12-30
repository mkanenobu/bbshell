# Pluggable completion for GNU/BSD make (Makefile targets + options).

_bbshell_make_extract_targets() {
    local mf="$1"
    local cur="$2"
    local depth="$3"
    [ -r "$mf" ] || return 0

    local mf_dir="${mf%/*}"
    if [ "$mf_dir" = "$mf" ]; then
        mf_dir="."
    fi

    local line lhs rhs t inc_rest inc_f
    while IFS= read -r line || [ -n "$line" ]; do
        case "$line" in
            ""|\#*|'	'*|' '*)
                continue
                ;;
            include\ *|-include\ *|sinclude\ *)
                if [ "$depth" -lt 2 ]; then
                    inc_rest="${line#* }"
                    for inc_f in $inc_rest; do
                        case "$inc_f" in
                            /*) _bbshell_make_extract_targets "$inc_f" "$cur" $((depth + 1)) ;;
                            *)  _bbshell_make_extract_targets "$mf_dir/$inc_f" "$cur" $((depth + 1)) ;;
                        esac
                    done
                fi
                continue
                ;;
        esac
        case "$line" in
            *:*) ;;
            *) continue ;;
        esac
        lhs="${line%%:*}"
        rhs="${line#*:}"
        # Skip variable assignments (`:=`, `::=`, `!=`, `?=`, `+=`, `=`) and pattern/dynamic rules
        case "$rhs" in
            =*|:=*) continue ;;
        esac
        case "$lhs" in
            *=*|*\$*|*%*|*\(*|*\)*|*\'*|*\"*) continue ;;
        esac
        for t in $lhs; do
            case "$t" in
                .*)
                    # Only include dot targets if explicitly requested
                    case "$cur" in
                        .*) ;;
                        *) continue ;;
                    esac
                    ;;
            esac
            case "$t" in
                "$cur"*)
                    COMPREPLY+=("$t")
                    ;;
            esac
        done
    done < "$mf"
}

_bbshell_comp_make() {
    local cur="${COMP_WORDS[COMP_CWORD]}"
    local prev=""
    if [ "$COMP_CWORD" -gt 0 ]; then
        prev="${COMP_WORDS[COMP_CWORD - 1]}"
    fi

    case "$prev" in
        -f|--file|--makefile)
            COMPREPLY=( $(compgen -f -- "$cur") )
            return 0
            ;;
        -C|--directory)
            COMPREPLY=( $(compgen -d -- "$cur") )
            return 0
            ;;
    esac

    case "$cur" in
        -*)
            local opts="-B -C -f -i -j -k -n -p -q -s -S -t -v -w --always-make --directory= --dry-run --file= --help --jobs= --keep-going --silent --version"
            COMPREPLY=( $(compgen -W "$opts" -- "$cur") )
            return 0
            ;;
    esac

    # Inspect earlier words for -C DIR and -f FILE
    local make_dir="."
    local make_file=""
    local idx=1
    local w
    while [ "$idx" -lt "$COMP_CWORD" ]; do
        w="${COMP_WORDS[idx]}"
        case "$w" in
            -C|--directory)
                idx=$((idx + 1))
                if [ "$idx" -lt "$COMP_CWORD" ]; then
                    make_dir="${COMP_WORDS[idx]}"
                fi
                ;;
            --directory=*)
                make_dir="${w#--directory=}"
                ;;
            -f|--file|--makefile)
                idx=$((idx + 1))
                if [ "$idx" -lt "$COMP_CWORD" ]; then
                    make_file="${COMP_WORDS[idx]}"
                fi
                ;;
            --file=*)
                make_file="${w#--file=}"
                ;;
            --makefile=*)
                make_file="${w#--makefile=}"
                ;;
        esac
        idx=$((idx + 1))
    done

    local target_file=""
    if [ -n "$make_file" ]; then
        case "$make_file" in
            /*) target_file="$make_file" ;;
            *)  target_file="$make_dir/$make_file" ;;
        esac
    else
        for cand in GNUmakefile makefile Makefile; do
            if [ -f "$make_dir/$cand" ]; then
                target_file="$make_dir/$cand"
                break
            fi
        done
    fi

    COMPREPLY=()
    if [ -n "$target_file" ]; then
        _bbshell_make_extract_targets "$target_file" "$cur" 0
    fi
}

complete -o default -F _bbshell_comp_make make gmake
