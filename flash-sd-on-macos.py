#!/usr/bin/env python3
"""Switchroot SD installer for macOS. No console-side flashing required."""
import argparse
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

def select_layout(total_size, fat_mib, linux_mib):
    if total_size // SECTOR > MAX_MBR_SECTORS:
        raise RuntimeError(msg("mbr_size"))
    usable_mib = (total_size - FAT_START * SECTOR) // MIB
    if fat_mib is None and linux_mib is None:
        if 14_000_000_000 <= total_size < 17_000_000_000:
            fat_mib = 2048
            linux_mib = usable_mib - fat_mib
            print(msg("layout_16"))
        else:
            print(msg("layout_available", usable_mib))
            fat_mib = read_partition_size("FAT32", MIN_FAT_MIB, usable_mib - MIN_LINUX_MIB, 1024)
            remaining = usable_mib - fat_mib
            linux_mib = read_partition_size("EXT4", MIN_LINUX_MIB, remaining, remaining)
    elif fat_mib is None:
        fat_mib = usable_mib - linux_mib
    elif linux_mib is None:
        linux_mib = usable_mib - fat_mib
    if fat_mib < MIN_FAT_MIB or linux_mib < MIN_LINUX_MIB or fat_mib + linux_mib > usable_mib:
        raise RuntimeError(msg("partition_layout", usable_mib))
    return fat_mib, linux_mib, usable_mib - fat_mib - linux_mib

def show_layout(fat_mib, linux_mib, unused_mib):
    print(f"FAT32: {fat_mib} MiB | EXT4: {linux_mib} MiB")
    if unused_mib > 0:
        print(msg("unallocated", unused_mib))

def run(*args, capture=False):
    args = [str(a) for a in args]
    return subprocess.run(args, check=True, stdout=subprocess.PIPE if capture else None).stdout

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
        action = choose(("install", "devices", "change_language", "exit"), msg)
        if action == "exit":
            return None
        if action == "change_language":
            select_language()
            continue

        while True:
            cards = candidates()
            print(f"\n{msg('device_summary', len(cards))}")
            if not cards:
                print(msg("no_cards"))
            if action == "install":
                options = [card_label(card) for card in cards]
            else:
                for card in cards:
                    print(f"  {card_label(card)}")
                options = []
            rescan_index = len(options)
            options.extend((msg("rescan"), msg("back")))
            selected = choose(range(len(options)), options.__getitem__)
            if selected < rescan_index:
                return cards[selected]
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

def choose_local_archive(official):
    while True:
        try:
            entered = input(msg("local_path")).strip()
        except EOFError:
            cancel()
        if not entered:
            return None

        # Try the literal path before decoding quotes or escapes from a Terminal drop.
        path = pathlib.Path(entered)
        if (not path.is_file() and len(entered) >= 2
                and entered[0] == entered[-1] and entered[0] in ("'", '"')):
            path = pathlib.Path(entered[1:-1])
        if str(path).startswith("~/"):
            path = path.expanduser()
        if not path.is_file() and "\\" in str(path):
            path = pathlib.Path(re.sub(r"\\(.)", r"\1", str(path)))
        if not path.is_file() or not os.access(path, os.R_OK):
            print(msg("local_unreadable"))
        elif path.name not in official:
            print(msg("local_not_listed", path.name))
        else:
            return path.absolute()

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
    with out.open("wb") as dest:
        for part in parts:
            print(msg("merging", part.name), flush=True)
            with part.open("rb") as src:
                shutil.copyfileobj(src, dest, CHUNK)
    with out.open("rb") as f:
        f.seek(1080)
        if f.read(2) != b"\x53\xef":
            raise RuntimeError(msg("ext4_magic"))

def prepare_boot(root, hekate, stage, autoboot):
    for name in ("bootloader", "switchroot"):
        if not (root/name).is_dir():
            raise RuntimeError(msg("missing_component", name))
    shutil.copytree(root/"bootloader", stage/"bootloader")
    shutil.copytree(hekate/"bootloader", stage/"bootloader", dirs_exist_ok=True)
    shutil.copytree(root/"switchroot", stage/"switchroot",
                    ignore=lambda p,n: ["install"] if pathlib.Path(p).name == "switchroot" else [])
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
    # Preserve all distribution keys, but remove any eMMC/explicit device override.
    content = re.sub(r"(?m)^(?:emmc|rootdev)\s*=.*(?:\r?\n|$)", "", content)
    ini.write_text(content)
    config = "[config]\nautoboot=0\nautoboot_list=0\nbootwait=3\n"
    if autoboot:
        # Copy original Linux entry into main launch list; keep original in More Configs.
        config = "[config]\nautoboot=1\nautoboot_list=0\nbootwait=3\n\n" + content
    (stage/"bootloader"/"hekate_ipl.ini").write_text(config)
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
    with out.open("wb") as f:
        f.write(mbr(fat_size//SECTOR, linux_size//SECTOR))
        f.seek(FAT_START * SECTOR)
        for p in (fat, linux):
            with p.open("rb") as src:
                shutil.copyfileobj(src, f, CHUNK)
        f.truncate(total_size)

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
    d = select_card()
    if d is None:
        return
    disk = d["DeviceIdentifier"]
    original = signature(d)
    print()
    fat_mib, linux_mib, unused_mib = select_layout(d["TotalSize"], fat_mib, linux_mib)
    show_layout(fat_mib, linux_mib, unused_mib)
    fat_size = fat_mib * MIB
    linux_size = linux_mib * MIB
    brew = shutil.which("brew")
    if not brew:
        raise RuntimeError(msg("install_brew", "e2fsprogs sevenzip mtools"))
    tools = {}
    for formula, names in [("e2fsprogs",["e2fsck","resize2fs","e2label"]),
                           ("sevenzip",["7zz"]),("mtools",["mformat","mcopy"])]:
        prefix = pathlib.Path(run(brew,"--prefix",formula,capture=True).decode().strip())
        for name in names:
            paths = [prefix/"bin"/name, prefix/"sbin"/name]
            tools[name] = next((str(p) for p in paths if p.is_file()), None)
            if not tools[name]:
                raise RuntimeError(msg("install_deps", "e2fsprogs sevenzip mtools"))
    print(msg("distribution"))
    title, folder, pattern = choose(DISTROS, lambda x:x[0])
    release_url = BASE + folder + "/"
    official = release_checksums(release_url, pattern)
    name, local_archive = choose_archive(official)
    work_parent = local_archive.parent if local_archive is not None else None
    try:
        temporary = tempfile.TemporaryDirectory(prefix="switchroot-", dir=work_parent)
    except OSError as exc:
        raise RuntimeError(msg("temp_failed")) from exc
    with temporary as temp:
        w = pathlib.Path(temp)
        if shutil.disk_usage(w).free < 2 * d["TotalSize"] + 2 * GIB:
            raise RuntimeError(msg("space_required"))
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
        rootdir = w/"distro"; rootdir.mkdir()
        run(tools["7zz"],"x","-y",f"-o{rootdir}",archive)
        archive.unlink()
        root,install = extract_root(rootdir)
        linux = w/"linux.raw"
        merge(install,linux)
        shutil.rmtree(install)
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
        hdir=w/"hekate"; hdir.mkdir()
        run(tools["7zz"],"x","-y",f"-o{hdir}",hz)
        hz.unlink()
        stage=w/"fat-files"; stage.mkdir()
        label=prepare_boot(root,hdir,stage,args.autoboot)
        shutil.rmtree(rootdir)
        shutil.rmtree(hdir)
        fsck(tools["e2fsck"],linux)
        run(tools["e2label"],linux,label)
        # Explicit size in KiB; resize2fs can grow or shrink a regular image.
        run(tools["resize2fs"],linux,f"{linux_size//1024}K")
        with linux.open("r+b") as f: f.truncate(linux_size)
        fsck(tools["e2fsck"],linux)
        fat=w/"fat.raw"
        with fat.open("wb") as f: f.truncate(fat_size)
        run(tools["mformat"],"-i",fat,"-F","-T",str(fat_size//SECTOR),"-H",str(FAT_START),"-v","HOS_DATA","::")
        for p in stage.iterdir():
            run(tools["mcopy"],"-s","-i",fat,p,"::/")
        image=w/"switchroot.img"
        make_image(image,fat,linux,fat_size,linux_size,d["TotalSize"])
        fat.unlink()
        linux.unlink()
        expected=digest(image)
        print()
        print(msg("target", card_label(d)))
        show_layout(fat_mib, linux_mib, unused_mib)
        print(msg("erase_warning"))
        expected_confirmation = f"{msg('erase_word')} {disk}"
        try:
            confirmation = input(msg("confirm", expected_confirmation))
        except EOFError:
            cancel()
        if confirmation != expected_confirmation:
            cancel()
        run("/usr/bin/sudo","-v")
        def recheck():
            current = [x for x in candidates() if x["DeviceIdentifier"]==disk]
            if len(current)!=1 or signature(current[0])!=original:
                raise RuntimeError(msg("card_changed"))
        recheck()
        run("/usr/sbin/diskutil","unmountDisk",disk)
        recheck()
        raw="/dev/r"+disk
        if not stat.S_ISCHR(os.stat(raw).st_mode):
            raise RuntimeError(msg("raw_missing"))
        print(msg("writing"), flush=True)
        run("/usr/bin/sudo","/bin/dd",f"if={image}",f"of={raw}","bs=4m")
        run("/bin/sync")
        print(msg("verifying"), flush=True)
        h=hashlib.sha256()
        # Read through the last sector, including any trailing alignment padding.
        with subprocess.Popen(["/usr/bin/sudo","/bin/dd",f"if={raw}","bs=1m",
                               f"count={(image.stat().st_size+MIB-1)//MIB}"],stdout=subprocess.PIPE) as p:
            for block in iter(lambda:p.stdout.read(CHUNK),b""): h.update(block)
            if p.wait()!=0 or h.hexdigest()!=expected:
                raise RuntimeError(msg("verify_failed"))
        run("/usr/sbin/diskutil","eject",disk)
        print(msg("done"))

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
