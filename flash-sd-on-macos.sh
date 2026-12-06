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
BREW_DEPS='e2fsprogs sevenzip mtools jq'
catalog=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/installer-messages.tsv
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

usage() {
    say usage './flash-sd-on-macos.sh'
    printf '\n  %-15s %s\n' '--lang es|en|ru' "$(msg help_lang)"
    printf '  %-15s %s\n' '--list' "$(msg help_list)" \
        '--autoboot' "$(msg help_autoboot)" '--fat-mib MiB' "$(msg help_fat)" \
        '--linux-mib MiB' "$(msg help_linux)" '-h, --help' "$(msg help_help)"
    printf '\n'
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
    local unused_mib=$((usable_mib - fat_mib - linux_mib))
    printf 'FAT32: %s MiB | EXT4: %s MiB\n' "$fat_mib" "$linux_mib"
    if (( unused_mib > 0 )); then
        say unallocated "$unused_mib"
    fi
}

select_layout() {
    local partition_size
    if [[ -z $fat_mib && -z $linux_mib ]]; then
        if (( total_size >= 14000000000 && total_size < 17000000000 )); then
            fat_mib=2048
            linux_mib=$((usable_mib - fat_mib))
            say layout_16
        else
            say layout_available "$usable_mib"
            read_partition_size FAT32 "$MIN_FAT_MIB" "$((usable_mib - MIN_LINUX_MIB))" 1024
            fat_mib=$partition_size
            read_partition_size EXT4 "$MIN_LINUX_MIB" "$((usable_mib - fat_mib))" "$((usable_mib - fat_mib))"
            linux_mib=$partition_size
        fi
    elif [[ -z $fat_mib ]]; then
        fat_mib=$((usable_mib - linux_mib))
    elif [[ -z $linux_mib ]]; then
        linux_mib=$((usable_mib - fat_mib))
    fi
    (( fat_mib >= MIN_FAT_MIB && linux_mib >= MIN_LINUX_MIB && fat_mib + linux_mib <= usable_mib )) ||
        die partition_layout "$usable_mib"
    show_layout
}

brew_tool() {
    local prefix
    prefix=$(brew --prefix "$1") || return 1
    if [[ -x $prefix/bin/$2 ]]; then
        printf '%s\n' "$prefix/bin/$2"
    elif [[ -x $prefix/sbin/$2 ]]; then
        printf '%s\n' "$prefix/sbin/$2"
    else
        return 1
    fi
}

fetch() {
    /usr/bin/curl --fail --location --retry 3 --connect-timeout 20 \
        --proto '=https' --proto-redir '=https' "$@"
}

checksum() {
    /usr/bin/openssl dgst "-sha$1" -r | awk 'NR == 1 {print $1}'
}

choose_local_archive() {
    local path index
    while :; do
        msg local_path
        IFS= read -r path || cancel
        path=${path#"${path%%[![:space:]]*}"}
        path=${path%"${path##*[![:space:]]}"}
        [[ -n $path ]] || return 1

        # Try the literal path before decoding quotes or escapes from a Terminal drop.
        if [[ ! -f $path && ( $path == \'*\' || $path == \"*\" ) ]]; then
            path=${path:1:${#path}-2}
        fi
        if [[ $path == \~/* ]]; then
            path=$HOME/${path:2}
        fi
        if [[ ! -f $path && $path == *\\* ]]; then
            path=$(printf '%s\n' "$path" | sed -E 's/\\(.)/\1/g')
        fi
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
        say local_not_listed "${path##*/}"
    done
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
jq=$(command -v jq) || die install_jq

scan_cards() {
    cards=$(eligible_cards) || die scan_failed
    card_data=()
    card_labels=()
    while IFS= read -r card; do
        [[ -n $card ]] || continue
        card_data+=("$card")
        card_labels+=("$(card_label "$card")")
    done <<< "$cards"
}

if (( list_only )); then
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
    choose "$(msg install)" "$(msg devices)" "$(msg change_language)" "$(msg exit)"
    action=$choice
    case $action in
        2) select_language; continue ;;
        3) exit 0 ;;
    esac

    while :; do
        scan_cards
        printf '\n'
        say device_summary "${#card_data[@]}"
        device_options=()
        if [[ -z $cards ]]; then
            say no_cards
        elif (( action == 0 )); then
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
printf '\n'
select_layout
fat_sectors=$((fat_mib * MIB / SECTOR))
linux_sectors=$((linux_mib * MIB / SECTOR))

command -v brew >/dev/null || die install_brew "$BREW_DEPS"
if ! e2fsck=$(brew_tool e2fsprogs e2fsck) ||
   ! resize2fs=$(brew_tool e2fsprogs resize2fs) ||
   ! e2label=$(brew_tool e2fsprogs e2label) ||
   ! sevenzip=$(brew_tool sevenzip 7zz) ||
   ! mformat=$(brew_tool mtools mformat) ||
   ! mcopy=$(brew_tool mtools mcopy); then
    die install_deps "$BREW_DEPS"
fi

distros=('Ubuntu 22.04 Jammy' 'Kubuntu 24.04 Noble' 'Ubuntu Unity 24.04 Noble')
folders=(ubuntu-jammy ubuntu-noble ubuntu-noble)
prefixes=(theofficialgman-ubuntu-jammy theofficialgman-kubuntu-noble theofficialgman-ubuntu-unity-noble)
say distribution
choose "${distros[@]}"
distro=${distros[choice]}
release_url=$BASE/${folders[choice]}
release_pattern="^${prefixes[choice]}-[A-Za-z0-9._-]+\.7z$"
manifest=$(fetch -sS "$release_url/hashes.txt") || die manifest_failed
releases=()
release_hashes=()
while IFS=$' \t' read -r hash file; do
    file=${file#\*}
    if [[ $file =~ $release_pattern && $hash =~ ^([[:xdigit:]]{40}|[[:xdigit:]]{64})$ ]]; then
        releases+=("$file")
        release_hashes+=("$hash")
    fi
done <<< "$(printf '%s\n' "$manifest" | tr -d '\r' | sort -rk2)"
[[ -n ${releases[0]-} ]] || die no_checked_releases
local_archive=
while :; do
    say release
    choose "${releases[@]}" "$(msg local_archive)"
    if (( choice < ${#releases[@]} )) || choose_local_archive; then
        break
    fi
done
archive_name=${releases[choice]}
expected=${release_hashes[choice]}
expected=$(printf '%s' "$expected" | tr '[:upper:]' '[:lower:]')
algorithm=256
if (( ${#expected} == 40 )); then
    algorithm=1
fi

work_parent=${TMPDIR:-/tmp}
if [[ -n $local_archive ]]; then
    work_parent=$(cd -- "$(dirname -- "$local_archive")" && pwd -P) || die temp_failed
fi
work=$(mktemp -d "$work_parent/switchroot.XXXXXXXX") || die temp_failed
trap 'rm -rf -- "$work"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'say error "$(msg operation_failed)" >&2' ERR

free_kib=$(df -kP "$work" | awk 'NR == 2 {print $4}')
(( free_kib * 1024 >= 2 * total_size + 2 * GIB )) ||
    die space_required

archive=$work/$archive_name
if [[ -n $local_archive ]]; then
    say using_local "$archive_name"
    say work_directory "$work"
    /bin/cp -c -- "$local_archive" "$archive" || die local_copy_failed
else
    say downloading "$distro ($archive_name)"
    fetch --output "$archive" "$release_url/$archive_name"
fi
[[ $(checksum "$algorithm" < "$archive") == "$expected" ]] || die checksum_bad
if (( algorithm == 1 )); then
    say checksum_ok SHA-1
else
    say checksum_ok SHA-256
fi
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
i=0
for chunk in "${chunks[@]}"; do
    printf -v expected_chunk 'l4t.%02d' "$i"
    [[ ${chunk##*/} == "$expected_chunk" && -s $chunk ]] || die bad_chunks
    say merging "$expected_chunk" >&3
    cat "$chunk"
    i=$((i + 1))
done 3>&1 > "$linux"
magic=$(od -An -tx1 -j 1080 -N 2 "$linux" | tr -d '[:space:]')
[[ $magic == 53ef ]] || die ext4_magic

stage=$work/fat-files
mkdir "$stage"
rm -rf -- "$install"
mv -- "$root/bootloader" "$root/switchroot" "$stage/"
rm -rf -- "$work/distro"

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
payloads=("$work"/hekate/hekate_ctcaer_*.bin)
[[ -f ${payloads[0]-} && ${#payloads[@]} == 1 ]] || die hekate_payload
cp -R "$work/hekate/bootloader/." "$stage/bootloader/"
cp "${payloads[0]}" "$stage/"
cp "${payloads[0]}" "$stage/payload.bin"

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

check_ext4 "$linux"
"$e2label" "$linux" "$label"
"$resize2fs" "$linux" "$((linux_mib * 1024))K"
/bin/dd if=/dev/null of="$linux" bs=1m seek="$linux_mib" count=0 2>/dev/null
check_ext4 "$linux"

fat=$work/fat.raw
/bin/dd if=/dev/null of="$fat" bs=1m seek="$fat_mib" count=0 2>/dev/null
"$mformat" -i "$fat" -F -T "$fat_sectors" -H "$FAT_START" -v HOS_DATA ::
"$mcopy" -s -i "$fat" "$stage"/* ::/

image=$work/switchroot.img
write_mbr "$fat_sectors" "$linux_sectors" > "$image"
# La imagen conserva los bloques vacíos como huecos hasta la escritura en la SD.
fat_offset_mib=$((FAT_START * SECTOR / MIB))
/bin/dd if="$fat" of="$image" bs=1m seek="$fat_offset_mib" conv=notrunc,sparse 2>/dev/null
/bin/dd if="$linux" of="$image" bs=1m seek="$((fat_offset_mib + fat_mib))" conv=notrunc,sparse 2>/dev/null
/bin/dd if=/dev/null of="$image" bs="$SECTOR" seek="$total_sectors" count=0 2>/dev/null
rm -- "$fat" "$linux"
expected=$(checksum 256 < "$image")

printf '\n'
say target "$(card_label "$original")"
show_layout
say erase_warning
expected_confirmation="$(msg erase_word) $disk"
msg confirm "$expected_confirmation"
IFS= read -r confirmation || cancel
[[ $confirmation == "$expected_confirmation" ]] || cancel

/usr/bin/sudo -v
recheck
/usr/sbin/diskutil unmountDisk "$disk"
recheck
raw=/dev/r$disk
[[ -c $raw ]] || die raw_missing
say writing
/usr/bin/sudo /bin/dd "if=$image" "of=$raw" bs=4m
/bin/sync
say verifying
actual=$(/usr/bin/sudo /bin/dd "if=$raw" bs=1m | checksum 256) ||
    die read_failed
[[ $actual == "$expected" ]] || die verify_failed
/usr/sbin/diskutil eject "$disk"
say 'done'
