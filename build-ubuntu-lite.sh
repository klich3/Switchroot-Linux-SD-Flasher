#!/usr/bin/env bash
# Prepare a Switchroot-compatible Lite .7z archive for the macOS SD flashers.
# No Hekate files are included: flash-sd-on-macos.{sh,py} adds them to FAT32.
set -Eeuo pipefail

readonly SCRIPT_NAME="${0##*/}"
readonly SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
readonly UPSTREAM_URL="https://github.com/theofficialgman/l4t-image-buildscripts.git"
readonly UPSTREAM_REF="master"
WORK_DIR="${SCRIPT_DIR}/.build-work/l4t-image-buildscripts"
OUTPUT_DIR="${SCRIPT_DIR}/dist"
FLAVOR="ubuntu-unity-desktop"
WITH_CUDA=1
WITH_TOOLS=1

log() { printf '[%s] %s\n' "$1" "$2"; }
die() { log ERROR "$*" >&2; exit 1; }
usage() {
    cat <<EOF
Uso: $SCRIPT_NAME [opciones]

Prepara un archivo Lite .7z que seleccionan los flasheadores de macOS.
El archivo contiene el formato Switchroot (bootloader/INI y fragmentos EXT4),
pero no contiene Hekate ni payload.bin. El flasheador añade Hekate a la SD.

Opciones:
  --work-dir DIR    Checkout temporal del builder oficial
  --output-dir DIR  Salida (por defecto: dist/)
  --flavor FLAVOR   ubuntu-unity-desktop o kubuntu-desktop
  --no-cuda         No instalar clang-18/lld-18
  --no-tools        No instalar herramientas de desarrollo
  --help            Mostrar esta ayuda

Requiere Docker Desktop activo, Docker Buildx y acceso a Internet.
EOF
}
while (($#)); do
    case "$1" in
        --work-dir) (($# >= 2)) || die "Falta valor para --work-dir"; WORK_DIR="$2"; shift 2 ;;
        --output-dir) (($# >= 2)) || die "Falta valor para --output-dir"; OUTPUT_DIR="$2"; shift 2 ;;
        --flavor) (($# >= 2)) || die "Falta valor para --flavor"; FLAVOR="$2"; shift 2 ;;
        --no-cuda) WITH_CUDA=0; shift ;;
        --no-tools) WITH_TOOLS=0; shift ;;
        --no-gui) die "El builder oficial solo incluye rootfs con escritorio" ;;
        --help|-h) usage; exit 0 ;;
        *) die "Opción desconocida: $1 (usa --help)" ;;
    esac
done
[[ "$FLAVOR" == ubuntu-unity-desktop || "$FLAVOR" == kubuntu-desktop ]] || die "Flavor no soportado: $FLAVOR"
command -v docker >/dev/null 2>&1 || die "Docker no está instalado; instala Docker Desktop"
docker info >/dev/null 2>&1 || die "Docker Desktop no está arrancado o no permite usar el daemon"
docker buildx version >/dev/null 2>&1 || die "Docker Buildx no está disponible"

mkdir -p "$WORK_DIR" "$OUTPUT_DIR"
WORK_DIR="$(cd "$WORK_DIR" && pwd)"
OUTPUT_DIR="$(cd "$OUTPUT_DIR" && pwd)"
UPSTREAM_DIR="$WORK_DIR"
if [[ ! -d "$UPSTREAM_DIR/.git" ]]; then
    log INFO "Clonando builder L4T oficial de Switchroot..."
    git clone --depth 1 --branch "$UPSTREAM_REF" "$UPSTREAM_URL" "$UPSTREAM_DIR"
else
    log INFO "Actualizando builder L4T oficial..."
    git -C "$UPSTREAM_DIR" fetch --depth 1 origin "$UPSTREAM_REF"
    git -C "$UPSTREAM_DIR" checkout -q FETCH_HEAD
fi

IMAGE_TYPE=unity-noble
[[ "$FLAVOR" != kubuntu-desktop ]] || IMAGE_TYPE=kde-noble
BUILD_CONTEXT="$WORK_DIR/.lite-build-context"
mkdir -p "$BUILD_CONTEXT"
cat > "$BUILD_CONTEXT/Dockerfile" <<'DOCKERFILE'
FROM --platform=linux/amd64 ubuntu:24.04
ENV DEBIAN_FRONTEND=noninteractive
RUN apt-get update && apt-get install -y --no-install-recommends \
    bash ca-certificates curl wget git sudo tar xz-utils p7zip-full \
    e2fsprogs e2fsprogs-extra zerofree dosfstools util-linux qemu-user-static \
    binfmt-support python3 && rm -rf /var/lib/apt/lists/*
WORKDIR /work
DOCKERFILE

cat > "$BUILD_CONTEXT/build-in-container.sh" <<'BUILDER'
#!/usr/bin/env bash
set -Eeuo pipefail
repo=/work/upstream
out=/work/out
flavor=$1
image_type=$2
with_cuda=$3
with_tools=$4
mkdir -p "$out"
cd "$repo"
# Keep all upstream build outputs in the mounted work area.
./scripts/nv_build_samplefs.sh --abi aarch64 --distro ubuntu --flavor "$flavor" --version noble
./scripts/apply.sh "$image_type"
rootfs=output/rootfs
[[ -d "$rootfs" ]] || { echo 'Switchroot did not produce output/rootfs' >&2; exit 1; }

# The upstream package scripts expect ARM64 userspace. QEMU is installed in
# this builder image; mount proc/sys/dev as needed while configuring the rootfs.
install -m 0755 /usr/bin/qemu-aarch64-static "$rootfs/usr/bin/qemu-aarch64-static" 2>/dev/null || true
mount -t proc proc "$rootfs/proc"
mount --rbind /dev "$rootfs/dev"
mount --rbind /sys "$rootfs/sys"
cleanup() { umount -R "$rootfs/dev" 2>/dev/null || true; umount "$rootfs/proc" 2>/dev/null || true; umount -R "$rootfs/sys" 2>/dev/null || true; }
trap cleanup EXIT
chroot "$rootfs" /usr/bin/env DEBIAN_FRONTEND=noninteractive bash -s -- "$with_cuda" "$with_tools" <<'CHROOT'
set -Eeuo pipefail
cuda=$1; tools=$2
apt-get update
apt-get purge -y 'libreoffice*' 'thunderbird*' || true
apt-get autoremove -y --purge
apt-get install -y --no-install-recommends git curl wget ca-certificates sudo nano
if [[ $tools == 1 ]]; then
  apt-get install -y --no-install-recommends build-essential cmake ninja-build pkg-config \
    python3-dev python3-venv gdb htop tmux rsync tree file
fi
if [[ $cuda == 1 ]]; then apt-get install -y --no-install-recommends clang-18 lld-18; fi
apt-get clean
rm -rf /var/lib/apt/lists/* /var/cache/apt/archives/*.deb /tmp/* /var/tmp/* /root/.cache/*
CHROOT
cleanup
trap - EXIT

# Make the official image builder emit the proper L4T chunked ext4 package.
./scripts/create_image.sh "$image_type"
archive="output/L4T-${image_type}-image.7z"
[[ -s "$archive" ]] || { echo "Missing archive $archive" >&2; exit 1; }
cp "$archive" "$out/switchroot-lite-noble.7z"
sha256sum "$out/switchroot-lite-noble.7z" > "$out/switchroot-lite-noble.7z.sha256"
BUILDER
chmod +x "$BUILD_CONTEXT/build-in-container.sh"

log INFO "Construyendo rootfs Lite Noble con el pipeline L4T oficial dentro de Docker..."
docker buildx build --platform linux/amd64 --load -t switchroot-lite-builder "$BUILD_CONTEXT"
docker run --rm --privileged --platform linux/amd64 \
    -e SUDO_USER=root \
    -v "$UPSTREAM_DIR:/work/upstream" \
    -v "$OUTPUT_DIR:/work/out" \
    -v "$BUILD_CONTEXT/build-in-container.sh:/work/build-in-container.sh:ro" \
    switchroot-lite-builder /work/build-in-container.sh "$FLAVOR" "$IMAGE_TYPE" "$WITH_CUDA" "$WITH_TOOLS"
log INFO "Listo: $OUTPUT_DIR/switchroot-lite-noble.7z"
log INFO "Checksum: $OUTPUT_DIR/switchroot-lite-noble.7z.sha256"
log INFO "En el flasheador elige Ubuntu Lite local y selecciona ese .7z; la tarjeta conservará Hekate gestionado por el flasheador."
