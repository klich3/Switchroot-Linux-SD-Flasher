#!/bin/bash
# customize-switch.sh - Personaliza una instalación switchroot Ubuntu noble en Nintendo Switch
# Ejecutar como root en la Switch (vía SSH o terminal local)
#
# Instala:
#   - clang-18 con backend NVPTX para compilación CUDA nativa (sm_53)
#   - CUDA 10.0 headers y libdevice (extraídos de paquetes archivados)
#   - Controladores de Nintendo Switch (joycond, dock-handler, audio, etc.)
#   - Herramientas de desarrollo completas
#   - Entorno gráfico mínimo (X11 + i3/Sway)
#
# Uso: sudo ./customize-switch.sh [--skip-gui] [--skip-dev] [--help]

set -euo pipefail

readonly SCRIPT_NAME="${0##*/}"
readonly SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
readonly LOG_FILE="/var/log/switch-customize.log"

# Opciones
SKIP_GUI=0
SKIP_DEV=0

# Colores para output
readonly RED='\033[0;31m'
readonly GREEN='\033[0;32m'
readonly YELLOW='\033[1;33m'
readonly BLUE='\033[0;34m'
readonly NC='\033[0m'

log_info() {
    echo -e "${BLUE}[INFO]${NC} $*" | tee -a "$LOG_FILE"
}

log_success() {
    echo -e "${GREEN}[OK]${NC} $*" | tee -a "$LOG_FILE"
}

log_warn() {
    echo -e "${YELLOW}[WARN]${NC} $*" | tee -a "$LOG_FILE"
}

log_error() {
    echo -e "${RED}[ERROR]${NC} $*" | tee -a "$LOG_FILE" >&2
}

usage() {
    cat <<EOF
Uso: $SCRIPT_NAME [opciones]

Personaliza una instalación switchroot Ubuntu noble en Nintendo Switch.

Opciones:
    --skip-gui      No instalar entorno gráfico
    --skip-dev      No instalar herramientas de desarrollo
    --help          Mostrar esta ayuda

Requisitos:
    - Ejecutar como root (sudo)
    - Conexión a Internet
    - switchroot Ubuntu noble instalado y funcionando

Ejemplo:
    sudo ./customize-switch.sh

EOF
}

# Parsear argumentos
while [[ $# -gt 0 ]]; do
    case $1 in
        --skip-gui)
            SKIP_GUI=1
            shift
            ;;
        --skip-dev)
            SKIP_DEV=1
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

# Verificar que es una Switch
if ! grep -q "Nintendo Switch" /proc/device-tree/model 2>/dev/null; then
    log_warn "Esto no parece ser una Nintendo Switch. Continuando de todos modos..."
fi

# Verificar switchroot
if [[ ! -f /etc/switchroot_version.conf ]]; then
    log_error "switchroot no está instalado. Este script requiere switchroot Ubuntu noble."
    exit 1
fi

log_info "Iniciando personalización de Nintendo Switch Linux"
log_info "Log completo: $LOG_FILE"

# Actualizar sistema base
log_info "Actualizando sistema base..."
apt-get update -qq
apt-get upgrade -y -qq

# Instalar dependencias básicas
log_info "Instalando dependencias básicas..."
apt-get install -y -qq \
    curl \
    wget \
    gnupg2 \
    ca-certificates \
    apt-transport-https \
    software-properties-common \
    git \
    jq \
    unzip \
    p7zip-full

# Instalar clang-18 con NVPTX backend para compilación CUDA nativa
log_info "Instalando clang-18 con soporte NVPTX..."
apt-get install -y -qq clang-18 clangd-18 lld-18

# Crear symlinks para clang
update-alternatives --install /usr/bin/clang clang /usr/bin/clang-18 100
update-alternatives --install /usr/bin/clang++ clang++ /usr/bin/clang++-18 100
update-alternatives --install /usr/bin/llc llc /usr/bin/llc-18 100

# Instalar CUDA 10.0 headers y libdevice desde archivos archivados
log_info "Instalando CUDA 10.0 headers y libdevice..."
CUDA_SETUP_DIR="/opt/cuda-10.0-setup"
mkdir -p "$CUDA_SETUP_DIR"
cd "$CUDA_SETUP_DIR"

# Descargar CUDA 10.0 toolkit para x86_64 (solo extraemos headers y libdevice)
CUDA_RUNNER="cuda_10.0.130_410.48_linux"
if [[ ! -f "${CUDA_RUNNER}.run" ]]; then
    wget -q "https://developer.download.nvidia.com/compute/cuda/10.0/Prod/local_installers/${CUDA_RUNNER}.run"
    chmod +x "${CUDA_RUNNER}.run"
fi

# Extraer solo lo necesario para aarch64
./${CUDA_RUNNER}.run --extract="$CUDA_SETUP_DIR/extracted"

# Copiar headers y libdevice a /usr/local/cuda-10.0
mkdir -p /usr/local/cuda-10.0/{include,nvvm/libdevice}
cp -r "$CUDA_SETUP_DIR/extracted/cuda/include"/* /usr/local/cuda-10.0/include/ 2>/dev/null || true
cp -r "$CUDA_SETUP_DIR/extracted/cuda/nvvm/libdevice"/* /usr/local/cuda-10.0/nvvm/libdevice/ 2>/dev/null || true

# Crear symlink
ln -sf /usr/local/cuda-10.0 /usr/local/cuda

# Configurar variables de entorno
cat > /etc/profile.d/cuda.sh <<'EOF'
export PATH=/usr/local/cuda/bin:$PATH
export LD_LIBRARY_PATH=/usr/local/cuda/lib64:$LD_LIBRARY_PATH
export CUDA_HOME=/usr/local/cuda
EOF

# Limpiar
cd /
rm -rf "$CUDA_SETUP_DIR"

# Instalar controladores de Nintendo Switch
log_info "Instalando controladores de Nintendo Switch..."
apt-get install -y -qq \
    nintendo-switch-meta \
    joycond \
    switch-dock-handler \
    switch-alsa-ucm2 \
    switch-joystick-mouse \
    switch-multimedia \
    switch-touch-rules

# Habilitar servicios
systemctl enable joycond 2>/dev/null || true
systemctl enable switch-dock-handler 2>/dev/null || true

# Instalar herramientas de desarrollo (si no se omite)
if [[ $SKIP_DEV -eq 0 ]]; then
    log_info "Instalando herramientas de desarrollo..."
    apt-get install -y -qq \
        build-essential \
        cmake \
        ninja-build \
        pkg-config \
        python3-dev \
        python3-pip \
        python3-venv \
        gdb \
        valgrind \
        strace \
        htop \
        neovim \
        tmux \
        rsync \
        tree \
        file \
        man-db

    # Instalar herramientas Python comunes
    pip3 install --quiet --break-system-packages \
        numpy \
        scipy \
        matplotlib \
        jupyter \
        ipython

    log_success "Herramientas de desarrollo instaladas"
else
    log_info "Omitiendo herramientas de desarrollo"
fi

# Instalar entorno gráfico mínimo (si no se omite)
if [[ $SKIP_GUI -eq 0 ]]; then
    log_info "Instalando entorno gráfico mínimo..."

    # Instalar X11 base
    apt-get install -y -qq \
        xorg \
        xinit \
        xterm \
        x11-xserver-utils \
        x11-utils

    # Instalar window manager ligero (i3)
    apt-get install -y -qq \
        i3 \
        i3status \
        i3lock \
        dmenu \
        rofi \
        picom \
        feh \
        lxappearance

    # Instalar navegador ligero
    apt-get install -y -qq \
        firefox-esr \
        chromium-browser

    # Instalar gestor de archivos
    apt-get install -y -qq \
        pcmanfm \
        thunar

    # Instalar terminal
    apt-get install -y -qq \
        sakura \
        xfce4-terminal

    # Configurar inicio automático de X
    cat > /etc/X11/xinit/xserverrc <<'EOF'
#!/bin/sh
exec /usr/bin/X -nolisten tcp "$@"
EOF

    # Crear script de inicio para usuario switch
    if id -u switch >/dev/null 2>&1; then
        cat > /home/switch/.xinitrc <<'EOF'
#!/bin/sh
# Inicio de i3 window manager
exec i3
EOF
        chmod +x /home/switch/.xinitrc
        chown switch:switch /home/switch/.xinitrc
    fi

    log_success "Entorno gráfico mínimo instalado"
else
    log_info "Omitiendo entorno gráfico"
fi

# Configurar sistema
log_info "Configurando sistema..."

# Optimizar para Switch
cat > /etc/sysctl.d/99-switch.conf <<'EOF'
# Optimizaciones para Nintendo Switch
vm.swappiness=10
vm.vfs_cache_pressure=50
net.core.netdev_max_backlog=5000
EOF

# Configurar zram para mejor uso de RAM
if [[ -f /usr/sbin/zramctl ]]; then
    cat > /etc/systemd/system/zram-swap.service <<'EOF'
[Unit]
Description=Configure zram as swap
After=systemd-modules-load.service
Before=swap.target

[Service]
Type=oneshot
ExecStart=/bin/bash -c 'zramctl /dev/zram0 --algorithm zstd --size 3G && mkswap /dev/zram0 && swapon -p 10 /dev/zram0'
ExecStop=/bin/bash -c 'swapoff /dev/zram0 && zramctl --reset /dev/zram0'
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
EOF
    systemctl enable zram-swap.service 2>/dev/null || true
fi

# Limpiar caché
log_info "Limpiando caché..."
apt-get autoremove -y -qq
apt-get autoclean -y -qq
rm -rf /var/lib/apt/lists/*
rm -rf /tmp/*
rm -rf /var/tmp/*

# Crear script de verificación CUDA
cat > /usr/local/bin/check-cuda <<'EOF'
#!/bin/bash
echo "=== Verificación CUDA en Nintendo Switch ==="
echo ""
echo "GPU: Tegra X1 (Maxwell GM20B, sm_53)"
echo "Driver CUDA: 10.0 (L4T R32.3.1)"
echo "Compilador: clang-18 con backend NVPTX"
echo ""

# Verificar que cudaGetDeviceCount funciona
python3 <<'PYEOF'
import ctypes
try:
    cuda = ctypes.CDLL('libcudart.so.10.0')
    count = ctypes.c_int()
    result = cuda.cudaGetDeviceCount(ctypes.byref(count))
    if result == 0 and count.value > 0:
        print(f"✓ CUDA runtime funcionando: {count.value} dispositivo(s)")
    else:
        print("✗ CUDA runtime no disponible")
except Exception as e:
    print(f"✗ Error cargando CUDA: {e}")
PYEOF

echo ""
echo "Para compilar código CUDA:"
echo "  clang-18 -target aarch64-linux-gnu --cuda-gpu-arch=sm_53 -x cuda tu_archivo.cu"
echo ""
echo "Para más información: https://github.com/pkia/switch-l4t-gpu"
EOF
chmod +x /usr/local/bin/check-cuda

# Crear README con instrucciones
cat > /root/README-CUDA.txt <<'EOF'
=== CUDA en Nintendo Switch ===

Esta instalación incluye soporte para compilación CUDA nativa usando clang-18.

CARACTERÍSTICAS:
- CUDA 10.0 runtime (preinstalado por switchroot)
- CUDA 10.0 headers y libdevice
- clang-18 con backend NVPTX para compilación nativa
- Soporte para sm_53 (Maxwell GM20B)

COMPILACIÓN:
Para compilar código CUDA (.cu):

  clang-18 -target aarch64-linux-gnu \
           --cuda-gpu-arch=sm_53 \
           -x cuda \
           -o programa \
           programa.cu \
           -L/usr/local/cuda/lib64 \
           -lcudart

NOTAS IMPORTANTES:
- Solo Driver API es completamente funcional
- Runtime API (<<<>>>) tiene conflictos conocidos con clang/glibc
- Para PTX avanzado, compila en PC/WSL con nvcc 10.0 y transfiere el PTX

RECURSOS:
- Documentación: https://github.com/pkia/switch-l4t-gpu
- Verificación: check-cuda (ejecutar en terminal)

RENDIMIENTO ESPERADO:
- FP32 FMA: ~468 GFLOPS (99% del teórico)
- SGEMM 1024³: ~80-93 GFLOPS
- Ancho de banda: ~22 GB/s (87% del teórico)
EOF

log_success "Personalización completada"
log_info "Reinicia la Switch para aplicar todos los cambios: sudo reboot"
log_info "Ejecuta 'check-cuda' para verificar la instalación"
