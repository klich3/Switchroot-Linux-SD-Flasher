#!/bin/bash
set -euo pipefail
export LC_ALL=C

[[ $# == 3 && $2 =~ ^/dev/rdisk[0-9]+$ && $3 =~ ^[1-9][0-9]*$ ]] || exit 2
image=$1
device=$2
total=$3
[[ -f $image && -c $device ]] || exit 2
image_size=$(stat -f %z "$image")
(( image_size > 0 && image_size <= total && image_size % 512 == 0 && total % 512 == 0 )) || exit 2
interactive=0
[[ ! -t 2 ]] || interactive=1

# Validar sudo al inicio para evitar que expire durante la operación
if ! /usr/bin/sudo -v; then
    echo "ERROR: Se requieren permisos de administrador" >&2
    exit 1
fi

draw() {
    local bar=$1
    if (( interactive )); then
        printf '\r%s\n' "$bar" >&2
    else
        printf '%s\n' "$bar" >&2
    fi
}

if ! /usr/bin/sudo /bin/dd "if=$image" "of=$device" bs=4m status=progress 2>&1 |
    awk -v total="$image_size" -v interactive="$interactive" '
        function bar(percent,    filled, i) {
            filled = int(25 * percent / 100)
            if (interactive) printf "\r"
            printf "["
            for (i = 0; i < 25; i++) printf "%s", (i < filled ? "#" : "-")
            printf "] %3d%%", percent
            if (!interactive) printf "\n"
            fflush()
        }
        BEGIN { RS = "[\r\n]"; last = 0; bar(0) }
        /^[[:space:]]*[0-9]+ bytes / {
            percent = int(100 * $1 / total)
            if (percent >= 100) percent = 99
            if (percent > last && (interactive || percent - last >= 5)) {
                bar(percent)
                last = percent
            }
            next
        }
        /^[0-9]+\+[0-9]+ records (in|out)$/ || /^[[:space:]]*$/ { next }
        { if (interactive) printf "\n"; print; fflush() }
        END { if (interactive) printf "\r" }
    ' >&2; then
    if (( interactive )); then
        printf '\n' >&2
    fi
    exit 1
fi
# Clear any old backup GPT outside the compact image, which could override the MBR.
if (( total > image_size )); then
    tail_sectors=$(((total - image_size) / 512))
    (( tail_sectors <= 33 )) || tail_sectors=33
    if (( tail_sectors > 0 )); then
        /usr/bin/sudo /bin/dd if=/dev/zero "of=$device" bs=512 \
            "seek=$((total / 512 - tail_sectors))" "count=$tail_sectors" conv=notrunc 2>/dev/null
    fi
fi
draw '[#########################] 100%'
