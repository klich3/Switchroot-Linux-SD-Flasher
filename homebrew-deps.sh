#!/bin/bash
set -euo pipefail
export LC_ALL=C

mode=$1
case $2 in
    es) column=2 ;;
    en) column=3 ;;
    ru) column=4 ;;
    *) exit 2 ;;
esac
catalog=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/installer-messages.tsv

notice() {
    local key=$1 template
    shift
    template=$(awk -F '\t' -v key="$key" -v column="$column" '$1 == key { print $column; exit }' "$catalog")
    # The catalog provides the printf format, and values are passed as data.
    # shellcheck disable=SC2059
    printf -- "$template\n" "$@" >&2
}

find_brew() {
    local candidate
    if candidate=$(type -P brew); then
        printf '%s\n' "$candidate"
        return
    fi
    for candidate in /opt/homebrew/bin/brew /usr/local/bin/brew; do
        if [[ -x $candidate ]]; then
            printf '%s\n' "$candidate"
            return
        fi
    done
    return 1
}

bootstrap_brew() (
    local directory installer
    directory=$(mktemp -d "${TMPDIR:-/tmp}/switchroot-brew.XXXXXXXX") || return 1
    installer=$directory/install.sh
    trap '/bin/rm -f -- "$installer"; /bin/rmdir "$directory"' EXIT
    /usr/bin/curl --fail --silent --show-error --location --retry 3 --connect-timeout 20 \
        --proto '=https' --proto-redir '=https' --output "$installer" \
        https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh || return 1
    /bin/bash "$installer" >&2
)

resolve_tools() {
    local index formula prefix name directory path complete
    local names
    paths=()
    missing=()
    for ((index = 0; index < ${#formulas[@]}; index++)); do
        formula=${formulas[index]}
        prefix=$("$brew" --prefix "$formula" 2>/dev/null) || prefix=
        read -r -a names <<< "${formula_tools[index]}"
        complete=1
        for name in "${names[@]}"; do
            path=
            if [[ -n $prefix ]]; then
                for directory in "$prefix/bin" "$prefix/sbin"; do
                    if [[ -x $directory/$name && -f $directory/$name ]]; then
                        path=$directory/$name
                        break
                    fi
                done
            fi
            if [[ -n $path ]]; then
                paths+=("$path")
            else
                complete=0
            fi
        done
        if (( ! complete )); then
            missing+=("$formula")
        fi
    done
}

case $mode in
    jq|jq-existing)
        if jq_path=$(type -P jq); then
            printf '%s\n' "$jq_path"
            exit 0
        fi
        if [[ -x /usr/bin/jq ]]; then
            printf '%s\n' /usr/bin/jq
            exit 0
        fi
        formulas=(jq)
        formula_tools=(jq)
        ;;
    partition)
        formulas=(e2fsprogs sevenzip mtools)
        # The installers expect these executable paths in this order.
        formula_tools=('e2fsck resize2fs e2label' '7zz' 'mformat mcopy')
        ;;
    *) exit 2 ;;
esac

if ! brew=$(find_brew); then
    [[ $mode != jq-existing ]] || exit 1
    notice brew_bootstrap
    if ! bootstrap_brew || ! brew=$(find_brew); then
        notice brew_failed
        exit 1
    fi
fi

resolve_tools
if (( ${#missing[@]} )); then
    [[ $mode != jq-existing ]] || exit 1
    notice brew_installing "${missing[*]}"
    if ! "$brew" install "${missing[@]}" >&2; then
        notice brew_formula_failed "${missing[*]}"
        exit 1
    fi
    resolve_tools
    if (( ${#missing[@]} )); then
        notice brew_formula_failed "${missing[*]}"
        exit 1
    fi
fi

IFS=$'\t'
printf '%s\n' "${paths[*]}"
