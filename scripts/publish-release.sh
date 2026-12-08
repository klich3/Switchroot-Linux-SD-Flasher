#!/bin/bash
# publish-release.sh - Sube la imagen de la Switch a GitHub Releases
# Ejecutar desde macOS (o cualquier sistema con gh CLI)
#
# Uso: ./publish-release.sh --image DIR [--tag TAG] [--draft] [--help]

set -euo pipefail

readonly SCRIPT_NAME="${0##*/}"
readonly SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Opciones
IMAGE_DIR=""
TAG_NAME=""
RELEASE_TITLE=""
DRAFT=0
PRERELEASE=0
REPO=""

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

Sube la imagen de Nintendo Switch Linux a GitHub Releases.

Opciones:
    --image DIR         Directorio con los archivos de imagen (.img.xz, .sha256, .info)
    --tag TAG           Etiqueta del release (por defecto: vYYYY.MM.DD)
    --title TITLE       Título del release (por defecto: "Nintendo Switch Linux CUDA")
    --draft             Crear como borrador (no publicar inmediatamente)
    --prerelease        Marcar como prerelease
    --repo OWNER/REPO   Repositorio destino (por defecto: el repo actual)
    --help              Mostrar esta ayuda

Requisitos:
    - gh CLI instalado y autenticado (gh auth login)
    - Permisos de escritura en el repositorio

Ejemplo:
    ./publish-release.sh --image ./output --tag v2024.12.08 --title "Switch Linux CUDA 10.0"

EOF
}

# Parsear argumentos
while [[ $# -gt 0 ]]; do
    case $1 in
        --image)
            IMAGE_DIR="$2"
            shift 2
            ;;
        --tag)
            TAG_NAME="$2"
            shift 2
            ;;
        --title)
            RELEASE_TITLE="$2"
            shift 2
            ;;
        --draft)
            DRAFT=1
            shift
            ;;
        --prerelease)
            PRERELEASE=1
            shift
            ;;
        --repo)
            REPO="$2"
            shift 2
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

# Validar que gh está instalado
if ! command -v gh &>/dev/null; then
    log_error "gh CLI no está instalado"
    log_info "Instalar con: brew install gh"
    exit 1
fi

# Validar autenticación
if ! gh auth status &>/dev/null; then
    log_error "gh no está autenticado"
    log_info "Ejecutar: gh auth login"
    exit 1
fi

# Validar directorio de imagen
if [[ -z "$IMAGE_DIR" ]]; then
    log_error "Debe especificar --image DIR"
    usage
    exit 1
fi

if [[ ! -d "$IMAGE_DIR" ]]; then
    log_error "El directorio no existe: $IMAGE_DIR"
    exit 1
fi

# Buscar archivos de imagen
IMAGE_XZ=$(find "$IMAGE_DIR" -name "*.img.xz" -type f | head -1)
CHECKSUM_FILE=$(find "$IMAGE_DIR" -name "*.sha256" -type f | head -1)
INFO_FILE=$(find "$IMAGE_DIR" -name "*.info" -type f | head -1)

if [[ -z "$IMAGE_XZ" ]]; then
    log_error "No se encontró archivo .img.xz en $IMAGE_DIR"
    exit 1
fi

if [[ -z "$CHECKSUM_FILE" ]]; then
    log_warn "No se encontró archivo .sha256, se generará uno"
    sha256sum "$IMAGE_XZ" > "${IMAGE_XZ}.sha256"
    CHECKSUM_FILE="${IMAGE_XZ}.sha256"
fi

log_info "Archivos a subir:"
log_info "  Imagen: $(basename "$IMAGE_XZ") ($(du -h "$IMAGE_XZ" | cut -f1))"
log_info "  Checksum: $(basename "$CHECKSUM_FILE")"
[[ -n "$INFO_FILE" ]] && log_info "  Info: $(basename "$INFO_FILE")"

# Determinar repositorio
if [[ -z "$REPO" ]]; then
    REPO=$(gh repo view --json nameWithOwner -q .nameWithOwner 2>/dev/null || true)
    if [[ -z "$REPO" ]]; then
        log_error "No se pudo determinar el repositorio. Use --repo OWNER/REPO"
        exit 1
    fi
fi

log_info "Repositorio: $REPO"

# Generar tag si no se especificó
if [[ -z "$TAG_NAME" ]]; then
    TAG_NAME="v$(date +%Y.%m.%d)"
    log_warn "Tag no especificado, usando: $TAG_NAME"
fi

# Generar título si no se especificó
if [[ -z "$RELEASE_TITLE" ]]; then
    RELEASE_TITLE="Nintendo Switch Linux CUDA"
fi

# Verificar si el release ya existe
if gh release view "$TAG_NAME" --repo "$REPO" &>/dev/null; then
    log_warn "El release $TAG_NAME ya existe"
    read -p "¿Sobrescribir? (s/N) " -n 1 -r
    echo
    if [[ $REPLY =~ ^[Ss]$ ]]; then
        gh release delete "$TAG_NAME" --repo "$REPO" --yes
        log_info "Release anterior eliminado"
    else
        log_info "Operación cancelada"
        exit 0
    fi
fi

# Crear notas del release
NOTES_FILE=$(mktemp)
trap 'rm -f "$NOTES_FILE"' EXIT

cat > "$NOTES_FILE" <<EOF
# Nintendo Switch Linux con CUDA 10.0

Imagen personalizada de switchroot Ubuntu noble para Nintendo Switch con soporte CUDA.

## Características

- **CUDA 10.0** con clang-18 NVPTX para compilación nativa (sm_53)
- **Controladores completos** de Nintendo Switch (Joy-Con, dock, audio)
- **Herramientas de desarrollo** (git, cmake, python3, build-essential)
- **Entorno gráfico mínimo** (X11 + i3 window manager)
- **Optimizado** para Tegra X1 (Maxwell GM20B)

## Requisitos

- Nintendo Switch (qualquier modelo con Tegra X1)
- microSD de 16 GB o más
- Hekate bootloader
- Custom firmware instalado

## Instalación

1. Descomprimir la imagen:
   \`\`\`
   xz -d switchroot-cuda.img.xz
   \`\`\`

2. Flashear a microSD:
   - **macOS**: usar \`flash-sd-on-macos.sh\` de este repositorio
   - **Linux**: \`dd if=switchroot-cuda.img of=/dev/sdX bs=4M status=progress\`
   - **Windows**: usar Balena Etcher o Win32DiskImager

3. Insertar la SD en la Switch y arrancar con Hekate
4. Seleccionar "Linux" en el menú de Hekate

## Verificación CUDA

Después de arrancar, ejecutar en terminal:
\`\`\`
check-cuda
\`\`\`

## Compilación CUDA

Ejemplo de compilación con clang-18:
\`\`\`
clang-18 -target aarch64-linux-gnu \\
         --cuda-gpu-arch=sm_53 \\
         -x cuda \\
         -o programa \\
         programa.cu
\`\`\`

## Notas técnicas

- **CUDA 10.0** es la versión máxima soportada por el driver del kernel (L4T R32.3.1)
- **clang-18** con backend NVPTX permite compilación nativa en la Switch
- **Driver API** es completamente funcional; Runtime API tiene limitaciones conocidas
- Para más detalles técnicos: [switch-l4t-gpu](https://github.com/pkia/switch-l4t-gpu)

## Archivos

- \`.img.xz\` - Imagen comprimida del sistema completo
- \`.sha256\` - Suma de verificación SHA-256
- \`.info\` - Información detallada de la imagen

## Créditos

- [switchroot](https://wiki.switchroot.org/) - Base Ubuntu noble para Switch
- [CTCaer/hekate](https://github.com/CTCaer/hekate) - Bootloader
- [switch-l4t-gpu](https://github.com/pkia/switch-l4t-gpu) - Referencia CUDA en Switch

---
**Verificar la integridad**: \`sha256sum -c switchroot-cuda.img.xz.sha256\`
EOF

# Construir comandos para gh
GH_ARGS=(
    --repo "$REPO"
    --title "$RELEASE_TITLE"
    --notes-file "$NOTES_FILE"
)

[[ $DRAFT -eq 1 ]] && GH_ARGS+=(--draft)
[[ $PRERELEASE -eq 1 ]] && GH_ARGS+=(--prerelease)

# Crear release
log_info "Creando release $TAG_NAME..."
if ! gh release create "$TAG_NAME" "${GH_ARGS[@]}" "$IMAGE_XZ" "$CHECKSUM_FILE" ${INFO_FILE:+"$INFO_FILE"}; then
    log_error "Error creando el release"
    exit 1
fi

log_success "Release creado exitosamente"

# Obtener URL del release
RELEASE_URL=$(gh release view "$TAG_NAME" --repo "$REPO" --json url -q .url)
log_info "URL: $RELEASE_URL"

echo ""
log_success "=== Release publicado ==="
echo ""
echo "Tag: $TAG_NAME"
echo "Título: $RELEASE_TITLE"
echo "URL: $RELEASE_URL"
echo ""
if [[ $DRAFT -eq 1 ]]; then
    log_warn "Este es un borrador. Publícalo manualmente en:"
    echo "  $RELEASE_URL"
else
    echo "Archivos subidos:"
    gh release view "$TAG_NAME" --repo "$REPO" --json assets -q '.assets[].name'
fi
echo ""
