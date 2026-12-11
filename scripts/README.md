# Scripts de construcción de imagen para Nintendo Switch Linux

Scripts para crear una imagen personalizada de Linux con CUDA para Nintendo Switch.

## Flujo de trabajo

Para crear un archivo Lite que puedan consumir los flasheadores de macOS, utiliza `../build-ubuntu-lite.sh` con Docker Desktop activo. El `.7z` resultante contiene el layout Switchroot y los fragmentos EXT4, sin Hekate; `flash-sd-on-macos.sh` y `flash-sd-on-macos.py` integran Hekate al construir la SD. Antes de grabar una tarjeta puedes revisar ese archivo con `verify-lite-archive.sh`, que comprueba el SHA-256 lateral, el layout, los chunks EXT4 y el contenido de la imagen (necesita montar en loop: root en Linux o el contenedor del builder). Los scripts de personalización y captura siguientes son para una instalación que ya arranca en la Switch.

```
┌─────────────────────────────────────────────────────────────────────────┐
│  1. Personalizar (EN la Switch)                                         │
│     sudo ./customize-switch.sh                                          │
│     → Instala CUDA 10.0 + clang-18, drivers, dev tools, GUI mínimo     │
├─────────────────────────────────────────────────────────────────────────┤
│  2. Crear imagen (EN la Switch)                                         │
│     sudo ./create-image.sh                                              │
│     → Genera .img.xz comprimido + checksum + info                       │
├─────────────────────────────────────────────────────────────────────────┤
│  3. Publicar (EN macOS/PC)                                              │
│     ./publish-release.sh --image ./output                               │
│     → Sube a GitHub Releases                                            │
└─────────────────────────────────────────────────────────────────────────┘
```

## Requisitos previos

### En la Nintendo Switch
- switchroot Ubuntu noble instalado y funcionando
- Conexión a Internet (WiFi o USB tethering)
- Al menos 4 GB libres en la partición EXT4
- Acceso root (contraseña por defecto: `switch` o sin contraseña)

### En macOS/PC
- `gh` CLI instalado y autenticado (`brew install gh && gh auth login`)
- Permisos de escritura en el repositorio GitHub

## Scripts

### customize-switch.sh

Personaliza una instalación existente de switchroot Ubuntu noble.

**Qué instala:**
- clang-18 con backend NVPTX para compilación CUDA nativa (sm_53)
- CUDA 10.0 headers y libdevice (extraídos del toolkit oficial)
- Controladores de Nintendo Switch (joycond, dock-handler, audio, joystick)
- Herramientas de desarrollo (git, cmake, python3, build-essential, etc.)
- Entorno gráfico mínimo (X11 + i3 window manager)

**Uso:**
```bash
# Copiar el script a la Switch (vía SCP, USB, etc.)
scp customize-switch.sh switch@192.168.0.17:/tmp/

# Conectar por SSH
ssh switch@192.168.0.17

# Ejecutar
sudo /tmp/customize-switch.sh

# Opcional: omitir GUI o dev tools
sudo /tmp/customize-switch.sh --skip-gui
sudo /tmp/customize-switch.sh --skip-dev
```

**Después de ejecutar:**
- Reiniciar: `sudo reboot`
- Verificar CUDA: `check-cuda`

### create-image.sh

Crea una imagen comprimida de la instalación actual.

**Qué genera:**
- `switchroot-cuda.img.xz` — Imagen comprimida con xz
- `switchroot-cuda.img.xz.sha256` — Suma de verificación
- `switchroot-cuda.info` — Información de la imagen

**Uso:**
```bash
# Crear imagen en /tmp (por defecto)
sudo ./create-image.sh

# Especificar directorio de salida
sudo ./create-image.sh --output /media/usb/images --label mi-switch-v1

# Omitir verificación (más rápido)
sudo ./create-image.sh --no-verify
```

**Tiempo estimado:** 10-20 minutos dependiendo del tamaño y velocidad de la SD.

### publish-release.sh

Sube la imagen a GitHub Releases.

**Uso:**
```bash
# Publicar release (desde macOS/PC)
./publish-release.sh --image ./output

# Con tag y título personalizados
./publish-release.sh --image ./output \
                     --tag v2024.12.08 \
                     --title "Switch Linux CUDA 10.0 - Diciembre 2024"

# Crear como borrador (no publicar inmediatamente)
./publish-release.sh --image ./output --draft

# Marcar como prerelease
./publish-release.sh --image ./output --prerelease
```

## Limitaciones técnicas importantes

### CUDA en Tegra X1

**CUDA 10.0 es el límite absoluto** para Nintendo Switch porque:
- El driver del kernel (L4T R32.3.1) implementa CUDA 10.0 Driver API
- No se puede actualizar sin un nuevo BSP de NVIDIA/switchroot
- sm_53 (Maxwell) fue deprecado en CUDA 11.0+

**Compilación nativa:**
- ✅ clang-18 con backend NVPTX funciona
- ✅ Driver API (`cuModuleLoad`, etc.) funciona
- ⚠️ Runtime API (`<<<>>>`) tiene conflictos con clang/glibc
- ❌ nvcc no está disponible nativamente

**Rendimiento esperado:**
- FP32 FMA: ~468 GFLOPS (99% del teórico)
- SGEMM 1024³: ~80-93 GFLOPS
- Ancho de banda: ~22 GB/s (87% del teórico)

### Alternativas para compilación CUDA

Si necesitas nvcc completo:
1. **Cross-compile en PC/WSL**: Usar `cuda-nvcc-10-0` archivado de NVIDIA
2. **Compilar PTX en PC**: Generar PTX con nvcc, transferir a la Switch
3. **Usar clang-18 nativo**: La vía recomendada para la Switch

Más información: [switch-l4t-gpu](https://github.com/pkia/switch-l4t-gpu)

## Transferir archivos a la Switch

### Por SSH/SCP
```bash
# Desde macOS/PC
scp customize-switch.sh switch@192.168.0.17:/tmp/
scp create-image.sh switch@192.168.0.17:/tmp/
```

### Por USB (si la Switch está en modo RCM)
No aplicable para transferir archivos al sistema Linux.

### Por SD card
1. Copiar scripts a la partición FAT32 (HOS_DATA)
2. Arrancar Linux en la Switch
3. Montar la partición FAT32: `sudo mount /dev/mmcblk0p1 /mnt`
4. Copiar scripts: `cp /mnt/*.sh /tmp/`

### Por red local
```bash
# En la Switch, crear un servidor HTTP simple
cd /tmp && python3 -m http.server 8080

# En macOS/PC, descargar
curl http://192.168.0.17:8080/customize-switch.sh -o customize-switch.sh
```

## Solución de problemas

### "No se encontró la partición FAT32"
Verificar que la instalación de switchroot está completa:
```bash
lsblk
sudo blkid
```

### "Espacio insuficiente"
La creación de imagen necesita 2x el tamaño de la partición EXT4.
Liberar espacio o usar un directorio externo:
```bash
sudo ./create-image.sh --output /media/usb/images
```

### "gh no está autenticado"
```bash
gh auth login
# Seguir las instrucciones
```

### CUDA no funciona después de personalizar
Verificar la instalación:
```bash
check-cuda
python3 -c "import ctypes; cuda=ctypes.CDLL('libcudart.so.10.0'); print('OK')"
```

## Recursos

- [switchroot Wiki](https://wiki.switchroot.org/wiki/linux/l4t-ubuntu-noble-installation-guide)
- [switch-l4t-gpu](https://github.com/pkia/switch-l4t-gpu) — Referencia CUDA en Switch
- [NVIDIA L4T Archive](https://developer.nvidia.com/embedded/jetpack-archive)
- [Hekate](https://github.com/CTCaer/hekate) — Bootloader

## Licencia

Los scripts son de dominio público. Las imágenes generadas contienen software de:
- switchroot (GPL)
- NVIDIA L4T (licencia propietaria)
- Ubuntu/Canonical (GPL/varias)

Consultar las licencias individuales de cada componente.
