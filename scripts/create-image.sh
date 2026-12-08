#!/bin/bash
# create-image.sh - Crea una imagen comprimida de la instalación actual de switchroot
# Ejecutar como root en la Switch después de personalizar con customize-switch.sh
#
# Uso: sudo ./create-image.sh [--output DIR] [--label NAME] [--no-verify] [--help]

set -euo pipefail

readonly SCRIPT_NAME="${0##*/}"
readonly LOG_FILE="/var/log/switch-create-image.log"

# Opciones con valores por defecto
OUTPUT_DIR="/tmp/switch-image"
IMAGE_LABEL="switchroot-cuda"
VERIFY=1
COMPRESSION_LEVEL=6  # 1-9, 6 es buen balance velocidad/tamaño

# Colores
readonly RED='\033[0;31m'
readonly GREEN='\033[0;32m'
readonly YELLOW='\033[1;33m'
readonly BLUE='\033[0;34m'
readonly NC='\033[0m'

log_info() { echo -e "${BLUE}[INFO]${NC} $*" | tee -a "$LOG_FILE"; }
log_success() { echo -e "${GREEN}[OK]${NC} $*" | tee -a "$LOG_FILE"; }
log_warn() { echo -e "${YELLOW}[WARN]${NC} $*" | tee -a "$LOG_FILE"; }
log_error() { echo -e "${RED}[ERROR]${NC} $*" | tee -a "$LOG_FILE" >&2; }

usage() {
    cat <<EOF
Uso: $SCRIPT_NAME [opciones]

Crea una imagen comprimida de la instalación actual de switchroot.

Opciones:
    --output DIR        Directorio de salida (por defecto: /tmp/switch-image)
    --label NAME        Nombre base de la imagen (por defecto: switchroot-cuda)
    --no-verify         Omitir verificación SHA-256 después de crear la imagen
    --help              Mostrar esta ayuda

La imagen resultante incluye:
    - Partición FAT32 (HOS_DATA) con bootloader y Hekate
    - Partición EXT4 con el sistema Linux personalizado
    - Compresión xz para distribución

Ejemplo:
    sudo ./create-image.sh --output /media/sdcard/images --label mi-switch

EOF
}

# Parsear argumentos
while [[ $# -gt 0 ]]; do
    case $1 in
        --output)
            OUTPUT_DIR="$2"
            shift 2
            ;;
        --label)
            IMAGE_LABEL="$2"
            shift 2
            ;;
        --no-verify)
            VERIFY=0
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

# Verificar root
if [[ $EUID -ne 0 ]]; then
    log_error "Este script debe ejecutarse como root (use sudo)"
    exit 1
fi

# Verificar switchroot
if [[ ! -f /etc/switchroot_version.conf ]]; then
    log_error "switchroot no está instalado"
    exit 1
fi

# Detectar particiones
log_info "Detectando particiones..."
FAT_PART=""
EXT4_PART=""
FAT_LABEL=""
EXT4_LABEL=""

# Buscar particiones de switchroot
for part in /dev/mmcblk?p?; do
    [[ -b "$part" ]] || continue

    # Obtener tipo de filesystem
    fstype=$(blkid -o value -s TYPE "$part" 2>/dev/null || true)
    label=$(blkid -o value -s LABEL "$part" 2>/dev/null || true)

    case "$fstype" in
        vfat|fat32)
            if [[ "$label" == "HOS_DATA" ]]; then
                FAT_PART="$part"
                FAT_LABEL="$label"
                log_info "FAT32 encontrada: $part (LABEL=$label)"
            fi
            ;;
        ext4)
            # Verificar que es la raíz de switchroot
            if mountpoint -q / 2>/dev/null; then
                root_dev=$(findmnt -n -o SOURCE /)
                if [[ "$part" == "$root_dev" ]]; then
                    EXT4_PART="$part"
                    EXT4_LABEL="$label"
                    log_info "EXT4 encontrada: $part (LABEL=$label, montada como /)"
                fi
            fi
            ;;
    esac
done

if [[ -z "$FAT_PART" ]]; then
    log_error "No se encontró la partición FAT32 (HOS_DATA)"
    exit 1
fi

if [[ -z "$EXT4_PART" ]]; then
    log_error "No se encontró la partición EXT4 raíz"
    exit 1
fi

# Obtener tamaños
FAT_SIZE=$(blockdev --getsize64 "$FAT_PART")
EXT4_SIZE=$(blockdev --getsize64 "$EXT4_PART")
FAT_SIZE_MIB=$((FAT_SIZE / 1048576))
EXT4_SIZE_MIB=$((EXT4_SIZE / 1048576))
TOTAL_SIZE_MIB=$((FAT_SIZE_MIB + EXT4_SIZE_MIB + 2))  # +2 MiB para MBR

log_info "Tamaños: FAT32=${FAT_SIZE_MIB}MiB, EXT4=${EXT4_SIZE_MIB}MiB"
log_info "Tamaño total aproximado: ${TOTAL_SIZE_MIB} MiB"

# Verificar espacio disponible
OUTPUT_DIR=$(realpath -m "$OUTPUT_DIR")
mkdir -p "$OUTPUT_DIR"
AVAILABLE_KB=$(df -kP "$OUTPUT_DIR" | awk 'NR==2{print $4}')
REQUIRED_KB=$((TOTAL_SIZE_MIB * 1024 * 2))  # Necesitamos 2x para la imagen + compresión

if (( AVAILABLE_KB < REQUIRED_KB )); then
    log_error "Espacio insuficiente en $OUTPUT_DIR"
    log_error "Disponible: $((AVAILABLE_KB / 1024)) MiB, Necesario: $((REQUIRED_KB / 1024)) MiB"
    exit 1
fi

log_info "Espacio disponible en $OUTPUT_DIR: $((AVAILABLE_KB / 1024)) MiB"

# Crear directorio de trabajo temporal
WORK_DIR=$(mktemp -d -t switch-image.XXXXXXXX)
trap 'rm -rf "$WORK_DIR"' EXIT

IMAGE_RAW="$WORK_DIR/${IMAGE_LABEL}.img"
IMAGE_XZ="$OUTPUT_DIR/${IMAGE_LABEL}.img.xz"
CHECKSUM_FILE="$OUTPUT_DIR/${IMAGE_LABEL}.img.xz.sha256"

# Crear imagen raw
log_info "Creando imagen raw..."
dd if=/dev/zero of="$IMAGE_RAW" bs=1M count="$TOTAL_SIZE_MIB" status=progress

# Crear tabla de particiones MBR
log_info "Creando tabla de particiones MBR..."
FAT_START_SECTOR=2048
SECTOR_SIZE=512
FAT_SECTORS=$((FAT_SIZE / SECTOR_SIZE))
EXT4_SECTORS=$((EXT4_SIZE / SECTOR_SIZE))

# Calcular offsets
FAT_START_BYTE=$((FAT_START_SECTOR * SECTOR_SIZE))
EXT4_START_BYTE=$((FAT_START_BYTE + FAT_SIZE))

# Escribir MBR con fdisk
{
    echo "o"      # Crear tabla MBR
    echo "n"      # Nueva partición
    echo "p"      # Primaria
    echo "1"      # Número 1
    echo ""       # Primer sector (default)
    echo "+${FAT_SIZE_MIB}M"  # Tamaño
    echo "t"      # Cambiar tipo
    echo "c"      # W95 FAT32 (LBA)
    echo "n"      # Nueva partición
    echo "p"      # Primaria
    echo "2"      # Número 2
    echo ""       # Primer sector (default)
    echo ""       # Último sector (default, usa todo el espacio)
    echo "t"      # Cambiar tipo
    echo "2"      # Partición 2
    echo "83"     # Linux
    echo "w"      # Escribir y salir
} | fdisk "$IMAGE_RAW" 2>/dev/null

# Copiar particiones a la imagen
log_info "Copiando partición FAT32..."
dd if="$FAT_PART" of="$IMAGE_RAW" bs=4M seek=1 conv=notrunc status=progress

log_info "Copiando partición EXT4..."
# Calcular offset de la segunda partición
EXT4_OFFSET_SECTORS=$(fdisk -l "$IMAGE_RAW" | awk '/img2/{print $2}')
EXT4_OFFSET_BYTES=$((EXT4_OFFSET_SECTORS * SECTOR_SIZE))
dd if="$EXT4_PART" of="$IMAGE_RAW" bs=4M seek=$((EXT4_OFFSET_BYTES / 4194304)) conv=notrunc status=progress

# Verificar imagen raw
log_info "Verificando imagen raw..."
if ! fdisk -l "$IMAGE_RAW" >/dev/null 2>&1; then
    log_error "La imagen raw no es válida"
    exit 1
fi

# Comprimir con xz
log_info "Comprimiendo imagen con xz (nivel $COMPRESSION_LEVEL)..."
log_info "Esto puede tardar varios minutos..."
xz -${COMPRESSION_LEVEL} -T 0 -v "$IMAGE_RAW"
mv "${IMAGE_RAW}.xz" "$IMAGE_XZ"

IMAGE_XZ_SIZE=$(stat -c%s "$IMAGE_XZ")
log_success "Imagen comprimida: $IMAGE_XZ"
log_info "Tamaño: $(numfmt --to=iec "$IMAGE_XZ_SIZE")"

# Calcular checksum
log_info "Calculando SHA-256..."
sha256sum "$IMAGE_XZ" > "$CHECKSUM_FILE"
log_success "Checksum: $CHECKSUM_FILE"

# Verificar si se solicitó
if [[ $VERIFY -eq 1 ]]; then
    log_info "Verificando integridad..."
    if sha256sum -c "$CHECKSUM_FILE" >/dev/null 2>&1; then
        log_success "Verificación SHA-256: OK"
    else
        log_error "Verificación SHA-256: FALLÓ"
        exit 1
    fi
fi

# Crear archivo de información
INFO_FILE="$OUTPUT_DIR/${IMAGE_LABEL}.info"
cat > "$INFO_FILE" <<EOF
=== Nintendo Switch Linux Image ===
Fecha: $(date -u +"%Y-%m-%d %H:%M:%S UTC")
Etiqueta: $IMAGE_LABEL
switchroot: $(cat /etc/switchroot_version.conf 2>/dev/null || echo "desconocido")
Kernel: $(uname -r)
L4T: $(cat /etc/nv_tegra_release 2>/dev/null | head -1 || echo "desconocido")

Particiones:
  FAT32: ${FAT_SIZE_MIB} MiB (LABEL=$FAT_LABEL)
  EXT4:  ${EXT4_SIZE_MIB} MiB (LABEL=$EXT4_LABEL)

Tamaños:
  Imagen comprimida: $(numfmt --to=iec "$IMAGE_XZ_SIZE")
  SHA-256: $(cut -d' ' -f1 "$CHECKSUM_FILE")

Instrucciones:
  1. Descomprimir: xz -d ${IMAGE_LABEL}.img.xz
  2. Flashear a SD: usar flash-sd-on-macos.sh o dd if=${IMAGE_LABEL}.img of=/dev/sdX bs=4M
  3. Insertar SD en Switch y arrancar con Hekate

Personalización incluida:
  - CUDA 10.0 con clang-18 NVPTX
  - Controladores de Nintendo Switch
  - Herramientas de desarrollo
  - Entorno gráfico mínimo (i3)

Generado por: create-image.sh
EOF

log_success "Información guardada: $INFO_FILE"

# Resumen final
echo ""
log_success "=== Imagen creada exitosamente ==="
echo ""
echo "Archivos generados:"
echo "  $IMAGE_XZ"
echo "  $CHECKSUM_FILE"
echo "  $INFO_FILE"
echo ""
echo "Tamaño: $(numfmt --to=iec "$IMAGE_XZ_SIZE")"
echo ""
echo "Para distribuir:"
echo "  1. Copiar los 3 archivos a tu PC"
echo "  2. Usar publish-release.sh para subir a GitHub"
echo ""
