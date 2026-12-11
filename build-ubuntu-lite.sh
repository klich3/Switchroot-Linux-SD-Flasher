#!/usr/bin/env bash
# Prepare a Switchroot-compatible Lite .7z archive for the macOS SD flashers.
# The archive carries the bootstack and Hekate's update.bin, but not the rest of
# a Hekate release; flash-sd-on-macos.{sh,py} adds those to FAT32 unless you pass
# --with-hekate, which embeds a complete Hekate release in the archive.
set -Eeuo pipefail

readonly SCRIPT_NAME="${0##*/}"
readonly SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
readonly UPSTREAM_URL="https://github.com/theofficialgman/l4t-image-buildscripts.git"
readonly UPSTREAM_REF="master"
WORK_DIR="${SCRIPT_DIR}/.build-work/l4t-image-buildscripts"
OUTPUT_DIR="${SCRIPT_DIR}/dist"
ARCHIVE=switchroot-lite-noble.7z
WITH_DEV=0
WITH_CUDA=0
WITH_HEKATE=0
WITH_SLIM=0

log() { printf '[%s] %s\n' "$1" "$2"; }
die() { log ERROR "$*" >&2; exit 1; }
usage() {
    cat <<EOF
Uso: $SCRIPT_NAME [opciones]

Construye una imagen Lite de Switchroot L4T Ubuntu Noble: rootfs mínima
(consola + SSH + BSP/drivers del Switch) empaquetada como archivo .7z con el
formato Switchroot (bootloader/INI y fragmentos EXT4). Incluye el update.bin
de Hekate que trae switch-bsp; el flasheador completa el resto de Hekate al
crear la SD, salvo que pidas --with-hekate para dejarlos ya dentro del .7z.

La imagen se construye a partir de ubuntu-base arm64 (ya minimizada) y solo
instala el BSP necesario para arrancar. No se usa el paquete de escritorio
oficial, que pesa varios gigabytes.

Opciones:
  --work-dir DIR      Checkout temporal del builder oficial
  --output-dir DIR    Salida (por defecto: dist/)
  --with-dev          Añadir herramientas de desarrollo (build-essential, cmake…)
  --with-cuda         Añadir clang-18/lld-18 para compilar CUDA en la Switch
  --with-hekate       Incluir Hekate en el .7z (la SD arranca sin el flasheador)
  --slim              Recortar además el render por software (Mesa/LLVM) y la
                      documentación de paquetes. ~26 MiB menos en el .7z; el GL y
                      el CUDA del Tegra no se tocan y se deshace en la propia
                      Switch con apt install --reinstall.
  --help              Mostrar esta ayuda

Requiere Docker Desktop activo, Docker Buildx y acceso a Internet.
EOF
}
while (($#)); do
    case "$1" in
        --work-dir) (($# >= 2)) || die "Falta valor para --work-dir"; WORK_DIR="$2"; shift 2 ;;
        --output-dir) (($# >= 2)) || die "Falta valor para --output-dir"; OUTPUT_DIR="$2"; shift 2 ;;
        --with-dev) WITH_DEV=1; shift ;;
        --with-cuda) WITH_CUDA=1; shift ;;
        --with-hekate) WITH_HEKATE=1; shift ;;
        --slim) WITH_SLIM=1; shift ;;
        --flavor|--no-cuda|--no-tools|--no-gui)
            die "$1 ya no se admite: la imagen Lite se construye sin escritorio (usa --help)" ;;
        --help|-h) usage; exit 0 ;;
        *) die "Opción desconocida: $1 (usa --help)" ;;
    esac
done
command -v docker >/dev/null 2>&1 || die "Docker no está instalado; instala Docker Desktop"
docker info >/dev/null 2>&1 || die "Docker Desktop no está arrancado o no permite usar el daemon"
docker buildx version >/dev/null 2>&1 || die "Docker Buildx no está disponible"

mkdir -p "$WORK_DIR" "$OUTPUT_DIR"
WORK_DIR="$(cd "$WORK_DIR" && pwd)"
OUTPUT_DIR="$(cd "$OUTPUT_DIR" && pwd)"
CACHE_DIR="$WORK_DIR/.lite-cache"
UPSTREAM_DIR="$WORK_DIR"
if [[ ! -d "$UPSTREAM_DIR/.git" ]]; then
    log INFO "Clonando builder L4T oficial de Switchroot..."
    git clone --depth 1 --branch "$UPSTREAM_REF" "$UPSTREAM_URL" "$UPSTREAM_DIR"
else
    log INFO "Actualizando builder L4T oficial..."
    git -C "$UPSTREAM_DIR" fetch --depth 1 origin "$UPSTREAM_REF"
    git -C "$UPSTREAM_DIR" checkout -q FETCH_HEAD
fi

BUILD_CONTEXT="$WORK_DIR/.lite-build-context"
mkdir -p "$BUILD_CONTEXT" "$CACHE_DIR"
cat > "$BUILD_CONTEXT/Dockerfile" <<'DOCKERFILE'
FROM --platform=linux/amd64 ubuntu:24.04
ENV DEBIAN_FRONTEND=noninteractive
RUN apt-get update && apt-get install -y --no-install-recommends \
    bash ca-certificates curl wget git sudo tar xz-utils p7zip-full \
    e2fsprogs zerofree dosfstools util-linux qemu-user-static \
    binfmt-support python3 file && rm -rf /var/lib/apt/lists/*
WORKDIR /work
DOCKERFILE

cat > "$BUILD_CONTEXT/build-in-container.sh" <<'BUILDER'
#!/usr/bin/env bash
# Build a minimal Switchroot L4T Noble rootfs and pack it in the Lite layout.
set -Eeuo pipefail

repo=/work/upstream
out=/work/out
cache=/work/cache
with_dev=$1
with_cuda=$2
with_hekate=$3
with_slim=${4:-0}
archive=switchroot-lite-noble.7z

# dpkg cannot create new directories (it fails with EPERM on /etc/sudoers.d)
# inside a macOS bind mount, so the rootfs and the EXT4 image are built on the
# container's own filesystem and only the finished archive is copied out.
work=/var/lite-build
rootfs="$work/rootfs"
mkdir -p "$work"

# --- base rootfs ------------------------------------------------------------
# Same tarball the official pipeline starts from, but without its desktop task.
base="$work/noble-base-arm64.tar.gz"
base_url=$(sed -ne 's/^BASE_URL="\(.*\)"$/\1/p' "$repo/files/samplefs/nvubuntu-noble-aarch64-samplefs")
[[ -n "$base_url" ]] || { echo 'Cannot read BASE_URL from upstream samplefs file' >&2; exit 1; }
if [[ -s "$cache/noble-base-arm64.tar.gz" ]]; then
    cp "$cache/noble-base-arm64.tar.gz" "$base"
else
    echo "Downloading $base_url"
    wget -q --show-progress -O "$base.part" "$base_url"
    mv "$base.part" "$base"
    cp "$base" "$cache/noble-base-arm64.tar.gz"
fi
rm -rf "$rootfs"
mkdir -p "$rootfs"
tar xpf "$base" --numeric-owner -C "$rootfs"
install -m 0755 /usr/bin/qemu-aarch64-static "$rootfs/usr/bin/qemu-aarch64-static"
cp -f /etc/resolv.conf "$rootfs/etc/resolv.conf"

# switch-bsp's postinst runs `rm -r /lib/modules/*` under set -e, which fails on
# a base rootfs where the directory does not exist yet.
mkdir -p "$rootfs/lib/modules/switchroot-placeholder"
# Marker consumed by switch-bsp's postinst: skip the live boot-partition update.
mkdir -p "$rootfs/opt/switchroot"
: > "$rootfs/opt/switchroot/image_prep"
# switch-bsp's postinst writes into this directory without creating it.
mkdir -p "$rootfs/etc/apport/blacklist.d"

mount -t proc proc "$rootfs/proc"
mount --rbind /dev "$rootfs/dev"
mount --rbind /sys "$rootfs/sys"
cleanup() {
    umount -R "$rootfs/sys" 2>/dev/null || true
    umount -R "$rootfs/dev" 2>/dev/null || true
    umount "$rootfs/proc" 2>/dev/null || true
}
trap cleanup EXIT

chroot_run() {
    chroot "$rootfs" /usr/bin/env -i \
        PATH=/usr/sbin:/usr/bin:/sbin:/bin \
        HOME=/root TERM=linux LANG=C.UTF-8 \
        DEBIAN_FRONTEND=noninteractive bash -e -s
}

apt_opts=(-o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold)

# --- minimal usable system --------------------------------------------------
echo '== Installing base system =='
chroot_run <<EOF
set -e
apt-get update
apt-get install -y "${apt_opts[@]}" --no-install-recommends \
    systemd systemd-sysv udev dbus dbus-user-session \
    sudo ca-certificates curl wget git xz-utils e2fsprogs util-linux \
    procps iproute2 iputils-ping kmod less nano vim-tiny tzdata file apt-utils \
    openssh-server openssh-client network-manager netplan.io wpasupplicant
EOF

# --- Switchroot BSP --------------------------------------------------------
echo '== Installing Switchroot L4T BSP =='
mkdir -p "$rootfs/etc/apt/keyrings" "$rootfs/etc/apt/sources.list.d"
# Without this marker every L4T preinst runs its boot firmware compatibility
# check, which needs /etc/nv_boot_control.conf and only exists on a booted
# Switch. nv-apply-debs.sh does the same before touching the BSP packages.
mkdir -p "$rootfs/opt/nvidia/l4t-packages"
: > "$rootfs/opt/nvidia/l4t-packages/.nv-l4t-disable-boot-fw-update-in-preinstall"
install -m 0644 "$repo/files/repo/theofficialgman-L4T.key" \
    "$rootfs/etc/apt/keyrings/theofficialgman-L4T.asc"
echo 'deb [signed-by=/etc/apt/keyrings/theofficialgman-L4T.asc] https://theofficialgman.github.io/l4t-debs/ l4t noble' \
    > "$rootfs/etc/apt/sources.list.d/theofficialgman-L4T.list"

# nintendo-switch-meta is deliberately not installed: it drags in switch-flatpak,
# gnome-software, yad and imagemagick. switch-bsp is what ships the bootstack,
# the Hekate INI and the kernel modules, and nvidia-bsp-32-3 (its Pre-Depends)
# brings the L4T runtime.
chroot_run <<EOF
set -e
apt-get update
apt-get install -y "${apt_opts[@]}" --no-install-recommends \
    switch-bsp joycond switch-touch-rules switch-alsa-ucm2 \
    switch-dock-handler switch-joystick-mouse switch-l4t-repo
EOF

if [[ $with_dev == 1 ]]; then
    echo '== Installing development tools =='
    chroot_run <<'EOF'
set -e
apt-get install -y --no-install-recommends \
    build-essential cmake ninja-build pkg-config python3-dev python3-pip \
    python3-venv gdb strace htop tmux rsync tree file
EOF
fi

if [[ $with_cuda == 1 ]]; then
    echo '== Installing clang-18 with NVPTX backend =='
    chroot_run <<'EOF'
set -e
apt-get install -y --no-install-recommends clang-18 lld-18
update-alternatives --install /usr/bin/clang clang /usr/bin/clang-18 100
update-alternatives --install /usr/bin/clang++ clang++ /usr/bin/clang++-18 100
update-alternatives --install /usr/bin/llc llc /usr/bin/llc-18 100
EOF
fi

# --- first boot configuration ----------------------------------------------
echo '== Configuring the image =='
chroot_run <<'EOF'
set -e
# switch-bsp installs the kernel modules it carries; drop the placeholder.
rm -rf /lib/modules/switchroot-placeholder

for g in input video; do getent group "$g" >/dev/null || groupadd -r "$g"; done
id -u switch >/dev/null 2>&1 || useradd -m -s /bin/bash -G sudo,input,video,plugdev switch
echo 'switch:switch' | chpasswd
chage -d 0 switch
printf 'switchroot-lite\n' > /etc/hostname
sed -i 's/127.0.1.1.*/127.0.1.1\tswitchroot-lite/' /etc/hosts

systemctl set-default multi-user.target
systemctl enable ssh.service joycond.service 2>/dev/null || true
systemctl disable NetworkManager-wait-online.service 2>/dev/null || true

# The Lite image ships a filesystem sized to its content; the flasher writes it
# into a much larger EXT4 partition, so grow it once on the first boot.
cat > /usr/local/sbin/switchroot-growfs <<'SCRIPT'
#!/bin/sh
root=$(findmnt -n -o SOURCE /)
[ -b "$root" ] || exit 0
part=$(lsblk -n -o PKNAME "$root" 2>/dev/null || true)
[ -b "$part" ] || exit 0
free=$(df -B1 --output=avail / | tail -1)
size=$(blockdev --getsize64 "$root")
if [ "${size:-0}" -gt $((free + 536870912)) ]; then
    resize2fs "$root"
fi
SCRIPT
chmod 0755 /usr/local/sbin/switchroot-growfs
cat > /etc/systemd/system/switchroot-growfs.service <<'UNIT'
[Unit]
Description=Grow the Switchroot root filesystem to its partition
DefaultDependencies=no
After=local-fs.target
ConditionPathExists=!/var/lib/switchroot-growfs.done

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/local/sbin/switchroot-growfs
ExecStart=/bin/touch /var/lib/switchroot-growfs.done

[Install]
WantedBy=multi-user.target
UNIT
systemctl enable switchroot-growfs.service

# Nothing in the L4T stack resizes the filesystem, and a static resolver keeps
# DNS working before NetworkManager has settled.
printf 'nameserver 1.1.1.1\nnameserver 8.8.8.8\n' > /etc/resolv.conf
EOF

cleanup
trap - EXIT

# --- size the filesystem down ----------------------------------------------
echo '== Removing build residue =='
rm -f "$rootfs/usr/bin/qemu-aarch64-static" \
    "$rootfs/opt/nvidia/l4t-packages/.nv-l4t-disable-boot-fw-update-in-preinstall"
rm -rf "$rootfs/var/lib/apt/lists" "$rootfs/var/cache/apt/archives" \
    "$rootfs/tmp" "$rootfs/var/tmp" "$rootfs/root/.cache" "$rootfs/var/log/journal" \
    "$rootfs/var/run/reboot-required" "$rootfs/etc/resolv.conf.backup"
# dbus/systemd leave sockets and pid files behind in /run; mke2fs -d cannot copy
# a socket and a shipped image must not carry runtime state.
find "$rootfs/run" -mindepth 1 -delete 2>/dev/null || true
mkdir -p "$rootfs/tmp" "$rootfs/var/tmp"
chmod 1777 "$rootfs/tmp" "$rootfs/var/tmp"
# Upstream's desktop-only leftovers.
rm -rf "$rootfs/usr/share/man" "$rootfs/usr/share/info" "$rootfs/usr/share/gnome/help"
find "$rootfs/usr/share/locale" -mindepth 1 -maxdepth 1 -type d \
    ! -name 'en*' ! -name 'es*' ! -name 'ru*' -exec rm -rf {} + 2>/dev/null || true
chroot "$rootfs" /usr/bin/env DEBIAN_FRONTEND=noninteractive apt-get -y autoremove --purge
chroot "$rootfs" /usr/bin/env DEBIAN_FRONTEND=noninteractive apt-get clean

content_before=$(du -sb "$rootfs" | awk '{ print $1 }')
echo "rootfs content before cuts: $content_before bytes"
echo '== Largest parts of the rootfs =='
du -xsh "$rootfs"/{usr,opt,lib,var,etc,home,bin,sbin} 2>/dev/null | sort -h | tail -8
du -xsh "$rootfs"/usr/src "$rootfs"/usr/lib/aarch64-linux-gnu \
    "$rootfs"/opt/switchroot "$rootfs"/usr/share 2>/dev/null || true
du -xsh "$rootfs"/usr/share/* "$rootfs"/usr/lib/aarch64-linux-gnu/* \
    "$rootfs"/var/lib/* 2>/dev/null | sort -h | tail -14
find "$rootfs" -xdev -type f -size +20M -printf '%s\t%p\n' | sort -rn | head -12

# --- what the archive does not need twice -----------------------------------
# The stage is assembled first so the bootstack can leave the rootfs: it is read
# from FAT32 by Hekate, keeping a second copy inside the EXT4 only costs ~25 MiB
# of download (7z does not deduplicate it against the stage copy).
distro=noble
stage="$work/L4T-image"
rm -rf "$stage"
mkdir -p "$stage/bootloader/ini" "$stage/switchroot/install" "$stage/switchroot/ubuntu-$distro"
[[ -d "$rootfs/opt/switchroot/bootstack" ]] || { echo 'Missing /opt/switchroot/bootstack' >&2; exit 1; }
[[ -s "$rootfs/opt/switchroot/L4T-$distro.ini" ]] || { echo "Missing L4T-$distro.ini" >&2; exit 1; }
cp -a "$rootfs/opt/switchroot/bootstack/." "$stage/switchroot/ubuntu-$distro/"
cp -a "$rootfs/opt/switchroot/L4T-$distro.ini" "$stage/bootloader/ini/"
# Hekate binary carried by switch-bsp, so the SD boots even when the archive is
# flashed offline.
cp -a "$rootfs/opt/switchroot/bootloader.bin" "$stage/bootloader/update.bin"
rm -rf "$rootfs/opt/switchroot/bootstack"
# switch-bsp ships the whole kernel header tree (~126 MiB, 22.6k files) for
# out-of-tree module builds. Nothing boots or runs from it, and the package
# restores it on the Switch with `apt install --reinstall switch-bsp`.
rm -rf "$rootfs/usr/src"

if [[ $with_slim == 1 ]]; then
    echo '== Slimming: software rendering and package docs =='
    # The Mesa/LLVM pair is only the llvmpipe/swrast fallback: EGL and GLX on the
    # Switch come from /usr/lib/aarch64-linux-gnu/tegra-egl (10_nvidia.json) and
    # /usr/lib/xorg/modules/{drivers,extensions}/nvidia*. No binary in the image
    # links libLLVM or libgallium as NEEDED, and every dri/*.so is a symlink to
    # libdril_dri.so owned by libgl1-mesa-dri. apt cannot purge these because
    # nvidia-l4t-core -> libegl1 -> libegl-mesa0 is a hard dependency chain, so
    # the files go and the dpkg metadata stays; on the Switch
    # `apt install --reinstall libllvm20 mesa-libgallium libgl1-mesa-dri`
    # brings software rendering back. Saves ~22 MiB of download.
    rm -f "$rootfs/usr/lib/aarch64-linux-gnu/libLLVM.so.20.1"
    rm -f "$rootfs"/usr/lib/aarch64-linux-gnu/libgallium*.so
    rm -rf "$rootfs/usr/lib/aarch64-linux-gnu/dri"
    # Only the license texts are kept; changelogs and HTML are dead weight in a
    # headless image. ~4 MiB of download, and no package becomes unusable.
    find "$rootfs/usr/share/doc" -mindepth 2 ! -type l ! -name copyright -delete 2>/dev/null || true
fi

used_bytes=$(du -sb "$rootfs" | awk '{ print $1 }')
echo "rootfs content shipped: $used_bytes bytes"
used_blocks=$(du -sx --block-size=4096 "$rootfs" | awk '{ print $1 }')
used_inodes=$(find "$rootfs" | wc -l)
want_inodes=$(( used_inodes * 12 / 10 + 8192 ))
echo "rootfs blocks: $used_blocks (4 KiB), files/dirs: $used_inodes"

image="$work/l4t.ext4.img"
# mke2fs -d fills the image straight from the tree: no loop mount, no dotfile
# pitfall, and it aborts instead of leaving a half-written image if it runs out
# of room. resize2fs -M only reaches the true minimum when the image starts out
# tight (a 2x oversized allocation stalls ~800 MiB above it), so the slack here
# grows only as a fallback.
for slack in 105 125 160 250; do
    alloc_blocks=$(( used_blocks * slack / 100 + 65536 ))
    rm -f "$image"
    dd if=/dev/zero of="$image" bs=4096 count=0 seek="$alloc_blocks" status=none
    if mkfs.ext4 -q -F -b 4096 -m 0 -N "$want_inodes" -L SWR-NOB \
        -E lazy_itable_init=0,lazy_journal_init=0 -d "$rootfs" "$image" \
        2>"$work/mkfs.err"; then
        echo "allocated: $alloc_blocks blocks (+${slack}%)"
        break
    fi
    if [[ $slack == 250 ]]; then
        cat "$work/mkfs.err" >&2
        exit 1
    fi
done
sync
e2fsck -f -y "$image" >/dev/null
resize2fs -M "$image"
fs_bytes=$(dumpe2fs -h "$image" | awk '
    /^Block count:/ { blocks = $NF } /^Block size:/ { size = $NF }
    END { print blocks * size }')
# "Block count:" is two words, so the value is the last field: reading $2 here
# yields "count:" and would truncate the image to zero bytes.
[[ "$fs_bytes" =~ ^[1-9][0-9]*$ ]] || { echo 'Cannot read back the shrunk size' >&2; exit 1; }
truncate -s "$fs_bytes" "$image"
e2fsck -f -y "$image" >/dev/null
zerofree "$image" >/dev/null
echo "packed ext4: $fs_bytes bytes"

# --- optional complete Hekate release ---------------------------------------
if [[ $with_hekate == 1 ]]; then
    echo '== Embedding Hekate =='
    hekate_json=$(curl -fsSL https://api.github.com/repos/CTCaer/hekate/releases/latest)
    hekate_url=$(printf '%s' "$hekate_json" | python3 -c '
import json,sys,re
release=json.load(sys.stdin)
assets=[a["browser_download_url"] for a in release["assets"]
        if re.match(r"^hekate_ctcaer_.*\.zip$", a["name"])]
assert len(assets) == 1, assets
print(assets[0])')
    curl -fL --retry 3 -o "$work/hekate.zip" "$hekate_url"
    7z x -y "-o$work/hekate" "$work/hekate.zip" >/dev/null
    payload=$(find "$work/hekate" -maxdepth 2 -name 'hekate_ctcaer_*.bin' | head -1)
    [[ -f $payload ]] || { echo 'Hekate payload not found in zip' >&2; exit 1; }
    cp -a "$work/hekate/bootloader/." "$stage/bootloader/"
    cp -a "$payload" "$stage/payload.bin"
    rm -rf "$work/hekate" "$work/hekate.zip"
fi

split -b4290772992 --numeric-suffixes=0 "$image" "$work/l4t."
mv "$work"/l4t.[0-9][0-9] "$stage/switchroot/install/"
sync

echo '== Creating archive =='
rm -f "$out/$archive" "$out/$archive.sha256"
# -mx=9 matters here: it measures ~14 % smaller than -mx=7 on ELF-heavy content,
# and the zeroed tail of the EXT4 is what makes a Lite download. Each LZMA2
# thread costs ~440 MiB, so -mmt=on is what OOM-kills the run on a 24-core host
# with a Docker VM of a few GiB; take what is free, and never more than 4.
avail_mb=$(awk '/MemAvailable/ { print int($2 / 1024) }' /proc/meminfo)
threads=$(( avail_mb / 500 ))
threads=$(( threads > 4 ? 4 : threads ))
threads=$(( threads < 1 ? 1 : threads ))
echo "7z: -mmt=$threads (${avail_mb} MiB available)"
( cd "$stage" && 7z a -t7z -mx=9 -mmt="$threads" "../$archive" ./* >/dev/null )
cp "$work/$archive" "$out/$archive"
( cd "$out" && sha256sum "$archive" > "$archive.sha256" )

echo "== Result =="
printf 'rootfs content : %s MiB\n' "$((used_bytes / 1048576))"
printf 'ext4 image     : %s MiB\n' "$((fs_bytes / 1048576))"
printf 'archive        : %s\n' "$(du -h "$out/$archive" | cut -f1)"
ls -l "$stage/switchroot/install"
BUILDER
chmod +x "$BUILD_CONTEXT/build-in-container.sh"

log INFO "Construyendo rootfs Lite Noble (sin escritorio) con el BSP L4T oficial dentro de Docker..."
docker buildx build --platform linux/amd64 --load -t switchroot-lite-builder "$BUILD_CONTEXT"
docker run --rm --privileged --platform linux/amd64 \
    -v "$UPSTREAM_DIR:/work/upstream" \
    -v "$OUTPUT_DIR:/work/out" \
    -v "$CACHE_DIR:/work/cache" \
    -v "$BUILD_CONTEXT/build-in-container.sh:/work/build-in-container.sh:ro" \
    switchroot-lite-builder /work/build-in-container.sh "$WITH_DEV" "$WITH_CUDA" "$WITH_HEKATE" "$WITH_SLIM"

archive="$OUTPUT_DIR/$ARCHIVE"
[[ -s "$archive" ]] || die "No se generó $archive"
log INFO "Listo: $archive"
log INFO "Checksum: $archive.sha256"
log INFO "Acceso: usuario switch / contraseña switch (se cambia en el primer arranque)."
log INFO "En el flasheador elige Ubuntu Lite local y selecciona ese .7z."
