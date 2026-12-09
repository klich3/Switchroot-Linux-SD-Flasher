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
- Internet access, administrator privileges to write the card, and temporary space on the working volume. At each stage, the installer checks the space required based on the unpacked archive and partition sizes. When downloading the distribution, set `TMPDIR` to use another volume.
- The installer checks the tools below before building the image and installs any missing formulas. If Homebrew is absent, it launches the official installer, which may ask for confirmation and administrator access. [Homebrew installation](https://brew.sh/)

To install the formulas manually, run the following command.

```sh
brew install e2fsprogs sevenzip mtools jq
```

| Formula | Purpose |
| --- | --- |
| `e2fsprogs` | Check, label, and resize the EXT4 filesystem. |
| `sevenzip` | Extract the distribution and Hekate with `7zz`. |
| `mtools` | Format and populate the FAT32 partition. |
| `jq` | Read data from `diskutil` and the GitHub API. |

The shell installer uses the Bash included with macOS and uses the system `jq` when available. The Python installer requires Python 3 and the first three formulas. Both use the shared dependency checker. [Python installer](flash-sd-on-macos.py) · [homebrew-deps.sh](homebrew-deps.sh) · [requirements.txt](requirements.txt)

## Installation

1. Insert the microSD card and, if `jq` is already available, check that macOS detects the card as compatible. If `jq` is missing, you can go straight to the interactive menu to install it.

   ```sh
   ./flash-sd-on-macos.sh --list
   ```

2. Run the installer as your regular user and select **Español**, **English**, or **Русский**. The main menu lets you prepare a microSD card, scan for devices, change the language, resume previous work, or exit.

   ```sh
   ./flash-sd-on-macos.sh
   ```

   Run `python3 flash-sd-on-macos.py` for the same menu in the Python version. Both installers use [installer-messages.tsv](installer-messages.tsv), which must be in the same directory.

3. In **Prepare a microSD card**, check the card's disk identifier, name, capacity, and connection type. Choose **Scan again** if you just connected the reader or inserted the card. First choose a distribution and release, or your local `.7z` file. The installer verifies and extracts Linux before asking about partitions so it knows the actual image size. It then shows the EXT4 minimum for that image and proposes FAT32 plus the rest for Linux, with a bar in MB, MiB, and percentages. For 16 GB cards it applies an automatic layout that respects this minimum. For other capacities, press **Enter** to accept the suggested sizes.

   If you already downloaded the distribution, choose **I already have the .7z file** in the release menu and paste its path. The path can contain spaces or point to another volume. Keep the original filename so it matches the official checksum list. The installer verifies and extracts the archive in a temporary folder next to the `.7z` on the same volume and preserves the original. It still needs internet access to fetch the official checksums and download Hekate.

4. Check the target and partition sizes. Choose **1. Yes** to erase the selected card and write the image, or **2. No** to keep the prepared work. **Enter** chooses **No**. The installer rechecks the target, writes the partition table and data with a progress bar, then asks whether to read back the written image data and verify its SHA-256 before ejecting it.
5. Insert the card into the Switch and launch Hekate using your usual method. The card includes `payload.bin`. In Hekate, open **More Configs** and select the Linux entry. If you used `--autoboot`, Hekate starts Linux automatically.

## Compact initial image

**Recommended: reserve FAT32 for boot files and give the rest of the SD to Linux.** Your Mac does not need an image the size of the whole card. The installer keeps the distribution's initial EXT4 size and requires a partition large enough to hold it and creates an image containing the MBR, FAT32, and that initial filesystem. The initial size depends on the distribution; there is no fixed size that fits every release.

The MBR already reserves the chosen final Linux partition size. On first boot, [Switchroot expands the EXT4 filesystem](https://gitlab.com/switchroot/kernel/l4t-initramfs/-/blob/master/init) to fill that partition. Any space you chose to leave unallocated remains outside it. For example, 2048 MiB FAT32 and a 7420 MiB initial filesystem produce a 9469 MiB image, even for a 128 GB SD.

Writing, progress, and SHA-256 verification cover only the initial image bytes. No full-card padding file is created or verified. Your Mac still needs space to extract the distribution and assemble the image; the installer checks each stage. Existing full-card images can still be resumed.

## Resume previous work

Once the image is ready, the installer saves `checkpoint.json` alongside `switchroot.img`. If you cancel or writing fails, it keeps the folder and shows its path. You can move the folder elsewhere for safekeeping.

Open either installer, choose **Resume previous work**, then paste or drag the folder into Terminal. Select a compatible microSD card of the same capacity. You can verify the saved image's SHA-256 or skip that check. The installer uses the prepared partitions and boot settings. Resuming from a saved folder keeps that folder intact.

During a new preparation, the installer removes temporary copies and intermediate files as they stop being needed. It preserves the original distribution archive.

## Options

| Option | Behavior |
| --- | --- |
| `--lang es\|en\|ru` | Selects Spanish, English, or Russian and skips the initial language prompt. |
| `--list` | Detects compatible cards without writing to them. Requires `jq`. |
| `--autoboot` | Configures Hekate to start Linux automatically. |
| `--fat-mib N` | Sets the FAT32 size in MiB (minimum 256). If you omit `--linux-mib`, EXT4 takes the remaining space. |
| `--linux-mib N` | Sets the final EXT4 size in MiB (minimum depends on the selected image, at least 4096). If you omit `--fat-mib`, FAT32 takes the remaining space. |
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
