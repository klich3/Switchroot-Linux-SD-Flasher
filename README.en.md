# Switchroot Linux on a microSD card from macOS

[Español](README.md) · [Русский](README.ru.md)

![Switchroot Linux for Nintendo Switch](image/sw_readme.png)

Prepare a **16 GB** microSD card with Linux for the Nintendo Switch directly from macOS. Your Mac partitions the card and writes the system, so you can skip **Partition SD Card** and **Flash Linux** on the console. Use Hekate afterward to boot Linux.

## Why it fits on a 16 GB card

The standard Hekate installation stores the extracted installer files temporarily on FAT32 while the Linux partition already has space reserved. If those files take up about **7.2 GB** and you reserve **16 GB for Linux**, you need about **23.2 GB** on the same card. The amount of temporary space varies by distribution. [Official Jammy guide](https://wiki.switchroot.org/wiki/linux/l4t-ubuntu-jammy-installation-guide#installation) · [Official Noble guide](https://wiki.switchroot.org/wiki/linux/l4t-ubuntu-noble-installation-guide#installation)

This installer keeps temporary files on your **Mac** and writes the finished image to the microSD card. On a nominal 16 GB card it automatically allocates **2 GiB (2048 MiB) to FAT32** and uses the remaining usable space for Linux on EXT4.

Choose Ubuntu 22.04 Jammy, Kubuntu 24.04 Noble, or Ubuntu Unity 24.04 Noble. The installer can download the distribution or use a local archive. It verifies the official checksum in either case before building the image.

## Requirements

- macOS and a native or USB SD card reader. Use a microSD-to-SD adapter if needed. USB readers work when macOS reports the card as removable media. The menu excludes internal Mac storage and USB drives that macOS reports as fixed.
- A microSD card of 16 GB or larger. Back it up first. Installation erases everything on the card.
- Internet access, administrator privileges to write the card, and free temporary space equal to twice the card capacity plus 2 GiB. Allow about 35 GB for a nominal 16 GB card. When downloading the distribution, set `TMPDIR` to use another volume.
- [Homebrew](https://brew.sh/) and the formulas below.

```sh
brew install e2fsprogs sevenzip mtools jq
```

| Formula | Purpose |
| --- | --- |
| `e2fsprogs` | Check, label, and resize the EXT4 filesystem. |
| `sevenzip` | Extract the distribution and Hekate with `7zz`. |
| `mtools` | Format and populate the FAT32 partition. |
| `jq` | Read data from `diskutil` and the GitHub API. |

The shell installer uses the Bash included with macOS. The original Python installer requires Python 3 and the first three Homebrew formulas. It uses only Python's standard library. [Python installer](flash-sd-on-macos.py) · [requirements.txt](requirements.txt)

## Installation

1. Insert the microSD card and check that macOS detects it as compatible.

   ```sh
   ./flash-sd-on-macos.sh --list
   ```

2. Run the installer as your regular user and select **Español**, **English**, or **Русский**. The main menu lets you prepare a microSD card, scan for devices, change the language, or exit.

   ```sh
   ./flash-sd-on-macos.sh
   ```

   Run `python3 flash-sd-on-macos.py` for the same menu in the Python version. Both installers use [installer-messages.tsv](installer-messages.tsv), which must be in the same directory.

3. In **Prepare a microSD card**, check the card's disk identifier, name, capacity, and connection type. Choose **Scan again** if you just connected the reader or inserted the card. When you select a 16 GB card, the installer applies the automatic layout. For other capacities, it asks for the FAT32 and EXT4 sizes in MiB and shows the card's limits. Press **Enter** at each prompt to accept the suggested value. Then choose a distribution and release.

   If you already downloaded the distribution, choose **I already have the .7z file** in the release menu and paste its path. The path can contain spaces or point to another volume. Keep the original filename so it matches the official checksum list. The installer verifies and extracts the archive in a temporary folder next to the `.7z` on the same volume and preserves the original. It still needs internet access to fetch the official checksums and download Hekate.

4. Check the target and partition sizes. Type the exact confirmation phrase shown with your actual disk identifier. For example, `ERASE diskN` in English, `BORRAR diskN` in Spanish, or `СТЕРЕТЬ diskN` in Russian. The script requests administrator access through `sudo`, rechecks the target, and verifies the entire card's SHA-256 checksum before ejecting it.
5. Insert the card into the Switch and launch Hekate using your usual method. The card includes `payload.bin`. In Hekate, open **More Configs** and select the Linux entry. If you used `--autoboot`, Hekate starts Linux automatically.

## Options

| Option | Behavior |
| --- | --- |
| `--lang es\|en\|ru` | Selects Spanish, English, or Russian and skips the initial language prompt. |
| `--list` | Detects compatible cards without writing to them. Requires `jq`. |
| `--autoboot` | Configures Hekate to start Linux automatically. |
| `--fat-mib N` | Sets the FAT32 size in MiB (minimum 256). If you omit `--linux-mib`, EXT4 takes the remaining space. |
| `--linux-mib N` | Sets the EXT4 size in MiB (minimum 4096). If you omit `--fat-mib`, FAT32 takes the remaining space. |
| `--help` | Shows usage information. |

```sh
./flash-sd-on-macos.sh --lang en --autoboot
```

Specify both sizes to skip the partition size prompts and leave unallocated space. This example uses a 32 GB card.

```sh
./flash-sd-on-macos.sh --lang en --fat-mib 12288 --linux-mib 16384
```

If you are downloading the distribution and your main volume is short on space, specify an existing directory on another volume.

```sh
TMPDIR="/Volumes/Volume Name" ./flash-sd-on-macos.sh
```

## Quote and sources

> “A 16GB SD Card MINIMUM”

— [Switchroot Wiki, *L4T Ubuntu Noble 24.04 Install Guide*](https://wiki.switchroot.org/wiki/linux/l4t-ubuntu-noble-installation-guide)

- [L4T Ubuntu Jammy 22.04 Install Guide](https://wiki.switchroot.org/wiki/linux/l4t-ubuntu-jammy-installation-guide)
- [Official Switchroot downloads](https://download.switchroot.org/) · [Hekate releases](https://github.com/CTCaer/hekate/releases)
