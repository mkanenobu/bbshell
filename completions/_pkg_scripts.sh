# Shared helper for extracting "scripts" keys from the nearest package.json.
# Populates the global array `_BBSHELL_PKG_SCRIPTS`.

_bbshell_find_pkg_json() {
    local dir="$PWD"
    while [ -n "$dir" ]; do
        if [ -f "$dir/package.json" ]; then
            printf '%s\n' "$dir/package.json"
            return 0
        fi
        if [ "$dir" = "/" ]; then
            break
        fi
        dir="${dir%/*}"
        if [ -z "$dir" ]; then
            dir="/"
        fi
    done
    return 1
}

_bbshell_pkg_json_scripts() {
    _BBSHELL_PKG_SCRIPTS=()
    local pkg
    pkg="$(_bbshell_find_pkg_json)" || return 1

    local in_scripts=0
    local single_line=0
    local line trimmed rest key after_key
    while IFS= read -r line || [ -n "$line" ]; do
        # Strip leading spaces/tabs
        trimmed="${line#"${line%%[! 	]*}"}"
        if [ "$in_scripts" -eq 0 ]; then
            case "$trimmed" in
                \"scripts\"*:*\{*)
                    in_scripts=1
                    after_key="${trimmed#*\{}"
                    case "$after_key" in
                        *\}*)
                            single_line=1
                            break
                            ;;
                    esac
                    ;;
                \"scripts\"*:*)
                    in_scripts=2
                    ;;
            esac
            continue
        fi
        if [ "$in_scripts" -eq 2 ]; then
            case "$trimmed" in
                \{*)
                    in_scripts=1
                    case "${trimmed#\{}" in
                        *\}*)
                            single_line=1
                            break
                            ;;
                    esac
                    ;;
            esac
            continue
        fi
        case "$trimmed" in
            \}*)
                break
                ;;
            \"*)
                rest="${trimmed#\"}"
                key="${rest%%\"*}"
                after_key="${rest#*\"}"
                after_key="${after_key#"${after_key%%[! 	]*}"}"
                case "$after_key" in
                    :*)
                        if [ -n "$key" ]; then
                            _BBSHELL_PKG_SCRIPTS+=("$key")
                        fi
                        ;;
                esac
                ;;
        esac
    done < "$pkg"

    # Fallback for minified single-line package.json
    if [ "$single_line" -eq 1 ] && [ "${#_BBSHELL_PKG_SCRIPTS[@]}" -eq 0 ]; then
        local out=""
        if command -v node >/dev/null 2>&1; then
            out="$(node -e 'try{const p=require(process.argv[1]);console.log(Object.keys(p.scripts||{}).join("\n"))}catch{}' "$pkg" 2>/dev/null)"
        elif command -v python3 >/dev/null 2>&1; then
            out="$(python3 -c 'import json,sys;d=json.load(open(sys.argv[1]));print("\n".join(d.get("scripts",{}).keys()))' "$pkg" 2>/dev/null)"
        fi
        while IFS= read -r key; do
            if [ -n "$key" ]; then
                _BBSHELL_PKG_SCRIPTS+=("$key")
            fi
        done <<< "$out"
    fi
}
