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
- Conexión a Internet, permisos de administrador para grabar la tarjeta y espacio temporal libre equivalente a dos veces su capacidad más 2 GiB. Para una tarjeta nominal de 16 GB, reserva unos 35 GB. Si el instalador descarga la distribución, puedes usar `TMPDIR` para elegir el volumen de trabajo.
- [Homebrew](https://brew.sh/) y las fórmulas siguientes.

```sh
brew install e2fsprogs sevenzip mtools jq
```

| Fórmula | Uso |
| --- | --- |
| `e2fsprogs` | Comprobar EXT4, asignarle una etiqueta y ajustar su tamaño. |
| `sevenzip` | Extraer la distribución y Hekate con `7zz`. |
| `mtools` | Formatear y cargar la partición FAT32. |
| `jq` | Leer los datos de `diskutil` y de la API de GitHub. |

La versión shell usa el Bash incluido en macOS. El instalador original [en Python](flash-sd-on-macos.py) requiere Python 3 y las tres primeras fórmulas. Todas sus importaciones pertenecen a la biblioteca estándar, por lo que [requirements.txt](requirements.txt) solo documenta ese requisito.

## Instalación

1. Inserta la microSD y comprueba que macOS la detecta como compatible.

   ```sh
   ./flash-sd-on-macos.sh --list
   ```

2. Ejecuta el instalador con tu usuario y selecciona **Español**, **English** o **Русский**. En el menú principal puedes preparar una microSD, detectar dispositivos, cambiar el idioma o salir.

   ```sh
   ./flash-sd-on-macos.sh
   ```

   La versión Python ofrece el mismo menú con `python3 flash-sd-on-macos.py`. Ambos instaladores utilizan [installer-messages.tsv](installer-messages.tsv), que debe estar en el mismo directorio.

3. En **Preparar una microSD**, revisa el identificador, nombre, capacidad y tipo de conexión de la tarjeta. Usa **Volver a detectar dispositivos** si acabas de conectar el lector o insertar la tarjeta. Al seleccionar una microSD de 16 GB, el instalador aplica el reparto automático. Para otras capacidades, te pide los tamaños de FAT32 y EXT4 en MiB y muestra los límites de la tarjeta. Pulsa **Enter** en cada campo para usar el valor sugerido. Después elige la distribución y la versión.

   Si ya descargaste la distribución, elige **Ya tengo el archivo .7z** en el menú de versiones y pega su ruta, aunque esté en otro volumen o contenga espacios. Conserva el nombre original para que coincida con la lista oficial de sumas. El instalador verifica y extrae el archivo en una carpeta temporal junto al `.7z`, en ese mismo volumen, y conserva el original. Todavía necesita Internet para consultar las sumas oficiales y descargar Hekate.

4. Revisa el destino y el tamaño de las particiones. Escribe la frase exacta que aparece en pantalla con el identificador real. Por ejemplo, `BORRAR diskN` en español, `ERASE diskN` en inglés o `СТЕРЕТЬ diskN` en ruso. El script pedirá permiso mediante `sudo`, volverá a comprobar el destino y verificará el SHA-256 de toda la tarjeta antes de expulsarla.
5. Inserta la tarjeta en la Switch e inicia Hekate con el método que ya uses en la consola. La tarjeta incluye `payload.bin`. En el menú de Hekate, abre **More Configs** y selecciona la entrada de Linux. Si usaste `--autoboot`, Hekate arrancará Linux automáticamente.

## Opciones

| Opción | Comportamiento |
| --- | --- |
| `--lang es\|en\|ru` | Elige español, inglés o ruso y omite la selección inicial. |
| `--list` | Detecta las tarjetas compatibles sin escribir en ellas. Necesita `jq`. |
| `--autoboot` | Configura Hekate para iniciar Linux automáticamente. |
| `--fat-mib N` | Fija el tamaño de FAT32 en MiB (mínimo 256). Si omites `--linux-mib`, EXT4 ocupa el resto. |
| `--linux-mib N` | Fija el tamaño de EXT4 en MiB (mínimo 4096). Si omites `--fat-mib`, FAT32 ocupa el resto. |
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
