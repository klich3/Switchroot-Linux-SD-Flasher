#!/usr/bin/env python3
"""Switchroot SD installer for macOS. No console-side flashing required."""
import argparse
from contextlib import contextmanager
from functools import lru_cache
import hashlib
import json
import os
import pathlib
import plistlib
import re
import shutil
import stat
import struct
import subprocess
import sys
import tempfile

BASE = "https://download.switchroot.org/"
GIB = 1024**3
MIB = 1024**2
SECTOR = 512
FAT_START = 2048
MIN_FAT_MIB = 256
MIN_LINUX_MIB = 4096
MAX_MBR_SECTORS = 0xffffffff
CHECKPOINT = "checkpoint.json"
CHUNK = 4*MIB
DISTROS = [
    ("Ubuntu 22.04 Jammy", "ubuntu-jammy", r"theofficialgman-ubuntu-jammy-[A-Za-z0-9._-]+\.7z"),
    ("Kubuntu 24.04 Noble", "ubuntu-noble", r"theofficialgman-kubuntu-noble-[A-Za-z0-9._-]+\.7z"),
    ("Ubuntu Unity 24.04 Noble", "ubuntu-noble", r"theofficialgman-ubuntu-unity-noble-[A-Za-z0-9._-]+\.7z"),
]
LANGUAGES = {"es": "Español", "en": "English", "ru": "Русский"}
language = "es"

@lru_cache(maxsize=1)
def message_catalog():
    path = pathlib.Path(__file__).resolve().with_name("installer-messages.tsv")
    with path.open(encoding="utf-8") as file:
        return {key: dict(zip(LANGUAGES, values))
                for key, *values in (line.rstrip("\r\n").split("\t") for line in file)}

def msg(key, *values):
    return message_catalog()[key][language] % values

def cancel():
    print(msg("cancelled"))
    raise SystemExit(0)

def confirm_yes_no(question, default, *values):
    print(msg(question, *values))
    while True:
        print(f" 1. {msg('yes')} | 2. {msg('no')}")
        try:
            answer = input(msg("yes_no_prompt", default) + " ").strip() or default
        except EOFError:
            return False
        if answer in ("1", "2"):
            return answer == "1"
        print(msg("invalid_choice"))

def usage(program):
    print(msg("usage", program))
    print()
    for option, description in (
        ("--lang es|en|ru", "help_lang"),
        ("--list", "help_list"),
        ("--autoboot", "help_autoboot"),
        ("--fat-mib MiB", "help_fat"),
        ("--linux-mib MiB", "help_linux"),
        ("-h, --help", "help_help"),
    ):
        print(f"  {option:<15} {msg(description)}")
    print()
    print(msg("compact_recommendation"))
    print(msg("erase_warning"))

class InstallerArguments(argparse.ArgumentParser):
    def error(self, detail):
        raise RuntimeError(msg("invalid_argument", detail))

def partition_argument(value, option, name, minimum):
    if value is None:
        return None
    try:
        size = int(value)
    except ValueError:
        raise RuntimeError(msg("size_argument", option)) from None
    if size < minimum:
        raise RuntimeError(msg("size_min", name, minimum))
    return size

def read_partition_size(name, minimum, maximum, suggested):
    while True:
        try:
            answer = input(msg("size_prompt", name, minimum, maximum, suggested)).strip()
        except EOFError:
            cancel()
        if not answer:
            return suggested
        if re.fullmatch(r"[0-9]{1,7}", answer):
            size = int(answer)
            if minimum <= size <= maximum:
                return size
        print(msg("size_range", minimum, maximum))

def select_layout(total_size, fat_mib, linux_mib, linux_min_mib=MIN_LINUX_MIB):
    if total_size // SECTOR > MAX_MBR_SECTORS:
        raise RuntimeError(msg("mbr_size"))
    usable_mib = (total_size - FAT_START * SECTOR) // MIB
    if usable_mib < MIN_FAT_MIB + linux_min_mib:
        raise RuntimeError(msg("image_linux_min", linux_min_mib))
    print(msg("compact_recommendation"))
    if fat_mib is None and linux_mib is None:
        if 14_000_000_000 <= total_size < 17_000_000_000:
            fat_mib = min(2048, usable_mib - linux_min_mib)
            linux_mib = usable_mib - fat_mib
            print(msg("layout_16", fat_mib))
        else:
            print(msg("layout_available", usable_mib))
            print(msg("layout_preview"))
            suggested_fat = min(1024, usable_mib - linux_min_mib)
            show_layout(suggested_fat, usable_mib - suggested_fat, 0, linux_min_mib)
            print(msg("layout_remainder", linux_min_mib))
            fat_mib = read_partition_size("FAT32", MIN_FAT_MIB, usable_mib - linux_min_mib, suggested_fat)
            remaining = usable_mib - fat_mib
            print(msg("layout_preview"))
            show_layout(fat_mib, remaining, 0, linux_min_mib)
            linux_mib = read_partition_size("EXT4", linux_min_mib, remaining, remaining)
    elif fat_mib is None:
        fat_mib = usable_mib - linux_mib
    elif linux_mib is None:
        linux_mib = usable_mib - fat_mib
    if linux_mib < linux_min_mib:
        raise RuntimeError(msg("image_linux_min", linux_min_mib))
    if fat_mib < MIN_FAT_MIB or fat_mib + linux_mib > usable_mib:
        raise RuntimeError(msg("partition_layout", usable_mib))
    return fat_mib, linux_mib, usable_mib - fat_mib - linux_mib

def show_layout(fat_mib, linux_mib, unused_mib, linux_min_mib=MIN_LINUX_MIB):
    total = fat_mib + linux_mib + unused_mib
    print(msg("layout_minimums", MIN_FAT_MIB, f"{MIN_FAT_MIB * MIB / 1e6:.2f}",
              linux_min_mib, f"{linux_min_mib * MIB / 1e6:.2f}"))
    print(msg("layout_units"))
    # Reserve a visible cell for small partitions; the numeric percentages are exact.
    fat_end = max(1, min(39 - (unused_mib > 0), (fat_mib * 40 + total // 2) // total))
    linux_end = max(fat_end + 1, min(40 - (unused_mib > 0),
                                   ((fat_mib + linux_mib) * 40 + total // 2) // total))
    print("[" + "F" * fat_end + "E" * (linux_end - fat_end) + "." * (40 - linux_end) + "]")
    for symbol, name, size in (("F", "FAT32", fat_mib), ("E", "EXT4", linux_mib)):
        print(f"  {symbol} {name}: {size * MIB / 1e6:.2f} MB ({size} MiB) | {size * 100 / total:.2f}%")
    if unused_mib > 0:
        print(f"  . {msg('unallocated', unused_mib)} "
              f"| {unused_mib * MIB / 1e6:.2f} MB | {unused_mib * 100 / total:.2f}%")

def run(*args, capture=False):
    args = [str(a) for a in args]
    return subprocess.run(args, check=True, stdout=subprocess.PIPE if capture else None).stdout

def brew_dependencies():
    helper = pathlib.Path(__file__).resolve().with_name("homebrew-deps.sh")
    if not helper.is_file():
        raise RuntimeError(msg("brew_helper_missing"))
    try:
        paths = run("/bin/bash", helper, "partition", language, capture=True)
    except subprocess.CalledProcessError:
        raise SystemExit(1) from None
    names = ("e2fsck", "resize2fs", "e2label", "7zz", "mformat", "mcopy")
    return dict(zip(names, os.fsdecode(paths).rstrip("\n").split("\t")))

def plist(*args):
    return plistlib.loads(run("/usr/sbin/diskutil", *args, capture=True))

def info(disk):
    return plist("info", "-plist", disk)

def sd_allowed(d):
    protocol = str(d.get("BusProtocol", "")).strip().lower()
    native_sd = protocol in {"secure digital", "sd", "sdxc", "sdhc"}
    external_usb = protocol == "usb" and d.get("Internal") is False
    size = d.get("TotalSize", 0)
    return (bool(re.fullmatch(r"disk\d+", str(d.get("DeviceIdentifier", ""))))
            and d.get("WholeDisk") is True
            and (native_sd or external_usb)
            and d.get("RemovableMedia") is True
            and d.get("Writable") is True
            and d.get("VirtualOrPhysical") == "Physical"
            and d.get("OSInternalMedia") is not True
            and d.get("SystemImage") is not True
            and d.get("MountPoint") != "/"
            and d.get("DeviceBlockSize") == SECTOR
            and type(size) is int and size >= 8*GIB and size % SECTOR == 0)

def candidates():
    listing = plist("list", "-plist", "physical")
    result = []
    for item in listing.get("AllDisksAndPartitions", []):
        disk = item.get("DeviceIdentifier", "")
        parts = item.get("Partitions", [])
        if not re.fullmatch(r"disk[0-9]+", disk):
            continue
        if any(re.search(r"apfs|corestorage|raid|apple_hfs", str(p.get("Content", "")), re.I)
               for p in (item, *parts)):
            continue
        try:
            d = info(disk)
            if d.get("DeviceIdentifier") != disk or not sd_allowed(d):
                continue
            for part in parts:
                part_id = part.get("DeviceIdentifier", "")
                if not re.fullmatch(rf"{disk}s[0-9]+", part_id):
                    break
                details = info(part_id)
                if details.get("DeviceIdentifier") != part_id or details.get("MountPoint") == "/":
                    break
            else:
                d["PartitionLayout"] = tuple(
                    tuple(part.get(key) for key in ("DeviceIdentifier", "Content", "DiskUUID", "Size"))
                    for part in parts
                )
                result.append(d)
        except subprocess.CalledProcessError:
            # A device may be disconnected while the inventory is being read.
            continue
    return result

def card_label(d):
    return (f"{d['DeviceIdentifier']} · {d.get('MediaName') or 'SD'} · "
            f"{d['TotalSize']/1e9:.2f} GB · {d['BusProtocol'].strip()}")

def signature(d):
    return tuple(d.get(k) for k in ("DeviceIdentifier", "TotalSize", "MediaName",
                                     "BusProtocol", "DeviceBlockSize", "IORegistryEntryName",
                                     "DeviceTreePath", "MediaUUID", "DiskUUID",
                                     "Internal", "PartitionLayout"))

def choose(items, label):
    for i, item in enumerate(items, 1):
        print(f" {i}. {label(item)}")
    while True:
        try:
            s = input(msg("choose")).strip()
        except EOFError:
            s = ""
        if not s:
            cancel()
        for i, item in enumerate(items, 1):
            if s.lstrip("0") == str(i):
                return item
        print(msg("invalid_choice"))

def select_language():
    global language
    print("\nIdioma / Language / Язык")
    language = choose(list(LANGUAGES), LANGUAGES.__getitem__)

def select_card():
    while True:
        print("\n========================================")
        print(msg("title"))
        print("========================================")
        action = choose(("install", "devices", "change_language", "resume", "exit"), msg)
        if action == "exit":
            return None
        if action == "change_language":
            select_language()
            continue
        checkpoint = choose_resume_directory() if action == "resume" else None
        if action == "resume" and checkpoint is None:
            continue

        while True:
            cards = candidates()
            if checkpoint is not None:
                cards = [card for card in cards if card["TotalSize"] == checkpoint[1]["total_size"]]
            print(f"\n{msg('device_summary', len(cards))}")
            if not cards:
                print(msg("resume_no_card" if checkpoint is not None else "no_cards"))
            if action != "devices":
                options = [card_label(card) for card in cards]
            else:
                for card in cards:
                    print(f"  {card_label(card)}")
                options = []
            rescan_index = len(options)
            options.extend((msg("rescan"), msg("back")))
            selected = choose(range(len(options)), options.__getitem__)
            if selected < rescan_index:
                return cards[selected], checkpoint
            if selected > rescan_index:
                break

def fetch(*args, capture=False):
    return run("/usr/bin/curl", "--fail", "--location", "--retry", "3", "--connect-timeout", "20",
               "--proto", "=https", "--proto-redir", "=https",
               "--user-agent", "Switchroot-SD-macOS/1.0", *args, capture=capture)

def get(url):
    return fetch("--silent", "--show-error", "--max-time", "60", url, capture=True)

def release_checksums(url, pattern):
    try:
        listing = get(url + "hashes.txt").decode("utf-8", "replace")
    except subprocess.CalledProcessError as exc:
        raise RuntimeError(msg("manifest_failed")) from exc
    matches = {}
    for line in listing.splitlines():
        fields = line.split(maxsplit=1)
        if len(fields) != 2:
            continue
        expected, name = fields[0].lower(), fields[1]
        if name.startswith("*"):
            name = name[1:]
        if re.fullmatch(pattern, name) and re.fullmatch(r"[0-9a-f]{40}|[0-9a-f]{64}", expected):
            matches[name] = expected
    if not matches:
        raise RuntimeError(msg("no_checked_releases"))
    return matches

def normalize_path(entered):
    # Try the literal path before decoding quotes or escapes from a Terminal drop.
    path = pathlib.Path(entered)
    if (not path.exists() and len(entered) >= 2
            and entered[0] == entered[-1] and entered[0] in ("'", '"')):
        path = pathlib.Path(entered[1:-1])
    if str(path).startswith("~/"):
        path = path.expanduser()
    if not path.exists() and "\\" in str(path):
        path = pathlib.Path(re.sub(r"\\(.)", r"\1", str(path)))
    return path.absolute()

def choose_local_archive(official):
    while True:
        try:
            entered = input(msg("local_path")).strip()
        except EOFError:
            cancel()
        if not entered:
            return None

        path = normalize_path(entered)
        if not path.is_file() or not os.access(path, os.R_OK):
            print(msg("local_unreadable"))
        elif path.name not in official and not path.name.startswith("switchroot-lite-"):
            print(msg("local_not_listed", path.name))
        else:
            return path

def choose_archive(official):
    names = sorted(official, reverse=True)
    options = names + [msg("local_archive")]
    while True:
        print(msg("release"))
        selected = choose(range(len(options)), options.__getitem__)
        if selected < len(names):
            return names[selected], None
        local = choose_local_archive(official)
        if local is not None:
            return local.name, local

def download(url, path):
    fetch("--output", path, url)

def digest(path, algorithm="sha256"):
    h = hashlib.new(algorithm)
    with open(path, "rb") as f:
        for data in iter(lambda: f.read(CHUNK), b""):
            h.update(data)
    return h.hexdigest()

def verify_archive(path, expected):
    algorithm = "sha1" if len(expected) == 40 else "sha256"
    if digest(path, algorithm) != expected:
        raise RuntimeError(msg("checksum_bad"))
    print(msg("checksum_ok", "SHA-1" if algorithm == "sha1" else "SHA-256"))

def require_space(directory, required, stage):
    if required <= 0:
        return
    try:
        free = shutil.disk_usage(directory).free
    except OSError as exc:
        raise RuntimeError(msg("space_probe", directory)) from exc
    if free < required:
        raise RuntimeError(msg("space_required", msg(stage), directory,
                               (required + MIB - 1) // MIB, free // MIB))

def archive_expanded_size(tool, archive):
    try:
        listing = run(tool, "l", "-slt", "-ba", archive, capture=True)
    except subprocess.CalledProcessError as exc:
        raise RuntimeError(msg("archive_size_failed")) from exc
    size = sum(map(int, re.findall(rb"^Size = ([0-9]+)\r?$", listing, re.M)))
    if size <= 0:
        raise RuntimeError(msg("archive_size_failed"))
    return size

def fsck(tool, path):
    p = subprocess.run([tool, "-f", "-p", str(path)])
    if p.returncode not in (0, 1):
        raise RuntimeError(msg("fsck_failed", p.returncode))

def extract_root(directory):
    installs = list(directory.rglob("switchroot/install"))
    if len(installs) != 1:
        raise RuntimeError(msg("install_dir_layout"))
    return installs[0].parent.parent, installs[0]

def merge(install, out):
    parts = sorted(install.glob("l4t.[0-9][0-9]"))
    if not parts or [p.name for p in parts] != [f"l4t.{i:02d}" for i in range(len(parts))]:
        raise RuntimeError(msg("bad_chunks"))
    if any(part.stat().st_size == 0 for part in parts):
        raise RuntimeError(msg("bad_chunks"))
    print(msg("merging", parts[0].name), flush=True)
    parts[0].replace(out)
    with out.open("ab") as dest:
        for part in parts[1:]:
            require_space(out.parent, part.stat().st_size, "space_merge")
            print(msg("merging", part.name), flush=True)
            with part.open("rb") as src:
                shutil.copyfileobj(src, dest, CHUNK)
            part.unlink()
    with out.open("rb") as f:
        f.seek(1080)
        if f.read(2) != b"\x53\xef":
            raise RuntimeError(msg("ext4_magic"))

def prepare_boot(root, hekate, stage, autoboot, include_hekate=True):
    for name in ("bootloader", "switchroot"):
        if not (root/name).is_dir():
            raise RuntimeError(msg("missing_component", name))
    shutil.copytree(root/"bootloader", stage/"bootloader")
    if include_hekate:
        shutil.copytree(hekate/"bootloader", stage/"bootloader", dirs_exist_ok=True)
    shutil.copytree(root/"switchroot", stage/"switchroot",
                    ignore=lambda p,n: ["install"] if pathlib.Path(p).name == "switchroot" else [])
    if include_hekate:
        payloads = list(hekate.glob("hekate_ctcaer_*.bin"))
        if len(payloads) != 1:
            raise RuntimeError(msg("hekate_payload"))
        shutil.copy2(payloads[0], stage/"payload.bin")
        shutil.copy2(payloads[0], stage/payloads[0].name)
    entries = []
    for ini in (stage/"bootloader"/"ini").glob("*.ini"):
        content = ini.read_text(encoding="utf-8-sig")
        if re.search(r"(?m)^l4t\s*=\s*1\s*$", content):
            entries.append((ini, content))
    if len(entries) != 1:
        raise RuntimeError(msg("l4t_config"))
    ini, content = entries[0]
    labels = re.findall(r"(?m)^id\s*=\s*([^\r\n]+)", content)
    if len(labels) != 1 or not re.fullmatch(r"[A-Za-z0-9_-]{1,16}", labels[0].strip()):
        raise RuntimeError(msg("ext4_label"))
    label = labels[0].strip()
    # Keep Switchroot's distro INI untouched: the caller owns Hekate configuration.
    return label

def mbr(fat_sectors, linux_sectors):
    if FAT_START + fat_sectors + linux_sectors > MAX_MBR_SECTORS:
        raise RuntimeError(msg("mbr_size"))
    data = bytearray(512)
    for i,(ptype,offset,length) in enumerate([(0x0c,FAT_START,fat_sectors),
            (0x83,FAT_START+fat_sectors,linux_sectors)]):
        data[446+16*i:462+16*i] = struct.pack("<B3sB3sII",0,b"\xfe\xff\xff",ptype,
                                                b"\xfe\xff\xff",offset,length)
    data[510:512] = b"\x55\xaa"
    return data

def make_image(out, fat, linux, fat_size, linux_size, total_size):
    # MBR describes the final SD layout; only store the initial filesystem bytes.
    image_size = FAT_START * SECTOR + fat_size + linux.stat().st_size
    if image_size > FAT_START * SECTOR + fat_size + linux_size or image_size > total_size:
        raise RuntimeError(msg("partition_layout", (total_size - FAT_START * SECTOR) // MIB))
    with out.open("wb") as f:
        f.write(mbr(fat_size//SECTOR, linux_size//SECTOR))
        f.seek(FAT_START * SECTOR)
        for p in (fat, linux):
            require_space(out.parent, p.stat().st_size, "space_image")
            with p.open("rb") as src:
                shutil.copyfileobj(src, f, CHUNK)
            p.unlink()
        f.truncate(image_size)

def read_checkpoint(directory):
    with (directory / CHECKPOINT).open(encoding="utf-8") as file:
        details = json.load(file)
    if not isinstance(details, dict) or type(details.get("version")) is not int or details["version"] not in (1, 2):
        raise ValueError("Invalid checkpoint version")
    total_size, fat_mib, linux_mib = (
        details.get(key) for key in ("total_size", "fat_mib", "linux_mib")
    )
    expected = details.get("sha256")
    image = directory / "switchroot.img"
    image_size = details.get("image_size") if details["version"] == 2 else total_size
    if (any(type(value) is not int for value in (total_size, fat_mib, linux_mib))
            or type(image_size) is not int
            or not isinstance(expected, str) or not re.fullmatch(r"[0-9a-f]{64}", expected)
            or total_size < 8 * GIB or total_size % SECTOR or total_size // SECTOR > MAX_MBR_SECTORS
            or fat_mib < MIN_FAT_MIB or linux_mib < MIN_LINUX_MIB
            or FAT_START * SECTOR + (fat_mib + linux_mib) * MIB > total_size
            or (details["version"] == 2 and (
                image_size % MIB
                or not FAT_START * SECTOR + (fat_mib + MIN_LINUX_MIB) * MIB <= image_size
                       <= FAT_START * SECTOR + (fat_mib + linux_mib) * MIB))
            or image_size > total_size
            or not image.is_file() or image.stat().st_size != image_size
            or not os.access(image, os.R_OK)):
        raise ValueError("Invalid checkpoint layout")
    details["image_size"] = image_size
    return details

def choose_resume_directory():
    while True:
        try:
            entered = input(msg("resume_path") + " ").strip()
        except EOFError:
            cancel()
        if not entered:
            return None
        directory = normalize_path(entered)
        try:
            return directory, read_checkpoint(directory)
        except (OSError, ValueError):
            print(msg("checkpoint_invalid"))

def save_checkpoint(directory, total_size, fat_mib, linux_mib, expected):
    details = dict(version=2, total_size=total_size, fat_mib=fat_mib,
                   image_size=(directory / "switchroot.img").stat().st_size,
                   linux_mib=linux_mib, sha256=expected)
    pending = directory / (CHECKPOINT + ".tmp")
    pending.write_text(json.dumps(details) + "\n", encoding="utf-8")
    pending.replace(directory / CHECKPOINT)

@contextmanager
def work_directory(parent):
    try:
        directory = pathlib.Path(tempfile.mkdtemp(prefix="switchroot-", dir=parent))
    except OSError as exc:
        raise RuntimeError(msg("temp_failed")) from exc
    try:
        yield directory
    except BaseException:
        if (directory / CHECKPOINT).is_file():
            print(msg("work_saved", directory))
        else:
            shutil.rmtree(directory)
        raise
    else:
        shutil.rmtree(directory)

def resume_image(directory, details, card):
    fat_mib, linux_mib, expected = (details[key] for key in ("fat_mib", "linux_mib", "sha256"))
    image = directory / "switchroot.img"
    expected_mbr = mbr(fat_mib * MIB // SECTOR, linux_mib * MIB // SECTOR)
    with image.open("rb") as file:
        valid_header = file.read(SECTOR) == expected_mbr
    if not valid_header or image.stat().st_size != details.get("image_size", details["total_size"]):
        raise RuntimeError(msg("checkpoint_invalid"))
    if confirm_yes_no("verify_image_prompt", "1"):
        print(msg("resume_checking", directory), flush=True)
        if digest(image) != expected:
            raise RuntimeError(msg("checkpoint_invalid"))
    flash_image(image, card, fat_mib, linux_mib, expected)

def flash_image(image, card, fat_mib, linux_mib, expected):
    disk = card["DeviceIdentifier"]
    original = signature(card)
    usable_mib = (card["TotalSize"] - FAT_START * SECTOR) // MIB
    print()
    print(msg("target", card_label(card)))
    image_size = image.stat().st_size
    linux_min_mib = MIN_LINUX_MIB
    if image_size < card["TotalSize"]:
        linux_min_mib = max(MIN_LINUX_MIB, (image_size - FAT_START * SECTOR) // MIB - fat_mib)
    show_layout(fat_mib, linux_mib, usable_mib - fat_mib - linux_mib, linux_min_mib)
    if image_size < card["TotalSize"]:
        print(msg("compact_image", image_size // MIB, linux_mib))
    print(msg("erase_warning"))
    writer = pathlib.Path(__file__).resolve().with_name("write-sd.sh")
    if not writer.is_file():
        raise RuntimeError(msg("write_helper_missing"))
    if not confirm_yes_no("confirm_write", "2", disk):
        cancel()

    def recheck():
        current = [item for item in candidates() if item["DeviceIdentifier"] == disk]
        if len(current) != 1 or signature(current[0]) != original:
            raise RuntimeError(msg("card_changed"))

    run("/usr/bin/sudo", "-v")
    recheck()
    run("/usr/sbin/diskutil", "unmountDisk", disk)
    recheck()
    raw = "/dev/r" + disk
    if not stat.S_ISCHR(os.stat(raw).st_mode):
        raise RuntimeError(msg("raw_missing"))
    print(msg("writing", disk), flush=True)
    run("/bin/bash", writer, image, raw, card["TotalSize"])
    print(msg("syncing"), flush=True)
    run("/bin/sync")
    result = "done_unverified"
    if confirm_yes_no("verify_card_prompt", "1"):
        print(msg("verifying"), flush=True)
        h = hashlib.sha256()
        # Compact images cover only the written prefix; legacy images cover the full card.
        with subprocess.Popen(["/usr/bin/sudo", "/bin/dd", f"if={raw}", "bs=1m",
                               f"count={(image_size + MIB - 1) // MIB}"],
                              stdout=subprocess.PIPE) as process:
            for block in iter(lambda: process.stdout.read(CHUNK), b""):
                h.update(block)
            if process.wait() != 0 or h.hexdigest() != expected:
                raise RuntimeError(msg("verify_failed"))
        result = "done"
    run("/usr/sbin/diskutil", "eject", disk)
    print(msg(result))

def main():
    global language
    parser = InstallerArguments(add_help=False, allow_abbrev=False)
    parser.add_argument("--lang")
    language_args, _ = parser.parse_known_args()
    if language_args.lang is not None:
        if language_args.lang not in LANGUAGES:
            raise RuntimeError(msg("invalid_lang"))
        language = language_args.lang
    parser.add_argument("-h", "--help", action="store_true")
    parser.add_argument("--list", action="store_true")
    parser.add_argument("--autoboot", action="store_true")
    parser.add_argument("--fat-mib")
    parser.add_argument("--linux-mib")
    args = parser.parse_args()
    if args.help:
        usage(parser.prog)
        return
    fat_mib = partition_argument(args.fat_mib, "--fat-mib", "FAT32", MIN_FAT_MIB)
    linux_mib = partition_argument(args.linux_mib, "--linux-mib", "EXT4", MIN_LINUX_MIB)
    if sys.platform != "darwin":
        raise RuntimeError(msg("mac_only"))
    if args.list:
        cards = candidates()
        if not cards:
            raise RuntimeError(msg("no_cards"))
        for d in cards:
            print(card_label(d))
        return

    if args.lang is None:
        select_language()
    selection = select_card()
    if selection is None:
        return
    d, checkpoint = selection
    if checkpoint is not None:
        resume_image(*checkpoint, d)
        return
    print()
    tools = brew_dependencies()
    print(msg("distribution"))
    choices = [item[0] for item in DISTROS] + ["Ubuntu Lite local"]
    selected = choose(range(len(choices)), choices.__getitem__)
    local_lite_selected = selected == len(DISTROS)
    if local_lite_selected:
        title, local_archive = "Ubuntu Lite local", choose_local_archive({})
        if local_archive is None:
            return
        if not local_archive.name.startswith("switchroot-lite-"):
            raise RuntimeError("El nombre del archivo Lite debe comenzar por switchroot-lite-")
        release_url = ""
        official = {}
        name = local_archive.name
    else:
        title, folder, pattern = DISTROS[selected]
        release_url = BASE + folder + "/"
        official = release_checksums(release_url, pattern)
        name, local_archive = choose_archive(official)
    # Locally built Lite archives carry a detached checksum beside the archive.
    # They use the same Switchroot install layout but are not in upstream hashes.txt.
    if local_lite_selected:
        checksum_file = local_archive.with_suffix(local_archive.suffix + ".sha256")
        try:
            fields = checksum_file.read_text(encoding="ascii").split()
            if not fields or not re.fullmatch(r"[0-9a-fA-F]{64}", fields[0]):
                raise ValueError("bad checksum file")
            official[name] = fields[0].lower()
        except (OSError, ValueError) as exc:
            raise RuntimeError("El archivo Lite necesita un SHA-256 lateral: "
                               f"{checksum_file}") from exc
    work_parent = local_archive.parent if local_archive is not None else None
    with work_directory(work_parent) as w:
        archive = w/name
        if local_archive is None:
            print(msg("downloading", f"{title} ({name})"), flush=True)
            download(release_url + name, archive)
        else:
            print(msg("using_local", name), flush=True)
            print(msg("work_directory", w), flush=True)
            try:
                run("/bin/cp", "-c", "--", local_archive, archive)
            except subprocess.CalledProcessError as exc:
                raise RuntimeError(msg("local_copy_failed")) from exc
        verify_archive(archive, official[name])
        require_space(w, archive_expanded_size(tools["7zz"], archive), "space_extract")
        rootdir = w/"distro"; rootdir.mkdir()
        run(tools["7zz"],"x","-y",f"-o{rootdir}",archive)
        archive.unlink()
        root,install = extract_root(rootdir)
        linux = w/"linux.raw"
        merge(install,linux)
        shutil.rmtree(install)
        linux_min_mib = max(MIN_LINUX_MIB, (linux.stat().st_size + MIB - 1) // MIB)
        print(msg("selected_image_size", linux_min_mib, f"{linux_min_mib * MIB / 1e6:.2f}"))
        fat_mib, linux_mib, unused_mib = select_layout(d["TotalSize"], fat_mib, linux_mib, linux_min_mib)
        show_layout(fat_mib, linux_mib, unused_mib, linux_min_mib)
        fat_size = fat_mib * MIB
        linux_size = linux_mib * MIB
        hdir = w/"hekate"
        if not local_lite_selected:
            print(msg("downloading", "Hekate"), flush=True)
            release = json.loads(get("https://api.github.com/repos/CTCaer/hekate/releases/latest"))
            assets = [x for x in release["assets"] if re.fullmatch(r"hekate_ctcaer_.*\.zip",x["name"],re.I)]
            if len(assets)!=1:
                raise RuntimeError(msg("hekate_zip"))
            asset = assets[0]
            hz = w/"hekate.zip"
            download(asset["browser_download_url"],hz)
            if asset.get("digest","") and asset["digest"] != "sha256:"+digest(hz):
                raise RuntimeError(msg("hekate_hash"))
            hdir.mkdir()
            run(tools["7zz"],"x","-y",f"-o{hdir}",hz)
            hz.unlink()
        else:
            hdir.mkdir()
        stage=w/"fat-files"; stage.mkdir()
        label=prepare_boot(root,hdir,stage,args.autoboot,include_hekate=not local_lite_selected)
        shutil.rmtree(rootdir)
        shutil.rmtree(hdir)
        fsck(tools["e2fsck"],linux)
        run(tools["e2label"],linux,label)
        # Keep the distribution's initial filesystem. Switchroot grows it on boot.
        initial_mib = min(linux_mib, max(MIN_LINUX_MIB, (linux.stat().st_size + MIB - 1) // MIB))
        initial_size = initial_mib * MIB
        require_space(w, initial_size - linux.stat().st_size, "space_partitions")
        if initial_size != linux.stat().st_size:
            run(tools["resize2fs"], linux, f"{initial_size//1024}K")
        with linux.open("r+b") as f: f.truncate(initial_size)
        fsck(tools["e2fsck"],linux)
        fat=w/"fat.raw"
        require_space(w, fat_size, "space_partitions")
        with fat.open("wb") as f: f.truncate(fat_size)
        run(tools["mformat"],"-i",fat,"-F","-T",str(fat_size//SECTOR),"-H",str(FAT_START),"-v","HOS_DATA","::")
        for p in stage.iterdir():
            run(tools["mcopy"],"-s","-i",fat,p,"::/")
        shutil.rmtree(stage)
        image=w/"switchroot.img"
        make_image(image,fat,linux,fat_size,linux_size,d["TotalSize"])
        print(msg("checkpoint_hashing"), flush=True)
        expected = digest(image)
        save_checkpoint(w, d["TotalSize"], fat_mib, linux_mib, expected)
        flash_image(image, d, fat_mib, linux_mib, expected)

if __name__ == "__main__":
    try:
        message_catalog()
    except OSError:
        print("Missing installer-messages.tsv. Keep it alongside the installer.", file=sys.stderr)
        sys.exit(1)
    try:
        main()
    except (Exception, KeyboardInterrupt) as exc:
        print(msg("error", str(exc) or msg("operation_failed")), file=sys.stderr)
        sys.exit(1)
