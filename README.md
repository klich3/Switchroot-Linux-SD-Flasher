# Switchroot Linux en una microSD desde macOS

[English](README.en.md) · [Русский](README.ru.md)

![Switchroot Linux para Nintendo Switch](image/sw_readme.png)

Prepara una microSD de **16 GB** con Linux para Nintendo Switch directamente desde macOS. El Mac crea las particiones y graba el sistema, así que puedes saltarte **Partition SD Card** y **Flash Linux** en la consola. Hekate se usa después para arrancar Linux.

## Por qué cabe en 16 GB

En la instalación habitual con Hekate, los archivos de instalación descomprimidos ocupan temporalmente espacio en FAT32 mientras la partición de Linux ya tiene su espacio reservado. Si los archivos ocupan unos **7,2 GB** y reservas **16 GB para Linux**, ambas cosas requieren unos **23,2 GB** en la misma tarjeta. El espacio temporal depende de la distribución. [Guías oficiales de Jammy](https://wiki.switchroot.org/wiki/linux/l4t-ubuntu-jammy-installation-guide#installation) y [Noble](https://wiki.switchroot.org/wiki/linux/l4t-ubuntu-noble-installation-guide#installation).

Este instalador guarda los archivos temporales en el **Mac** y escribe en la microSD la imagen final. En una tarjeta nominal de 16 GB reserva automáticamente **2 GiB (2048 MiB) para FAT32** y dedica el resto del espacio utilizable a Linux en EXT4.

Puedes elegir Ubuntu 22.04 Jammy, Kubuntu 24.04 Noble o Ubuntu Unity 24.04 Noble. El instalador puede descargar la distribución o usar un archivo local. En ambos casos comprueba su suma oficial antes de preparar la imagen.

## Requisitos

- macOS y un lector SD nativo o USB, con adaptador de microSD a SD si hace falta. Los lectores USB funcionan cuando macOS identifica la tarjeta como medio extraíble. El menú excluye el almacenamiento interno del Mac y los discos USB que macOS identifica como fijos.
- Una microSD de 16 GB o más. Haz una copia de seguridad antes de continuar. La instalación borra todo su contenido.
- Conexión a Internet, permisos de administrador para grabar la tarjeta y espacio temporal en el volumen de trabajo. El instalador comprueba el espacio necesario en cada etapa según el tamaño del archivo extraído y de las particiones. Si descarga la distribución, puedes usar `TMPDIR` para elegir el volumen de trabajo.
- El instalador comprueba las herramientas de la tabla antes de preparar la imagen e instala las fórmulas que falten. Si Homebrew no está instalado, inicia su instalador oficial, que puede pedir confirmación y permisos de administrador. [Instalación de Homebrew](https://brew.sh/)

También puedes instalar las fórmulas manualmente.

```sh
brew install e2fsprogs sevenzip mtools jq
```

| Fórmula | Uso |
| --- | --- |
| `e2fsprogs` | Comprobar EXT4, asignarle una etiqueta y ajustar su tamaño. |
| `sevenzip` | Extraer la distribución y Hekate con `7zz`. |
| `mtools` | Formatear y cargar la partición FAT32. |
| `jq` | Leer los datos de `diskutil` y de la API de GitHub. |

La versión shell usa el Bash incluido en macOS y aprovecha el `jq` del sistema si está disponible. El instalador [en Python](flash-sd-on-macos.py) requiere Python 3 y las tres primeras fórmulas. Ambos usan [homebrew-deps.sh](homebrew-deps.sh) para comprobar las herramientas. [requirements.txt](requirements.txt) documenta las dependencias.

## Construir imagen Lite para Switch

`build-ubuntu-lite.sh` usa el pipeline L4T de Switchroot para preparar un archivo Lite compatible con los dos flasheadores de macOS. El archivo incluye la configuración de arranque de la distribución y los fragmentos EXT4, pero no Hekate ni `payload.bin`; el flasheador gestiona Hekate al crear la SD.

### Requisitos

Docker Desktop arrancado, Docker Buildx y conexión a Internet.

### Construir la imagen

```sh
./build-ubuntu-lite.sh
```

El script ejecuta los scripts oficiales L4T dentro de Docker, aplica el BSP/kernel/drivers de Switchroot y crea `dist/switchroot-lite-noble.7z` junto a su SHA-256. El artefacto conserva los chunks EXT4 y el layout que buscan los flasheadores del repositorio.

Opciones disponibles:
- `--flavor ubuntu-unity-desktop|kubuntu-desktop` — Base Noble soportada
- `--work-dir DIR` — Checkout temporal del pipeline oficial
- `--output-dir DIR` — Directorio de salida (por defecto: `dist/`)
- `--no-cuda` — Omitir clang-18/lld-18; el runtime/driver CUDA lo aporta el BSP
- `--no-tools` — Omitir herramientas de desarrollo
- `--no-gui` no se admite: el pipeline base oficial actualmente genera flavors de escritorio

### Crear la SD con la imagen personalizada

Ejecuta `./flash-sd-on-macos.sh` o `python3 flash-sd-on-macos.py`, selecciona **Ubuntu Lite local** y proporciona `dist/switchroot-lite-noble.7z`. El instalador verifica el SHA-256 lateral, prepara EXT4, incorpora Hekate a FAT32 y graba la SD. No instales el `.7z` desde Hekate.

### Características de la imagen personalizada

- BSP, kernel, controladores y configuración de arranque proceden del pipeline oficial de Switchroot
- Escritorio reducido a Xorg + i3 y utilidades básicas
- clang-18/lld-18 y herramientas de desarrollo opcionales
- El runtime/driver CUDA depende del BSP publicado por Switchroot; el script no descarga CUDA de Jetson ni reemplaza el driver del sistema

Para más detalles sobre personalización avanzada, consulta [scripts/README.md](scripts/README.md).

## Instalación

1. Inserta la microSD y, si ya tienes `jq`, comprueba que macOS la detecta como compatible. Si falta `jq`, puedes ir directamente al menú interactivo para instalarlo.

   ```sh
   ./flash-sd-on-macos.sh --list
   ```

2. Ejecuta el instalador con tu usuario y selecciona **Español**, **English** o **Русский**. En el menú principal puedes preparar una microSD, detectar dispositivos, cambiar el idioma, continuar un trabajo anterior o salir.

   ```sh
   ./flash-sd-on-macos.sh
   ```

   La versión Python ofrece el mismo menú con `python3 flash-sd-on-macos.py`. Ambos instaladores utilizan [installer-messages.tsv](installer-messages.tsv), que debe estar en el mismo directorio.

3. En **Preparar una microSD**, revisa el identificador, nombre, capacidad y tipo de conexión de la tarjeta. Usa **Volver a detectar dispositivos** si acabas de conectar el lector o insertar la tarjeta. Primero elige la distribución y la versión, o tu archivo `.7z` local. El instalador verifica y extrae Linux antes de preguntar por las particiones, para conocer su tamaño real. Después muestra el mínimo de EXT4 para esa imagen y propone FAT32 más el resto para Linux, con una barra en MB, MiB y porcentajes. En tarjetas de 16 GB aplica un reparto automático que respeta ese mínimo. Para otras capacidades, pulsa **Enter** para aceptar los tamaños sugeridos.

   Si ya descargaste la distribución, elige **Ya tengo el archivo .7z** en el menú de versiones y pega su ruta, aunque esté en otro volumen o contenga espacios. Conserva el nombre original para que coincida con la lista oficial de sumas. El instalador verifica y extrae el archivo en una carpeta temporal junto al `.7z`, en ese mismo volumen, y conserva el original. Todavía necesita Internet para consultar las sumas oficiales y descargar Hekate.

4. Revisa el destino y el tamaño de las particiones. Elige **1. Sí** para borrar esa tarjeta y grabar la imagen, o **2. No** para conservar el trabajo. **Enter** elige **No**. El instalador comprueba el destino, escribe la tabla de particiones y los datos con una barra de porcentaje y, al terminar, te pregunta si quieres leer los datos de la imagen grabados en la tarjeta para verificar su SHA-256 antes de expulsarla.
5. Inserta la tarjeta en la Switch e inicia Hekate con el método que ya uses en la consola. La tarjeta incluye `payload.bin`. En el menú de Hekate, abre **More Configs** y selecciona la entrada de Linux. Si usaste `--autoboot`, Hekate arrancará Linux automáticamente.

## Imagen inicial compacta

**Recomendado: reserva FAT32 para los archivos de arranque y deja el resto de la SD para Linux.** No necesitas crear en el Mac una imagen del tamaño completo de la tarjeta. El instalador conserva el tamaño inicial de EXT4 incluido en la distribución y exige una partición donde quepa completo y crea una imagen con la tabla MBR, FAT32 y ese sistema inicial. El tamaño exacto depende de la distribución: no hay un tamaño inicial fijo válido para todas.

La tabla MBR ya reserva el tamaño final elegido para la partición de Linux. En el primer arranque, [Switchroot amplía el sistema de archivos EXT4](https://gitlab.com/switchroot/kernel/l4t-initramfs/-/blob/master/init) hasta llenar esa partición. Si elegiste dejar espacio sin asignar, ese espacio sigue fuera de la partición. Por ejemplo, FAT32 de 2048 MiB y un sistema inicial de 7420 MiB producen una imagen de 9469 MiB, aunque la SD sea de 128 GB.

La escritura, la barra de progreso y la comprobación SHA-256 cubren únicamente los bytes de la imagen inicial. No se crea ni se verifica un relleno del tamaño de toda la SD. El Mac sigue necesitando espacio para extraer la distribución y montar la imagen; el instalador lo comprueba en cada etapa. También puede reanudar las imágenes anteriores del tamaño completo de la tarjeta.

## Continuar un trabajo anterior

Cuando la imagen está lista, el instalador guarda `checkpoint.json` junto a `switchroot.img`. Si cancelas o falla la grabación, conserva la carpeta y muestra su ruta. Puedes mover esa carpeta a otro sitio para guardarla.

Vuelve a abrir cualquiera de los dos instaladores, elige **Continuar trabajo anterior** y pega o arrastra la carpeta a Terminal. Selecciona una microSD compatible de la misma capacidad. Puedes verificar el SHA-256 de la imagen guardada o saltar esa comprobación. El instalador usa las particiones y ajustes de arranque ya preparados. Cuando continúas desde una carpeta guardada, esa carpeta se conserva.

Durante una preparación nueva, el instalador elimina las copias temporales y los archivos intermedios conforme deja de necesitarlos. Conserva el archivo de distribución original.

## Opciones

| Opción | Comportamiento |
| --- | --- |
| `--lang es\|en\|ru` | Elige español, inglés o ruso y omite la selección inicial. |
| `--list` | Detecta las tarjetas compatibles sin escribir en ellas. Necesita `jq`. |
| `--autoboot` | Configura Hekate para iniciar Linux automáticamente. |
| `--fat-mib N` | Fija el tamaño de FAT32 en MiB (mínimo 256). Si omites `--linux-mib`, EXT4 ocupa el resto. |
| `--linux-mib N` | Fija el tamaño final de EXT4 en MiB (mínimo según la imagen elegida, al menos 4096). Si omites `--fat-mib`, FAT32 ocupa el resto. |
| `--help` | Muestra la ayuda. |

```sh
./flash-sd-on-macos.sh --lang es --autoboot
```

Puedes indicar ambos tamaños para omitir las preguntas de particionado y dejar espacio sin asignar. Este ejemplo usa una tarjeta de 32 GB.

```sh
./flash-sd-on-macos.sh --lang es --fat-mib 12288 --linux-mib 16384
```

Si vas a descargar la distribución y el volumen principal tiene poco espacio, indica un directorio existente en otro volumen.

```sh
TMPDIR="/Volumes/Nombre del volumen" ./flash-sd-on-macos.sh
```

## Cita y fuentes

> “A 16GB SD Card MINIMUM”

— [Switchroot Wiki, *L4T Ubuntu Noble 24.04 Install Guide*](https://wiki.switchroot.org/wiki/linux/l4t-ubuntu-noble-installation-guide)

- Guía de la edición [L4T Ubuntu Jammy 22.04](https://wiki.switchroot.org/wiki/linux/l4t-ubuntu-jammy-installation-guide).
- Descargas oficiales de [Switchroot](https://download.switchroot.org/) y [Hekate](https://github.com/CTCaer/hekate/releases).
