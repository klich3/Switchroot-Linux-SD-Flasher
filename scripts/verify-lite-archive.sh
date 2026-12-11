#!/usr/bin/env bash
# Comprobación de un archivo Lite antes de usarlo con los flasheadores de macOS.
# Necesita Linux + root (monta la EXT4 en loop) o el contenedor del builder:
#   docker run --rm --privileged -v "$PWD:/w:ro" -w /w switchroot-lite-builder \
#       bash scripts/verify-lite-archive.sh /w/dist/switchroot-lite-noble.7z
set -uo pipefail
fail=0
ok()  { printf 'PASS  %s\n' "$1"; }
bad() { printf 'FAIL  %s\n' "$1"; fail=$(( fail + 1 )); }
need() { if eval "$2"; then ok "$1"; else bad "$1"; fi; }

usage() {
    printf 'Uso: %s [ruta.al.7z]\n' "${0##*/}"
    printf 'Sin argumento busca dist/switchroot-lite-*.7z (o /work/dist dentro del contenedor).\n'
}
case "${1:-}" in
    -h|--help) usage; exit 0 ;;
    "")
        for d in dist /work/dist; do
            archive=$(find "$d" -maxdepth 1 -name 'switchroot-lite-*.7z' 2>/dev/null | head -1)
            [[ -n $archive ]] && break
        done ;;
    *) archive=$1 ;;
esac
[[ -n ${archive:-} && -s $archive ]] || { usage; echo "no encontré un .7z que comprobar" >&2; exit 2; }
(( $(id -u) == 0 )) || { echo "necesita root para montar la imagen" >&2; exit 2; }

W=$(mktemp -d /tmp/lite-verify.XXXXXX)
trap 'umount "$W/mnt" 2>/dev/null; rmdir "$W/mnt" 2>/dev/null; rm -rf "$W"' EXIT
mkdir -p "$W/arc" "$W/mnt"
echo "archive: $archive ($(numfmt --to=iec "$(stat -c %s "$archive")"))"

echo "== checksum lateral =="
side="$archive.sha256"
if [[ -s $side ]]; then
    actual=$(sha256sum "$archive" | awk '{ print $1 }')
    claimed=$(awk '{ print $1 }' "$side")
    if [[ $actual == "$claimed" && ${#claimed} == 64 ]]; then ok "sha256 coincide ($claimed)"
    else bad "sha256 no coincide: $actual vs $claimed"; fi
else
    bad "falta $side (los flasheadores lo exigen en modo Lite local)"
fi

7z x -y "-o$W/arc" "$archive" >/dev/null || { echo "no se pudo extraer"; exit 1; }
root="$W/arc"
echo "== layout Switchroot =="
ini=$(find "$root/bootloader/ini" -maxdepth 1 -name 'L4T-*.ini' 2>/dev/null | head -1)
need "bootloader/ini/L4T-*.ini" "[[ -n ${ini:-} && -s \"\$ini\" ]]"
need "bootloader/update.bin es un payload" '[[ -s $root/bootloader/update.bin ]] && [[ $(stat -c %s "$root/bootloader/update.bin") -lt 1048576 ]]'
need "bootstack: uImage + initramfs + bl33.bin" '[[ -f $root/switchroot/ubuntu-noble/uImage && -f $root/switchroot/ubuntu-noble/initramfs && -f $root/switchroot/ubuntu-noble/bl33.bin ]]'

echo "== INI =="
grep -q '^l4t=1' "$ini" && ok "INI declara l4t=1" || bad "el INI no declara l4t=1"
grep -q '^boot_prefixes=/switchroot/ubuntu-noble/' "$ini" && ok "boot_prefixes coincide" || bad "boot_prefixes incorrecto"
grep -q '^id=SWR-NOB' "$ini" && ok "id=SWR-NOB" || bad "falta el id de la entrada"
broken=0
while read -r key path; do
    [[ -f "$root/$path" ]] || { bad "$key apunta a $path, que no está en el archivo"; broken=1; }
done < <(sed -ne 's/^\(icon\|logopath\)=\(.*\)$/\1 \2/p' "$ini")
(( broken == 0 )) && ok "todos los icon/logopath del INI existen"

echo "== chunks EXT4 =="
cd "$root/switchroot/install" || exit 1
chunks=(l4t.[0-9][0-9])
(( ${#chunks[@]} >= 1 )) || { bad "no hay chunks l4t.NN"; exit 1; }
ok "chunks: ${chunks[*]}"
i=0
for c in "${chunks[@]}"; do
    printf -v want 'l4t.%02d' "$i"
    [[ $c == "$want" ]] || { bad "hueco en la numeración en $c"; break; }
    i=$(( i + 1 ))
done
ok "numeración contigua desde l4t.00"
max_chunk=$(stat -c %s "${chunks[@]}" | sort -n | tail -1)
(( max_chunk <= 4290772992 )) && ok "chunk mayor $max_chunk ≤ 4290772992 (cabe en FAT32)" || bad "un chunk supera el límite de FAT32"
cat "${chunks[@]}" > "$W/linux.raw"
merged=$(stat -c %s "$W/linux.raw")
magic=$(od -An -tx1 -j 1080 -N 2 "$W/linux.raw" | tr -d '[:space:]')
[[ $magic == 53ef ]] && ok "magic ext4 en 1080, unido de $(numfmt --to=iec "$merged")" || bad "sin magic ext4 ($magic)"

echo "== integridad de la EXT4 =="
e2fsck -f -y "$W/linux.raw" >/dev/null 2>&1
case $? in
    0|1) ok "e2fsck limpio" ;;
    *)   bad "e2fsck reportó errores" ;;
esac
fs_bytes=$(dumpe2fs -h "$W/linux.raw" | awk '/^Block count:/ { b = $NF } /^Block size:/ { s = $NF } END { print b * s }')
[[ "$fs_bytes" == "$merged" ]] && ok "sin sobrante: superbloque $fs_bytes == archivo $merged" || bad "superbloque $fs_bytes != archivo $merged"
label=$(dumpe2fs -h "$W/linux.raw" 2>/dev/null | awk '/^Filesystem volume name:/ { print $NF }')
[[ $label == SWR-NOB ]] && ok "volumen $label" || bad "etiqueta '$label'"
reserved=$(dumpe2fs -h "$W/linux.raw" 2>/dev/null | awk '/^Reserved block count:/ { print $NF }')
[[ $reserved == 0 ]] && ok "sin bloques reservados" || bad "reserved block count = $reserved"
printf '      inodos: %s (libres %s)\n' \
    "$(dumpe2fs -h "$W/linux.raw" | awk '/^Inode count:/ { print $NF }')" \
    "$(dumpe2fs -h "$W/linux.raw" | awk '/^Free inodes:/ { print $NF }')"
for f in orphan_file casefold verity; do
    if dumpe2fs -h "$W/linux.raw" 2>/dev/null | grep -q "^Filesystem features:.*$f"; then
        bad "la función $f exige un kernel más nuevo que el 4.9 de L4T"
    else
        ok "sin $f"
    fi
done
mount -o loop,ro "$W/linux.raw" "$W/mnt" || { bad "no se puede montar"; exit 1; }
ok "monta en solo lectura"

echo "== contenido =="
m="$W/mnt"
in_group() { awk -F: -v g="$1" '$1 == g && $4 ~ /(^|,)switch(,|$)/ { found = 1 } END { exit !found }' "$m/etc/group"; }
need "/etc/shadow existe" '[[ -f $m/etc/shadow ]]'
need "usuario switch existe" 'grep -q "^switch:" '"$m"'/etc/passwd'
for g in sudo input video plugdev; do
    if in_group "$g"; then ok "switch pertenece a $g"; else bad "switch no pertenece a $g"; fi
done
switch_lastchg=$(awk -F: '$1 == "switch" { print $3 }' "$m/etc/shadow")
if [[ $switch_lastchg == 0 ]]; then ok "cambio de contraseña forzado en el primer acceso"
else bad "el campo de último cambio es '$switch_lastchg', se esperaba 0"; fi
root_hash=$(awk -F: '$1 == "root" { print $2 }' "$m/etc/shadow")
if [[ $root_hash == '*'* || $root_hash == '!'* || -z $root_hash ]]; then ok "contraseña de root bloqueada"
else bad "root tiene contraseña abierta"; fi
need "default.target -> multi-user" '[[ "$(readlink "$m/etc/systemd/system/default.target")" == *multi-user.target* ]]'
for u in ssh.service joycond.service switchroot-growfs.service; do
    need "$u habilitado" '[[ -L '"$m"'/etc/systemd/system/multi-user.target.wants/'"$u"' ]]'
done
need "switchroot-growfs ejecutable" '[[ -x $m/usr/local/sbin/switchroot-growfs ]]'
need "growfs sin ejecutar aún" '[[ ! -e $m/var/lib/switchroot-growfs.done ]]'
need "módulos del kernel 4.9.x-l4t" 'ls "$m"/lib/modules/4.9.*/modules.dep >/dev/null 2>&1'
need "runtime L4T presente" '[[ -f $m/etc/nv_tegra_release || -d $m/opt/nvidia ]]'
need "APT del repo L4T configurado" '[[ -s $m/etc/apt/sources.list.d/theofficialgman-L4T.list && -s $m/etc/apt/keyrings/theofficialgman-L4T.asc ]]'
need "sin qemu dentro de la imagen" '[[ ! -e $m/usr/bin/qemu-aarch64-static ]]'
need "sin marcador image_prep" '[[ ! -e $m/opt/switchroot/image_prep ]]'
need "bootstack no duplicado en la imagen" '[[ ! -d $m/opt/switchroot/bootstack ]]'
need "sin headers del kernel (/usr/src)" '[[ -z "$(ls -A "$m/usr/src" 2>/dev/null)" ]]'
need "sin marcador de boot-fw" '[[ ! -e $m/opt/nvidia/l4t-packages/.nv-l4t-disable-boot-fw-update-in-preinstall ]]'
need "sin índices de APT descargados" '[[ -z "$(find "$m/var/lib/apt/lists" -maxdepth 1 -type f ! -name lock ! -name "*~" 2>/dev/null)" ]]'
need "sin .deb en caché" '[[ -z "$(find "$m/var/cache/apt/archives" -maxdepth 1 -name "*.deb" 2>/dev/null)" ]]'
need "/tmp es 1777" '[[ "$(stat -c %a "$m/tmp")" == 1777 ]]'
need "/var/tmp es 1777" '[[ "$(stat -c %a "$m/var/tmp")" == 1777 ]]'
need "/run vacío" '[[ -z "$(ls -A "$m/run" 2>/dev/null)" ]]'
need "update.bin == bootloader.bin de la imagen" '[[ "$(sha256sum "$root/bootloader/update.bin" | cut -d" " -f1)" == "$(sha256sum "$m/opt/switchroot/bootloader.bin" | cut -d" " -f1)" ]]'
printf '      paquetes: %s   rutas: %s\n' "$(grep -c '^Package:' "$m/var/lib/dpkg/status" 2>/dev/null)" "$(find "$m" | wc -l)"
umount "$W/mnt"

echo
if (( fail == 0 )); then echo "VERIFICACIÓN: todas las comprobaciones pasan"; else echo "VERIFICACIÓN: $fail comprobación(es) fallidas"; fi
exit $(( fail > 0 ))
