#!/bin/bash
# build-ubuntu-lite.sh - Construye imagen Ubuntu DESDE CERO para Nintendo Switch
# Usa Docker para trabajar con EXT4 en un contenedor Linux
#
# Uso: ./build-ubuntu-lite.sh [--size-gib N] [--output FILE] [--help]

set -euo pipefail

readonly SCRIPT_NAME="${0##*/}"
readonly SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Configuración
ROOT_SIZE_GIB=6
OUTPUT_IMAGE="ubuntu-switch-lite.img"
WORK_DIR="./.build-work"
DIST_DIR="./dist"
HEKATE_API="https://api.github.com/repos/CTCaer/hekate/releases/latest"

# Ubuntu Base (rootfs mínimo)
UBUNTU_BASE_URL="https://cdimage.ubuntu.com/ubuntu-base/releases/noble/release"
UBUNTU_BASE_FILE="ubuntu-base-24.04.1-base-arm64.tar.gz"

# Colores
readonly RED='\033[0;31m'
readonly GREEN='\033[0;32m'
readonly YELLOW='\033[1;33m'
readonly BLUE='\033[0;34m'
readonly NC='\033[0m'

log_info() { echo -e "${BLUE}[INFO]${NC} $*"; }
log_success() { echo -e "${GREEN}[OK]${NC} $*"; }
log_warn() { echo -e "${YELLOW}[WARN]${NC} $*"; }
log_error() { echo -e "${RED}[ERROR]${NC} $*" >&2; }

usage() {
    cat <<EOF
Uso: $SCRIPT_NAME [opciones]

Construye una imagen Ubuntu DESDE CERO para Nintendo Switch.
Usa Docker para trabajar con EXT4 en un contenedor Linux.

Opciones:
    --size-gib N        Tamaño de la partición EXT4 en GiB (por defecto: 6)
    --output FILE       Nombre del archivo de imagen (por defecto: ubuntu-switch-lite.img)
    --no-cuda           No instalar CUDA (ahorra ~500 MB)
    --no-gui            No instalar entorno gráfico (ahorra ~800 MB)
    --help              Mostrar esta ayuda

Requisitos:
    - Docker instalado y funcionando
    - Conexión a Internet

Proceso:
    1. Crea rootfs en directorio temporal
    2. Descarga Ubuntu Base arm64
    3. Configura sistema en Docker
    4. Descarga e instala paquetes L4T
    5. Convierte a imagen EXT4
    6. Crea imagen final con particiones

Ejemplo:
    ./build-ubuntu-lite.sh --size-gib 6

EOF
}

# Parsear argumentos
NO_CUDA=0
NO_GUI=0

while [[ $# -gt 0 ]]; do
    case $1 in
        --size-gib)
            ROOT_SIZE_GIB="$2"
            shift 2
            ;;
        --output)
            OUTPUT_IMAGE="$2"
            shift 2
            ;;
        --no-cuda)
            NO_CUDA=1
            shift
            ;;
        --no-gui)
            NO_GUI=1
            shift
            ;;
        --help)
            usage
            exit 0
            ;;
        *)
            log_error "Opción desconocida: $1"
            usage
            exit 1
            ;;
    esac
done

# Verificar macOS
if [[ $(uname -s) != "Darwin" ]]; then
    log_error "Este script solo funciona en macOS"
    exit 1
fi

# Verificar Docker
if ! command -v docker &>/dev/null; then
    log_error "Docker no está instalado"
    log_info "Instalar desde: https://www.docker.com/products/docker-desktop"
    exit 1
fi

if ! docker info &>/dev/null; then
    log_error "Docker no está funcionando"
    log_info "Inicia Docker Desktop"
    exit 1
fi

# Verificar dependencias de Homebrew
check_brew_package() {
    if ! brew list "$1" &>/dev/null; then
        log_error "Falta $1. Instalar con: brew install $1"
        return 1
    fi
}

log_info "Verificando dependencias..."
MISSING=0
check_brew_package sevenzip || MISSING=1
check_brew_package mtools || MISSING=1
check_brew_package jq || MISSING=1

if [[ $MISSING -eq 1 ]]; then
    log_info "Instalar dependencias: brew install sevenzip mtools jq"
    exit 1
fi

# Configurar rutas
MFORMAT=$(brew --prefix mtools)/bin/mformat
MCOPY=$(brew --prefix mtools)/bin/mcopy

# Configurar directorios
mkdir -p "$DIST_DIR"
WORK_DIR=$(mkdir -p "$WORK_DIR" && cd "$WORK_DIR" && pwd)
trap 'cleanup_work' EXIT

cleanup_work() {
    log_info "Limpiando directorio de trabajo..."
    if [[ -n "$WORK_DIR" && -d "$WORK_DIR" ]]; then
        rm -rf "$WORK_DIR"
    fi
}

log_info "Directorio de trabajo: $WORK_DIR"
log_info "Directorio de salida: $DIST_DIR"
log_info "Tamaño de imagen: ${ROOT_SIZE_GIB} GiB"
log_info "Archivo de salida: $DIST_DIR/$OUTPUT_IMAGE"

cd "$WORK_DIR"

# Paso 1: Crear directorio para rootfs
log_info "Paso 1: Creando directorio para rootfs..."
ROOTFS_DIR="$WORK_DIR/rootfs"
mkdir -p "$ROOTFS_DIR"
log_success "Directorio creado"

# Paso 2: Descargar Ubuntu Base arm64
log_info "Paso 2: Descargando Ubuntu Base arm64..."
log_info "URL: $UBUNTU_BASE_URL/$UBUNTU_BASE_FILE"

curl -L -o "$WORK_DIR/ubuntu-base.tar.gz" "$UBUNTU_BASE_URL/$UBUNTU_BASE_FILE"
log_success "Ubuntu Base descargado"

# Paso 3: Extraer Ubuntu Base
log_info "Paso 3: Extrayendo Ubuntu Base..."
tar -xzf "$WORK_DIR/ubuntu-base.tar.gz" -C "$ROOTFS_DIR"
log_success "Ubuntu Base extraído"

# Paso 4: Configurar sistema base usando Docker
log_info "Paso 4: Configurando sistema base con Docker..."
log_info "Esto puede tardar varios minutos..."

# Crear script de configuración
cat > "$WORK_DIR/configure.sh" <<'CONFIGURE'
#!/bin/bash
set -e
export DEBIAN_FRONTEND=noninteractive

# Configurar sources.list para Ubuntu noble
cat > /etc/apt/sources.list <<EOF
deb http://ports.ubuntu.com/ubuntu-ports/ noble main restricted universe multiverse
deb http://ports.ubuntu.com/ubuntu-ports/ noble-updates main restricted universe multiverse
deb http://ports.ubuntu.com/ubuntu-ports/ noble-security main restricted universe multiverse
EOF

# Actualizar e instalar paquetes básicos
apt-get update
apt-get install -y \
    locales \
    systemd \
    systemd-sysv \
    dbus \
    kmod \
    udev \
    netbase \
    iproute2 \
    iputils-ping \
    sudo \
    bash-completion \
    curl \
    wget \
    gnupg2 \
    ca-certificates

# Configurar locale
echo "en_US.UTF-8 UTF-8" > /etc/locale.gen
locale-gen
echo "LANG=en_US.UTF-8" > /etc/default/locale

# Configurar hostname
echo "ubuntu-switch" > /etc/hostname

# Configurar red
cat > /etc/network/interfaces <<EOF
auto lo
iface lo inet loopback

allow-hotplug eth0
iface eth0 inet dhcp
EOF

# Crear usuario root con contraseña vacía
passwd -d root

# Crear usuario switch
useradd -m -s /bin/bash switch
echo "switch ALL=(ALL) NOPASSWD: ALL" > /etc/sudoers.d/switch

# Limpiar
apt-get clean
rm -rf /var/lib/apt/lists/*
CONFIGURE

chmod +x "$WORK_DIR/configure.sh"

# Ejecutar en Docker
docker run --rm --privileged \
    -v "$ROOTFS_DIR:/rootfs" \
    -v "$WORK_DIR/configure.sh:/configure.sh:ro" \
    ubuntu:24.04 bash -c "cp /configure.sh /rootfs/ && chroot /rootfs /configure.sh"

log_success "Sistema base configurado"

# Paso 5: Descargar paquetes L4T de switchroot
log_info "Paso 5: Descargando paquetes L4T de switchroot..."

SWITCHROOT_URL="https://download.switchroot.org/ubuntu-noble"
MANIFEST=$(curl -sS "${SWITCHROOT_URL}/hashes.txt")
LATEST_RELEASE=$(echo "$MANIFEST" | grep "theofficialgman-ubuntu-unity-noble.*\.7z" | head -1 | awk '{print $2}')

log_info "Descargando: $LATEST_RELEASE"
curl -L -o "switchroot.7z" "${SWITCHROOT_URL}/${LATEST_RELEASE}"

log_info "Extrayendo paquetes L4T..."
7zz x -y "switchroot.7z" >/dev/null

# Encontrar paquetes L4T
L4T_PACKAGES_DIR=$(find . -type d -name "l4t-packages" | head -1)
if [[ -z "$L4T_PACKAGES_DIR" ]]; then
    L4T_PACKAGES_DIR=$(find . -name "*.deb" -path "*/nvidia*" | head -1 | xargs dirname)
fi

if [[ -z "$L4T_PACKAGES_DIR" ]]; then
    log_error "No se encontraron paquetes L4T"
    exit 1
fi

log_info "Paquetes L4T encontrados"

# Paso 6: Copiar paquetes L4T al rootfs
log_info "Paso 6: Copiando paquetes L4T al rootfs..."
mkdir -p "$ROOTFS_DIR/tmp/l4t-packages"
cp -r "$L4T_PACKAGES_DIR"/* "$ROOTFS_DIR/tmp/l4t-packages/"
log_success "Paquetes L4T copiados"

# Paso 7: Instalar paquetes L4T usando Docker
log_info "Paso 7: Instalando paquetes L4T..."

cat > "$WORK_DIR/install-l4t.sh" <<'INSTALL_L4T'
#!/bin/bash
set -e
export DEBIAN_FRONTEND=noninteractive

# Añadir repo de switchroot
apt-get update
apt-get install -y apt-transport-https ca-certificates
curl -fsSL https://theofficialgman.github.io/l4t-debs/key.asc | gpg --dearmor -o /etc/apt/trusted.gpg.d/l4t.gpg
echo "deb https://theofficialgman.github.io/l4t-debs/ l4t noble" > /etc/apt/sources.list.d/l4t.list

apt-get update

# Instalar paquetes L4T
cd /tmp/l4t-packages
for deb in *.deb; do
    echo "Instalando: $deb"
    dpkg -i "$deb" || apt-get install -f -y
done

dpkg --configure -a

# Limpiar
apt-get clean
rm -rf /tmp/l4t-packages /var/lib/apt/lists/*
INSTALL_L4T

chmod +x "$WORK_DIR/install-l4t.sh"

docker run --rm --privileged \
    -v "$ROOTFS_DIR:/rootfs" \
    -v "$WORK_DIR/install-l4t.sh:/install-l4t.sh:ro" \
    ubuntu:24.04 bash -c "cp /install-l4t.sh /rootfs/ && chroot /rootfs /install-l4t.sh"

log_success "Paquetes L4T instalados"

# Paso 8: Instalar kernel de switchroot
log_info "Paso 8: Instalando kernel de switchroot..."

KERNEL_DIR=$(find . -type d -name "boot" -path "*/switchroot/*" | head -1)
MODULES_DIR=$(find . -name "modules.tar.gz" | head -1)

if [[ -n "$KERNEL_DIR" ]]; then
    mkdir -p "$ROOTFS_DIR/boot"
    cp -r "$KERNEL_DIR"/* "$ROOTFS_DIR/boot/" 2>/dev/null || true
fi

if [[ -n "$MODULES_DIR" ]]; then
    mkdir -p "$ROOTFS_DIR/lib/modules"
    tar -xzf "$MODULES_DIR" -C "$ROOTFS_DIR/lib/modules/" 2>/dev/null || true
fi

log_success "Kernel instalado"

# Paso 9: Personalización final (CUDA, drivers, tools)
log_info "Paso 9: Personalización final..."

cat > "$WORK_DIR/customize-final.sh" <<CUSTOMIZE
#!/bin/bash
set -e
export DEBIAN_FRONTEND=noninteractive

apt-get update

CUSTOMIZE

# Añadir CUDA si no se omite
if [[ $NO_CUDA -eq 0 ]]; then
    cat >> "$WORK_DIR/customize-final.sh" <<'CUSTOMIZE'
# Instalar clang-18 para CUDA
apt-get install -y clang-18
ln -sf /usr/bin/clang-18 /usr/bin/clang
ln -sf /usr/bin/clang++-18 /usr/bin/clang++
CUSTOMIZE
fi

# Añadir GUI mínima si no se omite
if [[ $NO_GUI -eq 0 ]]; then
    cat >> "$WORK_DIR/customize-final.sh" <<'CUSTOMIZE'
# Window manager ligero
apt-get install -y xorg i3 i3status dmenu xterm
CUSTOMIZE
fi

cat >> "$WORK_DIR/customize-final.sh" <<'CUSTOMIZE'
# Drivers esenciales de Switch
apt-get install -y joycond switch-dock-handler switch-alsa-ucm2

# Herramientas básicas
apt-get install -y git curl wget nano sudo

# Limpieza final
apt-get clean
apt-get autoremove -y
rm -rf /var/lib/apt/lists/* /tmp/* /var/tmp/* /root/.cache/*
CUSTOMIZE

chmod +x "$WORK_DIR/customize-final.sh"

docker run --rm --privileged \
    -v "$ROOTFS_DIR:/rootfs" \
    -v "$WORK_DIR/customize-final.sh:/customize-final.sh:ro" \
    ubuntu:24.04 bash -c "cp /customize-final.sh /rootfs/ && chroot /rootfs /customize-final.sh"

log_success "Personalización completada"

# Paso 10: Convertir rootfs a imagen EXT4
log_info "Paso 10: Convirtiendo rootfs a imagen EXT4..."

ROOT_IMAGE="$WORK_DIR/root.img"
LINUX_SIZE_MIB=$((ROOT_SIZE_GIB * 1024))

# Crear imagen EXT4 vacía
dd if=/dev/zero of="$ROOT_IMAGE" bs=1M count="$LINUX_SIZE_MIB"

# Usar Docker para crear EXT4 y copiar archivos
docker run --rm --privileged \
    -v "$ROOTFS_DIR:/rootfs:ro" \
    -v "$ROOT_IMAGE:/root.img" \
    ubuntu:24.04 bash -c "
        apt-get update && apt-get install -y e2fsprogs
        mkfs.ext4 -F -L ubuntu-root /root.img
        mkdir -p /mnt
        mount /root.img /mnt
        cp -a /rootfs/* /mnt/
        umount /mnt
    "

log_success "Imagen EXT4 creada"

# Paso 11: Crear imagen final con particiones
log_info "Paso 11: Creando imagen final con particiones..."

FAT_SIZE_MIB=2048
TOTAL_SIZE_MIB=$((FAT_SIZE_MIB + LINUX_SIZE_MIB + 2))

FINAL_IMAGE="$WORK_DIR/$OUTPUT_IMAGE"
dd if=/dev/zero of="$FINAL_IMAGE" bs=1M count="$TOTAL_SIZE_MIB"

# Crear tabla de particiones
cat > "$WORK_DIR/fdisk.cmd" <<EOF
o
n
p
1

+${FAT_SIZE_MIB}M
t
c
n
p
2


t
2
83
w
EOF

fdisk "$FINAL_IMAGE" < "$WORK_DIR/fdisk.cmd" 2>/dev/null

# Copiar partición Linux
LINUX_OFFSET=$(fdisk -l "$FINAL_IMAGE" | awk '/img2/{print $2}')
dd if="$ROOT_IMAGE" of="$FINAL_IMAGE" bs=4M seek=$((LINUX_OFFSET * 512 / 4194304)) conv=notrunc

# Crear partición FAT32
FAT_IMAGE="$WORK_DIR/fat.img"
dd if=/dev/zero of="$FAT_IMAGE" bs=1M count="$FAT_SIZE_MIB"
"$MFORMAT" -i "$FAT_IMAGE" -F -v HOS_DATA ::

# Copiar archivos de boot
BOOT_DIR="$WORK_DIR/boot-files"
mkdir -p "$BOOT_DIR"

# Extraer bootloader de switchroot
SWITCHROOT_BOOT=$(find . -type d -name "bootloader" -path "*/switchroot/*" | head -1)
if [[ -n "$SWITCHROOT_BOOT" ]]; then
    cp -r "$SWITCHROOT_BOOT" "$BOOT_DIR/"
fi

SWITCHROOT_CONFIG=$(find . -type d -name "switchroot" | head -1)
if [[ -n "$SWITCHROOT_CONFIG" ]]; then
    cp -r "$SWITCHROOT_CONFIG" "$BOOT_DIR/"
fi

# Descargar Hekate
log_info "Descargando Hekate..."
HEKATE_RELEASE=$(curl -sS "$HEKATE_API")
HEKATE_URL=$(echo "$HEKATE_RELEASE" | jq -r '.assets[] | select(.name | test("hekate_ctcaer.*\\.zip")) | .browser_download_url')
curl -L -o "$WORK_DIR/hekate.zip" "$HEKATE_URL"

7zz x -y "$WORK_DIR/hekate.zip" "-o$WORK_DIR/hekate" >/dev/null
cp -r "$WORK_DIR/hekate/bootloader/." "$BOOT_DIR/bootloader/"

PAYLOAD=$(find "$WORK_DIR/hekate" -name "hekate_ctcaer_*.bin" | head -1)
cp "$PAYLOAD" "$BOOT_DIR/"
cp "$PAYLOAD" "$BOOT_DIR/payload.bin"

# Copiar archivos a FAT32
"$MCOPY" -s -i "$FAT_IMAGE" "$BOOT_DIR"/* ::/

# Copiar FAT32 a la imagen final
dd if="$FAT_IMAGE" of="$FINAL_IMAGE" bs=1M seek=2 conv=notrunc

# Mover imagen a dist/
mv "$FINAL_IMAGE" "$DIST_DIR/$OUTPUT_IMAGE"

log_success "=== Construcción completada ==="
echo ""
echo "Imagen creada DESDE CERO: $DIST_DIR/$OUTPUT_IMAGE"
echo "Tamaño: $(du -h "$DIST_DIR/$OUTPUT_IMAGE" | cut -f1)"
echo ""
echo "Para flashear a microSD:"
echo "  ./flash-sd-on-macos.sh"
echo "  → Seleccionar 'Ya tengo el archivo .img'"
echo "  → Elegir $DIST_DIR/$OUTPUT_IMAGE"
echo ""
