#!/bin/bash
set -euo pipefail
export LC_ALL=C

BASE=https://download.switchroot.org
HEKATE_API=https://api.github.com/repos/CTCaer/hekate/releases/latest
MIB=1048576
GIB=1073741824
SECTOR=512
FAT_START=2048
MIN_FAT_MIB=256
MIN_LINUX_MIB=4096
MAX_MBR_SECTORS=4294967295
CHECKPOINT=checkpoint.json
project_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
catalog=$project_dir/installer-messages.tsv
if [[ ! -r $catalog ]]; then
    printf '%s\n' 'Missing installer-messages.tsv. Keep it alongside the installer.' >&2
    exit 1
fi

lang=es

msg() {
    local key=$1 column template
    shift
    case $lang in
        es) column=2 ;;
        en) column=3 ;;
        ru) column=4 ;;
    esac
    template=$(awk -F '\t' -v key="$key" -v column="$column" '
        $1 == key { print $column; found=1; exit }
        END { if (!found) exit 1 }
    ' "$catalog") || return 1
    # The catalog provides the printf format, and values are passed as data.
    # shellcheck disable=SC2059
    printf -- "$template" "$@"
}

say() {
    msg "$@"
    printf '\n'
}

die() {
    say error "$(msg "$@")" >&2
    exit 1
}

cancel() {
    say cancelled
    exit 0
}

confirm_yes_no() {
    local question=$1 default=$2 answer
    shift 2
    say "$question" "$@"
    while :; do
        printf ' 1. %s | 2. %s\n' "$(msg yes)" "$(msg no)"
        printf '%s ' "$(msg yes_no_prompt "$default")"
        read -r answer || return 1
        case ${answer:-$default} in
            1) return 0 ;;
            2) return 1 ;;
            *) say invalid_choice ;;
        esac
    done
}

usage() {
    say usage './flash-sd-on-macos.sh'
    printf '\n  %-15s %s\n' '--lang es|en|ru' "$(msg help_lang)"
    printf '  %-15s %s\n' '--list' "$(msg help_list)" \
        '--autoboot' "$(msg help_autoboot)" '--fat-mib MiB' "$(msg help_fat)" \
        '--linux-mib MiB' "$(msg help_linux)" '-h, --help' "$(msg help_help)"
    printf '\n'
    say compact_recommendation
    say erase_warning
}

plist_json() {
    /usr/sbin/diskutil "$@" | /usr/bin/plutil -convert json -o - -
}

eligible_cards() {
    local listing rows entry id details partitions part part_info allowed
    listing=$(plist_json list -plist physical) || return 1
    rows=$("$jq" -c '
        .AllDisksAndPartitions[]
        | select(.DeviceIdentifier | test("^disk[0-9]+$"))
        | select(all((., .Partitions[]?); (.Content // "" | test("apfs|corestorage|raid|apple_hfs"; "i") | not)))
    ' <<< "$listing") || return 1
    while IFS= read -r entry; do
        [[ -n $entry ]] || continue
        id=$("$jq" -r '.DeviceIdentifier' <<< "$entry") || return 1
        details=$(plist_json info -plist "$id") || continue
        # jq expands its own variables.
        # shellcheck disable=SC2016
        if ! "$jq" -e --arg id "$id" --argjson min "$((8 * GIB))" '
            .DeviceIdentifier == $id
            and .WholeDisk == true and .RemovableMedia == true and .Writable == true
            and .VirtualOrPhysical == "Physical" and .DeviceBlockSize == 512
            and .OSInternalMedia != true and .SystemImage != true and .MountPoint != "/"
            and (.TotalSize | type == "number" and . >= $min and . % 512 == 0)
            and (
                (.BusProtocol // "" | test("^\\s*(secure digital|sd|sdxc|sdhc)\\s*$"; "i"))
                or (.Internal == false and (.BusProtocol // "" | test("^\\s*usb\\s*$"; "i")))
            )
        ' <<< "$details" >/dev/null; then
            continue
        fi

        partitions=$("$jq" -r '.Partitions[]?.DeviceIdentifier' <<< "$entry") || return 1
        allowed=1
        while IFS= read -r part; do
            [[ -n $part ]] || continue
            # shellcheck disable=SC2016
            if ! [[ $part =~ ^${id}s[0-9]+$ ]] ||
               ! part_info=$(plist_json info -plist "$part") ||
               ! "$jq" -e --arg part "$part" '
                    .DeviceIdentifier == $part and .MountPoint != "/"
               ' <<< "$part_info" >/dev/null; then
                allowed=0
                break
            fi
        done <<< "$partitions"
        if (( allowed )); then
            # shellcheck disable=SC2016
            "$jq" -cS --argjson entry "$entry" '{
                DeviceIdentifier, TotalSize, MediaName, BusProtocol, DeviceBlockSize,
                IORegistryEntryName, DeviceTreePath, MediaUUID, DiskUUID, Internal,
                partitions: [ $entry.Partitions[]? | {DeviceIdentifier, Content, DiskUUID, Size} ]
            }' <<< "$details" || return 1
        fi
    done <<< "$rows"
    return 0
}

card_label() {
    local id size name bus
    IFS=$'\t' read -r id size name bus < <("$jq" -r '
        [.DeviceIdentifier, .TotalSize, (.MediaName | if . == null or . == "" then "SD" else . end),
         (.BusProtocol | gsub("^\\s+|\\s+$"; ""))] | @tsv
    ' <<< "$1")
    size=$(awk -v size="$size" 'BEGIN { printf "%.2f", size / 1000000000 }')
    printf '%s · %s · %s GB · %s\n' "$id" "$name" "$size" "$bus"
}

choose() {
    local i answer
    for ((i = 1; i <= $#; i++)); do
        printf ' %d. %s\n' "$i" "${!i}"
    done
    while :; do
        msg choose
        read -r answer || cancel
        [[ -n $answer ]] || cancel
        for ((i = 1; i <= $#; i++)); do
            if [[ $answer == "$i" ]]; then
                choice=$((i - 1))
                return
            fi
        done
        say invalid_choice
    done
}

show_banner() {
    printf '\n%s\n' '========================================'
    say title
    printf '%s\n' '========================================'
}

select_language() {
    local codes=(es en ru)
    printf '\n%s\n' 'Idioma / Language / Язык'
    choose 'Español' 'English' 'Русский'
    lang=${codes[choice]}
}

read_language_option() {
    local value
    while (( $# )); do
        case $1 in
            --lang|--lang=*)
                if [[ $1 == --lang ]]; then
                    value=${2-}
                    (( $# > 1 )) && shift
                else
                    value=${1#--lang=}
                fi
                case $value in
                    es|en|ru) lang=$value ;;
                    *) die invalid_lang ;;
                esac
                language_requested=1
                ;;
            --fat-mib|--linux-mib) (( $# > 1 )) && shift ;;
        esac
        shift
    done
}

read_partition_size() {
    local name=$1 minimum=$2 maximum=$3 suggested=$4 answer
    while :; do
        msg size_prompt "$name" "$minimum" "$maximum" "$suggested"
        read -r answer || cancel
        answer=${answer:-$suggested}
        if [[ $answer =~ ^[0-9]{1,7}$ ]]; then
            partition_size=$((10#$answer))
            if (( partition_size >= minimum && partition_size <= maximum )); then
                return
            fi
        fi
        say size_range "$minimum" "$maximum"
    done
}

show_layout() {
    local fat=${1:-$fat_mib} linux=${2:-$linux_mib} unused
    local linux_min=${layout_linux_min:-$MIN_LINUX_MIB} fat_mb linux_mb
    unused=$((usable_mib - fat - linux))
    fat_mb=$(awk -v size="$MIN_FAT_MIB" 'BEGIN { printf "%.2f", size * 1.048576 }')
    linux_mb=$(awk -v size="$linux_min" 'BEGIN { printf "%.2f", size * 1.048576 }')
    say layout_minimums "$MIN_FAT_MIB" "$fat_mb" "$linux_min" "$linux_mb"
    say layout_units
    awk -v fat="$fat" -v linux="$linux" -v unused="$unused" \
        -v free_label="$(msg unallocated "$unused")" '
        BEGIN {
            total = fat + linux + unused
            # Keep small partitions visible; numeric percentages retain their precision.
            fat_end = int(fat * 40 / total + 0.5)
            if (fat_end < 1) fat_end = 1
            if (fat_end > 39 - (unused > 0)) fat_end = 39 - (unused > 0)
            linux_end = int((fat + linux) * 40 / total + 0.5)
            if (linux_end > 40 - (unused > 0)) linux_end = 40 - (unused > 0)
            if (linux_end < fat_end + 1) linux_end = fat_end + 1
            printf "["
            for (i = 0; i < 40; i++) printf "%s", (i < fat_end ? "F" : (i < linux_end ? "E" : "."))
            printf "]\n"
            printf "  F FAT32: %.2f MB (%d MiB) | %.2f%%\n", fat * 1.048576, fat, fat * 100 / total
            printf "  E EXT4: %.2f MB (%d MiB) | %.2f%%\n", linux * 1.048576, linux, linux * 100 / total
            if (unused > 0) printf "  . %s | %.2f MB | %.2f%%\n", free_label, unused * 1.048576, unused * 100 / total
        }
    '
}

select_layout() {
    local partition_size suggested_fat linux_min=${layout_linux_min:-$MIN_LINUX_MIB}
    (( usable_mib >= MIN_FAT_MIB + linux_min )) || die image_linux_min "$linux_min"
    say compact_recommendation
    if [[ -z $fat_mib && -z $linux_mib ]]; then
        if (( total_size >= 14000000000 && total_size < 17000000000 )); then
            fat_mib=2048
            (( fat_mib <= usable_mib - linux_min )) || fat_mib=$((usable_mib - linux_min))
            linux_mib=$((usable_mib - fat_mib))
            say layout_16 "$fat_mib"
        else
            say layout_available "$usable_mib"
            say layout_preview
            suggested_fat=1024
            (( suggested_fat <= usable_mib - linux_min )) || suggested_fat=$((usable_mib - linux_min))
            show_layout "$suggested_fat" "$((usable_mib - suggested_fat))"
            say layout_remainder "$linux_min"
            read_partition_size FAT32 "$MIN_FAT_MIB" "$((usable_mib - linux_min))" "$suggested_fat"
            fat_mib=$partition_size
            say layout_preview
            show_layout "$fat_mib" "$((usable_mib - fat_mib))"
            read_partition_size EXT4 "$linux_min" "$((usable_mib - fat_mib))" "$((usable_mib - fat_mib))"
            linux_mib=$partition_size
        fi
    elif [[ -z $fat_mib ]]; then
        fat_mib=$((usable_mib - linux_mib))
    elif [[ -z $linux_mib ]]; then
        linux_mib=$((usable_mib - fat_mib))
    fi
    (( linux_mib >= linux_min )) || die image_linux_min "$linux_min"
    (( fat_mib >= MIN_FAT_MIB && fat_mib + linux_mib <= usable_mib )) ||
        die partition_layout "$usable_mib"
    show_layout
}

brew_dependencies() {
    [[ -r $project_dir/homebrew-deps.sh ]] || die brew_helper_missing
    /bin/bash "$project_dir/homebrew-deps.sh" "$1" "$lang"
}

fetch() {
    /usr/bin/curl --fail --location --retry 3 --connect-timeout 20 \
        --proto '=https' --proto-redir '=https' "$@"
}

checksum() {
    /usr/bin/openssl dgst "-sha$1" -r | awk 'NR == 1 {print $1}'
}

require_space() {
    local directory=$1 required=$2 stage=$3 free_kib
    (( required > 0 )) || return 0
    free_kib=$(df -kP "$directory" | awk 'NR == 2 {print $4}') || die space_probe "$directory"
    [[ $free_kib =~ ^[0-9]+$ ]] || die space_probe "$directory"
    if (( free_kib * 1024 < required )); then
        die space_required "$(msg "$stage")" "$directory" "$(((required + MIB - 1) / MIB))" "$((free_kib / 1024))"
    fi
}

archive_expanded_size() {
    "$1" l -slt -ba "$2" | awk -F ' = ' '
        $1 == "Size" && $2 ~ /^[0-9]+$/ { bytes += $2 }
        END { if (bytes <= 0) exit 1; printf "%.0f\n", bytes }
    '
}

normalize_path() {
    local path=$1
    path=${path#"${path%%[![:space:]]*}"}
    path=${path%"${path##*[![:space:]]}"}
    # Try the literal path before decoding quotes or escapes from a Terminal drop.
    if [[ ! -e $path && ( $path == \'*\' || $path == \"*\" ) ]]; then
        path=${path:1:${#path}-2}
    fi
    if [[ $path == \~/* ]]; then
        path=$HOME/${path:2}
    fi
    if [[ ! -e $path && $path == *\\* ]]; then
        path=$(printf '%s\n' "$path" | sed -E 's/\\(.)/\1/g')
    fi
    printf '%s' "$path"
}

choose_local_archive() {
    local path index
    while :; do
        msg local_path
        IFS= read -r path || cancel
        path=$(normalize_path "$path")
        [[ -n $path ]] || return 1
        if [[ ! -f $path || ! -r $path ]]; then
            say local_unreadable
            continue
        fi
        for index in "${!releases[@]}"; do
            if [[ ${path##*/} == "${releases[index]}" ]]; then
                local_archive=$path
                choice=$index
                return 0
            fi
        done
        if [[ ${path##*/} == switchroot-lite-*.7z ]]; then
            local_archive=$path
            choice=${#releases[@]}
            return 0
        fi
        say local_not_listed "${path##*/}"
    done
}

choose_resume_directory() {
    local path directory details
    while :; do
        printf '%s ' "$(msg resume_path)"
        IFS= read -r path || cancel
        path=$(normalize_path "$path")
        [[ -n $path ]] || return 1
        if ! directory=$(cd -- "$path" 2>/dev/null && pwd -P) ||
           ! [[ -f $directory/$CHECKPOINT && -r $directory/$CHECKPOINT &&
                -f $directory/switchroot.img && -r $directory/switchroot.img ]]; then
            say checkpoint_invalid
            continue
        fi
        details=$("$jq" -ers '
            def nonnegative_integer: type == "number" and . >= 0 and . == floor;
            select(length == 1) | .[0] | select(type == "object" and (.version == 1 or .version == 2))
            | select(all(.total_size, .fat_mib, .linux_mib; nonnegative_integer))
            | select(.sha256 | type == "string" and test("^[0-9a-f]{64}$"))
            | select(.total_size >= 8589934592 and .total_size % 512 == 0
                     and .total_size / 512 <= 4294967295
                     and .fat_mib >= 256 and .linux_mib >= 4096
                     and 1 + .fat_mib + .linux_mib <= (.total_size / 1048576 | floor))
            | .image_size = (if .version == 1 then .total_size else .image_size end)
            | select(.image_size | nonnegative_integer)
            | select(.image_size <= .total_size)
            | select(.version == 1 or
                     (.image_size % 1048576 == 0
                      and .image_size >= (1 + .fat_mib + 4096) * 1048576
                      and .image_size <= (1 + .fat_mib + .linux_mib) * 1048576))
            | [.total_size, .fat_mib, .linux_mib, .sha256, .image_size] | @tsv
        ' "$directory/$CHECKPOINT" 2>/dev/null) || { say checkpoint_invalid; continue; }
        IFS=$'\t' read -r resume_total resume_fat resume_linux resume_sha resume_image_size <<< "$details"
        if [[ $(stat -f %z "$directory/switchroot.img" 2>/dev/null) != "$resume_image_size" ]]; then
            say checkpoint_invalid
            resume_total=
            continue
        fi
        resume_directory=$directory
        return 0
    done
}

save_checkpoint() {
    # shellcheck disable=SC2016
    "$jq" -n --argjson total_size "$total_size" --argjson fat_mib "$fat_mib" \
        --argjson linux_mib "$linux_mib" --argjson image_size "$image_size" --arg sha256 "$expected" \
        '{version: 2, total_size: $total_size, image_size: $image_size, fat_mib: $fat_mib, linux_mib: $linux_mib, sha256: $sha256}' \
        > "$work/$CHECKPOINT.tmp"
    mv -- "$work/$CHECKPOINT.tmp" "$work/$CHECKPOINT"
}

cleanup_work() {
    if [[ -f $work/$CHECKPOINT && $flash_complete == 0 ]]; then
        say work_saved "$work"
    else
        rm -rf -- "$work"
    fi
}

check_ext4() {
    local status=0
    "$e2fsck" -f -p "$1" || status=$?
    (( status <= 1 )) || die fsck_failed "$status"
}

recheck() {
    local current
    current=$(eligible_cards) || die recheck_failed
    [[ $'\n'$current$'\n' == *$'\n'"$original"$'\n'* ]] ||
        die card_changed
}

write_mbr() {
    # Cada entrada MBR ocupa 16 bytes. LBA y longitud se codifican en little endian.
    awk -v start="$FAT_START" -v fat="$1" -v linux="$2" '
        function le32(value,    i) {
            for (i = 0; i < 4; i++) {
                printf "%c", value % 256
                value = int(value / 256)
            }
        }
        function partition(type, offset, sectors) {
            printf "%c%c%c%c%c%c%c%c", 0, 254, 255, 255, type, 254, 255, 255
            le32(offset)
            le32(sectors)
        }
        BEGIN {
            for (i = 0; i < 446; i++) printf "%c", 0
            partition(12, start, fat)
            partition(131, start + fat, linux)
            for (i = 0; i < 32; i++) printf "%c", 0
            printf "%c%c", 85, 170
        }
    '
}

list_only=0
autoboot=0
fat_mib=
linux_mib=
language_requested=0
read_language_option "$@"
while (( $# )); do
    case $1 in
        -h|--help) usage; exit 0 ;;
        --list) list_only=1 ;;
        --autoboot) autoboot=1 ;;
        --lang) shift ;;
        --lang=*) ;;
        --fat-mib)
            [[ ${2-} =~ ^[0-9]{1,7}$ ]] || die size_argument --fat-mib
            fat_mib=$((10#$2))
            shift
            ;;
        --linux-mib)
            [[ ${2-} =~ ^[0-9]{1,7}$ ]] || die size_argument --linux-mib
            linux_mib=$((10#$2))
            shift
            ;;
        *) die unknown_option "$1" ;;
    esac
    shift
done
if [[ -n $fat_mib ]]; then
    (( fat_mib >= MIN_FAT_MIB )) || die size_min FAT32 "$MIN_FAT_MIB"
fi
if [[ -n $linux_mib ]]; then
    (( linux_mib >= MIN_LINUX_MIB )) || die size_min EXT4 "$MIN_LINUX_MIB"
fi
[[ $(uname -s) == Darwin ]] || die mac_only
jq=

scan_cards() {
    local card capacity=${1-}
    cards=$(eligible_cards) || die scan_failed
    card_data=()
    card_labels=()
    while IFS= read -r card; do
        [[ -n $card ]] || continue
        if [[ -n $capacity && $("$jq" -r '.TotalSize' <<< "$card") != "$capacity" ]]; then
            continue
        fi
        card_data+=("$card")
        card_labels+=("$(card_label "$card")")
    done <<< "$cards"
}

if (( list_only )); then
    jq=$(brew_dependencies jq-existing) || die install_jq
    scan_cards
    [[ -n $cards ]] || die no_cards
    printf '%s\n' "${card_labels[@]}"
    exit 0
fi

if (( ! language_requested )); then
    select_language
fi
while :; do
    show_banner
    choose "$(msg install)" "$(msg devices)" "$(msg change_language)" "$(msg resume)" "$(msg exit)"
    action=$choice
    resume_directory=
    resume_total=
    case $action in
        2) select_language; continue ;;
        4) exit 0 ;;
    esac
    if [[ -z $jq ]]; then
        jq=$(brew_dependencies jq) || exit 1
    fi
    if (( action == 3 )); then
        choose_resume_directory || continue
    fi

    while :; do
        scan_cards "$resume_total"
        printf '\n'
        say device_summary "${#card_data[@]}"
        device_options=()
        if (( ${#card_data[@]} == 0 )); then
            if [[ -n $resume_total ]]; then
                say resume_no_card
            else
                say no_cards
            fi
        elif (( action != 1 )); then
            device_options=("${card_labels[@]}")
        else
            printf '  %s\n' "${card_labels[@]}"
        fi
        rescan_index=${#device_options[@]}
        device_options+=("$(msg rescan)" "$(msg back)")
        choose "${device_options[@]}"
        if (( choice < rescan_index )); then
            break 2
        fi
        if (( choice > rescan_index )); then
            break
        fi
    done
done

original=${card_data[choice]}
disk=$("$jq" -r '.DeviceIdentifier' <<< "$original")
total_size=$("$jq" -r '.TotalSize' <<< "$original")
total_sectors=$((total_size / SECTOR))
(( total_sectors <= MAX_MBR_SECTORS )) || die mbr_size
usable_mib=$((total_size / MIB - FAT_START * SECTOR / MIB))

prepare_image() {
    printf '\n'
    local dependencies
    dependencies=$(brew_dependencies partition) || exit 1
    IFS=$'\t' read -r e2fsck resize2fs e2label sevenzip mformat mcopy <<< "$dependencies"

    distros=('Ubuntu 22.04 Jammy' 'Kubuntu 24.04 Noble' 'Ubuntu Unity 24.04 Noble' 'Ubuntu Lite local')
    folders=(ubuntu-jammy ubuntu-noble ubuntu-noble)
    prefixes=(theofficialgman-ubuntu-jammy theofficialgman-kubuntu-noble theofficialgman-ubuntu-unity-noble)
    say distribution
    choose "${distros[@]}"
    distro=${distros[choice]}
    releases=()
    release_hashes=()
    local_archive=
    local_lite=0
    if (( choice == 3 )); then
        local_lite=1
        say release
        choose_local_archive || cancel
        archive_name=${local_archive##*/}
        checksum_file=$local_archive.sha256
        if [[ -r $checksum_file ]]; then
            expected=$(awk 'NR == 1 {print $1}' "$checksum_file")
            [[ $expected =~ ^[[:xdigit:]]{64}$ ]] || die local_checksum_invalid
            expected=$(printf '%s' "$expected" | tr '[:upper:]' '[:lower:]')
        else
            expected=
        fi
        algorithm=256
    else
        release_url=$BASE/${folders[choice]}
        release_pattern="^${prefixes[choice]}-[A-Za-z0-9._-]+\.7z$"
        manifest=$(fetch -sS "$release_url/hashes.txt") || die manifest_failed
        while IFS=$' \t' read -r hash file; do
            file=${file#\*}
            if [[ $file =~ $release_pattern && $hash =~ ^([[:xdigit:]]{40}|[[:xdigit:]]{64})$ ]]; then
                releases+=("$file")
                release_hashes+=("$hash")
            fi
        done <<< "$(printf '%s\n' "$manifest" | tr -d '\r' | sort -rk2)"
        [[ -n ${releases[0]-} ]] || die no_checked_releases
        while :; do
            say release
            choose "${releases[@]}" "$(msg local_archive)"
            if (( choice < ${#releases[@]} )); then
                archive_name=${releases[choice]}
                expected=${release_hashes[choice]}
                break
            fi
            choose_local_archive || continue
            if (( choice < ${#releases[@]} )); then
                archive_name=${releases[choice]}
                expected=${release_hashes[choice]}
                break
            fi
            archive_name=${local_archive##*/}
            [[ $archive_name == switchroot-lite-*.7z ]] || { say local_lite_name; continue; }
            checksum_file=$local_archive.sha256
            if [[ -r $checksum_file ]]; then
                expected=$(awk 'NR == 1 {print $1}' "$checksum_file")
                [[ $expected =~ ^[[:xdigit:]]{64}$ ]] || die local_checksum_invalid
                expected=$(printf '%s' "$expected" | tr '[:upper:]' '[:lower:]')
            else
                expected=
            fi
            local_lite=1
            break
        done
        expected=$(printf '%s' "$expected" | tr '[:upper:]' '[:lower:]')
        algorithm=256
        if (( ${#expected} == 40 )); then algorithm=1; fi
    fi

    work_parent=${TMPDIR:-/tmp}
    if [[ -n $local_archive ]]; then
        work_parent=$(cd -- "$(dirname -- "$local_archive")" && pwd -P) || die temp_failed
    fi
    work=$(mktemp -d "$work_parent/switchroot.XXXXXXXX") || die temp_failed
    flash_complete=0
    trap cleanup_work EXIT

    archive=$work/$archive_name
    if [[ -n $local_archive ]]; then
        say using_local "$archive_name"
        say work_directory "$work"
        /bin/cp -c -- "$local_archive" "$archive" || die local_copy_failed
    else
        say downloading "$distro ($archive_name)"
        fetch --output "$archive" "$release_url/$archive_name"
    fi
    if [[ -n $expected ]]; then
        [[ $(checksum "$algorithm" < "$archive") == "$expected" ]] || die checksum_bad
        if (( algorithm == 1 )); then
            say checksum_ok SHA-1
        else
            say checksum_ok SHA-256
        fi
    else
        say checksum_skipped
    fi
    local expanded_size
    expanded_size=$(archive_expanded_size "$sevenzip" "$archive") || die archive_size_failed
    require_space "$work" "$expanded_size" space_extract
    "$sevenzip" x -y "-o$work/distro" "$archive"
    rm -- "$archive"

    install_paths=$work/install-paths
    find "$work/distro" -type d -path '*/switchroot/install' -print0 > "$install_paths"
    {
        IFS= read -r -d '' install || die install_dir_missing
        if IFS= read -r -d '' _; then
            die install_dir_multiple
        fi
    } < "$install_paths"
    root=${install%/switchroot/install}
    [[ -d $root/bootloader ]] || die missing_component bootloader

    linux=$work/linux.raw
    shopt -s nullglob
    chunks=("$install"/l4t.[0-9][0-9])
    (( ${#chunks[@]} )) || die no_chunks
    local merged_size=0 chunk_size
    i=0
    for chunk in "${chunks[@]}"; do
        printf -v expected_chunk 'l4t.%02d' "$i"
        [[ ${chunk##*/} == "$expected_chunk" && -s $chunk ]] || die bad_chunks
        chunk_size=$(stat -f %z "$chunk")
        merged_size=$((merged_size + chunk_size))
        i=$((i + 1))
    done
    say merging "${chunks[0]##*/}"
    mv -- "${chunks[0]}" "$linux"
    for chunk in "${chunks[@]:1}"; do
        chunk_size=$(stat -f %z "$chunk")
        require_space "$work" "$chunk_size" space_merge
        say merging "${chunk##*/}"
        cat "$chunk" >> "$linux"
        rm -- "$chunk"
    done
    magic=$(od -An -tx1 -j 1080 -N 2 "$linux" | tr -d '[:space:]')
    [[ $magic == 53ef ]] || die ext4_magic

    layout_linux_min=$(((merged_size + MIB - 1) / MIB))
    (( layout_linux_min >= MIN_LINUX_MIB )) || layout_linux_min=$MIN_LINUX_MIB
    say selected_image_size "$layout_linux_min" "$(awk -v size="$layout_linux_min" 'BEGIN { printf "%.2f", size * 1.048576 }')"
    select_layout
    local fat_sectors=$((fat_mib * MIB / SECTOR))
    local linux_sectors=$((linux_mib * MIB / SECTOR))

    stage=$work/fat-files
    mkdir "$stage"
    rm -rf -- "$install"
    mv -- "$root/bootloader" "$root/switchroot" "$stage/"
    rm -rf -- "$work/distro"

    if (( ! local_lite )); then
    say downloading Hekate
    release=$(fetch -sS "$HEKATE_API")
    asset=$("$jq" -ce '
        [.assets[] | select(.name | test("^hekate_ctcaer_.*\\.zip$"; "i"))]
        | select(length == 1) | .[0]
    ' <<< "$release") || die hekate_zip
    hekate_url=$("$jq" -r '.browser_download_url' <<< "$asset")
    [[ $hekate_url == https://github.com/CTCaer/hekate/releases/download/* ]] ||
        die hekate_url
    hekate_zip=$work/hekate.zip
    fetch --output "$hekate_zip" "$hekate_url"
    hekate_hash=$("$jq" -r '.digest // empty' <<< "$asset")
    if [[ -n $hekate_hash ]]; then
        [[ $hekate_hash == "sha256:$(checksum 256 < "$hekate_zip")" ]] || die hekate_hash
    fi
    "$sevenzip" x -y "-o$work/hekate" "$hekate_zip"
    rm -- "$hekate_zip"
    payloads=("$work"/hekate/hekate_ctcaer_*.bin)
    [[ -f ${payloads[0]-} && ${#payloads[@]} == 1 ]] || die hekate_payload
    cp -R "$work/hekate/bootloader/." "$stage/bootloader/"
    cp "${payloads[0]}" "$stage/"
    cp "${payloads[0]}" "$stage/payload.bin"
    rm -rf -- "$work/hekate"

    # Normaliza el INI, quita las opciones de dispositivo y guarda la entrada Linux para autoboot.
    linux_entry=$work/linux.ini
    entry_count=0
    for ini in "$stage"/bootloader/ini/*.ini; do
        sed -e $'1s/^\xef\xbb\xbf//' -e $'s/\r$//' "$ini" > "$work/normalized.ini"
        if ! awk '/^[[:space:]]*l4t[[:space:]]*=[[:space:]]*1[[:space:]]*$/ { found = 1 } END { exit !found }' "$work/normalized.ini"; then
            continue
        fi
        entry_count=$((entry_count + 1))
        sed -E '/^[[:space:]]*(emmc|rootdev)[[:space:]]*=/d' "$work/normalized.ini" > "$ini"
        awk '
            function emit() {
                if (linux && heading) {
                    printf "%s", section
                    entries++
                }
            }
            /^[[:space:]]*\[[^]]+\]/ { emit(); section = ""; linux = 0; heading = 1 }
            { section = section $0 "\n" }
            /^[[:space:]]*l4t[[:space:]]*=[[:space:]]*1[[:space:]]*$/ { linux = 1 }
            END { emit(); exit (entries != 1) }
        ' "$ini" > "$linux_entry" || die l4t_entry
    done
    (( entry_count == 1 )) || die l4t_config
    label=$(awk -F= '
        /^[[:space:]]*id[[:space:]]*=/ {
            sub(/^[[:space:]]*/, "", $2)
            sub(/[[:space:]]*$/, "", $2)
            if (NF == 2) print $2
        }
    ' "$linux_entry")
    [[ $label =~ ^[A-Za-z0-9_-]{1,16}$ ]] || die ext4_label
    {
        printf '[config]\nautoboot=%s\nautoboot_list=0\nbootwait=3\n' "$autoboot"
        if (( autoboot )); then
            printf '\n'
            cat "$linux_entry"
        fi
    } > "$stage/bootloader/hekate_ipl.ini"
    rm -- "$install_paths" "$linux_entry" "$work/normalized.ini"
    else
        rm -- "$install_paths"
        lite_ini=$(find "$stage/bootloader/ini" -maxdepth 1 -name 'L4T-*.ini' 2>/dev/null | head -1)
        if [[ -n $lite_ini && -s $lite_ini ]]; then
            label=$(awk -F= '
                /^[[:space:]]*id[[:space:]]*=/ {
                    sub(/^[[:space:]]*/, "", $2)
                    sub(/[[:space:]]*$/, "", $2)
                    if (NF == 2) print $2
                }
            ' "$lite_ini")
        fi
        [[ $label =~ ^[A-Za-z0-9_-]{1,16}$ ]] || label=SWR-NOB
    fi

    check_ext4 "$linux"
    "$e2label" "$linux" "$label"
    # Keep the initial filesystem small; Switchroot grows it to the MBR size on boot.
    local initial_mib=$(((merged_size + MIB - 1) / MIB))
    (( initial_mib >= MIN_LINUX_MIB )) || initial_mib=$MIN_LINUX_MIB
    (( initial_mib <= linux_mib )) || initial_mib=$linux_mib
    require_space "$work" "$((initial_mib * MIB - merged_size))" space_partitions
    if (( initial_mib * MIB != merged_size )); then
        "$resize2fs" "$linux" "$((initial_mib * 1024))K"
    fi
    /bin/dd if=/dev/null of="$linux" bs=1m seek="$initial_mib" count=0 2>/dev/null
    check_ext4 "$linux"

    fat=$work/fat.raw
    require_space "$work" "$((fat_mib * MIB))" space_partitions
    /bin/dd if=/dev/null of="$fat" bs=1m seek="$fat_mib" count=0 2>/dev/null
    "$mformat" -i "$fat" -F -T "$fat_sectors" -H "$FAT_START" -v HOS_DATA ::
    "$mcopy" -s -i "$fat" "$stage"/* ::/
    rm -rf -- "$stage"

    image=$work/switchroot.img
    require_space "$work" "$((fat_mib * MIB))" space_image
    write_mbr "$fat_sectors" "$linux_sectors" > "$image"
    # La imagen conserva los bloques vacíos como huecos hasta la escritura en la SD.
    fat_offset_mib=$((FAT_START * SECTOR / MIB))
    /bin/dd if="$fat" of="$image" bs=1m seek="$fat_offset_mib" conv=notrunc,sparse 2>/dev/null
    rm -- "$fat"
    require_space "$work" "$((initial_mib * MIB))" space_image
    /bin/dd if="$linux" of="$image" bs=1m seek="$((fat_offset_mib + fat_mib))" conv=notrunc,sparse 2>/dev/null
    rm -- "$linux"
    image_size=$(((fat_offset_mib + fat_mib + initial_mib) * MIB))
    /bin/dd if=/dev/null of="$image" bs=1m seek="$((image_size / MIB))" count=0 2>/dev/null
    say checkpoint_hashing
    expected=$(checksum 256 < "$image")
    save_checkpoint
}

trap 'exit 130' INT
trap 'exit 143' TERM
trap 'say error "$(msg operation_failed)" >&2' ERR

if [[ -n $resume_directory ]]; then
    fat_mib=$resume_fat
    linux_mib=$resume_linux
    image=$resume_directory/switchroot.img
    expected=$resume_sha
    if [[ $(stat -f %z "$image") != "$resume_image_size" ]] ||
       ! /bin/dd if="$image" bs="$SECTOR" count=1 2>/dev/null |
          cmp -s - <(write_mbr "$((fat_mib * MIB / SECTOR))" "$((linux_mib * MIB / SECTOR))"); then
        die checkpoint_invalid
    fi
    if confirm_yes_no verify_image_prompt 1; then
        say resume_checking "$resume_directory"
        [[ $(checksum 256 < "$image") == "$expected" ]] || die checkpoint_invalid
    fi
else
    prepare_image
fi

printf '\n'
say target "$(card_label "$original")"
image_size=$(stat -f %z "$image")
if (( image_size < total_size )); then
    layout_linux_min=$((image_size / MIB - FAT_START * SECTOR / MIB - fat_mib))
fi
show_layout
if (( image_size < total_size )); then
    say compact_image "$((image_size / MIB))" "$linux_mib"
fi
say erase_warning
[[ -r $project_dir/write-sd.sh ]] || die write_helper_missing
confirm_yes_no confirm_write 2 "$disk" || cancel

/usr/bin/sudo -v
recheck
/usr/sbin/diskutil unmountDisk "$disk"
recheck
raw=/dev/r$disk
[[ -c $raw ]] || die raw_missing
say writing "$disk"
/bin/bash "$project_dir/write-sd.sh" "$image" "$raw" "$total_size"
say syncing
/bin/sync
result=done_unverified
if confirm_yes_no verify_card_prompt 1; then
    say verifying
    if (( image_size == total_size )); then
        actual=$(/usr/bin/sudo /bin/dd "if=$raw" bs=1m | checksum 256) || die read_failed
    else
        actual=$(/usr/bin/sudo /bin/dd "if=$raw" bs=1m "count=$((image_size / MIB))" | checksum 256) || die read_failed
    fi
    [[ $actual == "$expected" ]] || die verify_failed
    result='done'
fi
/usr/sbin/diskutil eject "$disk"
flash_complete=1
say "$result"
