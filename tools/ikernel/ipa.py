# SPDX-License-Identifier: GPL-3.0-or-later
"""Stage a local unencrypted IPA in an ikernel root and print its launch JSON."""

import argparse
import json
import os
from pathlib import Path, PurePosixPath
import plistlib
import shutil
import stat
import sys
from tempfile import TemporaryDirectory
from uuid import uuid4
from zipfile import BadZipFile, ZipFile

sys.path.insert(0, str(Path(__file__).resolve().parents[2]))
from tools.ipa import application, arm64, host_id

BUNDLES = PurePosixPath("/private/var/containers/Bundle/Application")
DATA = PurePosixPath("/private/var/mobile/Containers/Data/Application")
METADATA = ".com.apple.mobile_container_manager.metadata.plist"


def container_for(parent, identifier):
    for metadata in sorted(parent.glob(f"*/{METADATA}")):
        if plistlib.loads(metadata.read_bytes()).get("MCMMetadataIdentifier") == identifier:
            return metadata.parent.name
    return None


def create_container(parent, identifier, content_class, populate):
    parent.mkdir(parents=True, exist_ok=True)
    name = str(uuid4()).upper()
    with TemporaryDirectory(dir=parent) as staging:
        source = Path(staging)
        populate(source)
        metadata = {
            "MCMMetadataIdentifier": identifier,
            "MCMMetadataUUID": name,
            "MCMMetadataContentClass": content_class,
            "MCMMetadataSchemaVersion": 1,
        }
        if content_class == 1:
            # Same bundle ownership and installation metadata as fwprep.
            metadata.update({
                "MCMMetadataActiveDPClass": -1,
                "MCMMetadataCreator": "com.apple.mobile.installd",
                "MCMMetadataInfo": {"com.apple.MobileInstallation.ContentProtectionClass": -1},
                "MCMMetadataOwnership": {"gid": 33, "mode": "u+rwx,g+rx,o+rx", "uid": 33, "version": 1},
                "MCMMetadataVersion": 11,
            })
        (source / METADATA).write_bytes(plistlib.dumps(metadata, fmt=plistlib.FMT_BINARY))
        source.chmod(0o755)
        source.rename(parent / name)
    return name


def bundle_members(archive, prefix):
    for member in archive.infolist():
        if not member.filename.startswith(prefix):
            continue
        relative = PurePosixPath(member.filename[len(prefix):])
        if relative.is_absolute() or ".." in relative.parts:
            raise ValueError(f"Invalid IPA member {member.filename}")
        yield member, relative


def bundle_matches(archive, prefix, directory, executable):
    paths = set()
    for member, relative in bundle_members(archive, prefix):
        paths.add(relative)
        paths.update(relative.parents)
        target = directory / relative
        mode = member.external_attr >> 16
        if member.is_dir():
            if target.is_symlink() or not target.is_dir():
                return False
        elif stat.S_ISLNK(mode):
            if not target.is_symlink() or target.readlink() != Path(archive.read(member).decode()):
                return False
        else:
            if target.is_symlink() or not target.is_file():
                return False
            current = target.stat()
            if current.st_size != member.file_size:
                return False
            executable_mode = bool(mode & 0o111 or relative == PurePosixPath(executable))
            if bool(current.st_mode & 0o111) != executable_mode:
                return False
            with archive.open(member) as source, target.open("rb") as existing:
                for chunk in iter(lambda: source.read(1024 * 1024), b""):
                    if existing.read(len(chunk)) != chunk:
                        return False
    return all(path.relative_to(directory) in paths for path in directory.rglob("*"))


def unpack(archive, prefix, directory, executable):
    links = []
    for member, relative in bundle_members(archive, prefix):
        target = directory / relative
        if member.is_dir():
            target.mkdir(parents=True, exist_ok=True)
            continue
        target.parent.mkdir(parents=True, exist_ok=True)
        mode = member.external_attr >> 16
        if stat.S_ISLNK(mode):
            link = archive.read(member).decode()
            if Path(link).is_absolute() or not (target.parent / link).resolve().is_relative_to(directory.resolve()):
                raise ValueError(f"IPA link leaves the bundle: {member.filename}")
            links.append((target, link))
            continue
        with archive.open(member) as source, target.open("wb") as output:
            shutil.copyfileobj(source, output)
        target.chmod(0o755 if mode & 0o111 or relative == PurePosixPath(executable) else 0o644)
    # The mobile guest must be able to traverse the installed bundle regardless of host umask.
    for folder, _, _ in os.walk(directory):
        os.chmod(folder, 0o755)
    for target, link in links:
        target.symlink_to(link)


def merge_scene_domains(info_path):
    domains = plistlib.loads(info_path.read_bytes())
    return isinstance(domains.get("BSServiceDomains"), dict)

def stage(root, ipa, data_root=None, allow_arm64e=False, merge_scene=False):
    bundles = root / BUNDLES.relative_to("/")
    data = (data_root or root) / DATA.relative_to("/")
    with ZipFile(ipa) as archive:
        prefix, info = application(archive)
        host_id(info)
        identifier = info["CFBundleIdentifier"]
        executable = info.get("CFBundleExecutable")
        if not isinstance(executable, str) or not executable or "/" in executable or executable in (".", ".."):
            raise ValueError("Invalid CFBundleExecutable")
        arm64(archive.read(prefix + executable), executable, allow_arm64e=allow_arm64e)
        app = PurePosixPath(prefix).name
        bundle = container_for(bundles, identifier)
        if bundle is None:
            def populate(directory):
                unpack(archive, prefix, directory / app, executable)
            bundle = create_container(bundles, identifier, 1, populate)
        else:
            installed = bundles / bundle / app
            if not bundle_matches(archive, prefix, installed, executable):
                raise ValueError(f"Different bundle already installed in {installed}; stage in a separate root")

    def create_data(directory):
        for relative in ("Documents", "Library/Caches", "Library/Preferences", "tmp"):
            (directory / relative).mkdir(parents=True)

    home_id = container_for(data, identifier) or create_container(data, identifier, 2, create_data)
    home = str(DATA / home_id)
    info_path = root / BUNDLES.relative_to("/") / bundle / app / "Info.plist"
    merged = merge_scene and info_path.is_file() and merge_scene_domains(info_path)
    return {
        "app": str(BUNDLES / bundle / app / executable),
        "scene_domains_merged": merged,
        "bundle_id": identifier,
        "env": {"HOME": home, "CFFIXED_USER_HOME": home, "TMPDIR": f"{home}/tmp/"},
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("root", type=Path, help="local ikernel root")
    parser.add_argument("ipa", type=Path, help="local IPA")
    parser.add_argument("--data-root", type=Path, help="separate local staging root for Data")
    parser.add_argument("--allow-arm64e", action="store_true", help="allow arm64e-only system applications")
    parser.add_argument("--merge-scene-domains", action="store_true", help="merge RuntimeSceneHost into an app BSServiceDomains plist")
    args = parser.parse_args()
    if not args.root.is_dir():
        parser.error("root must be an existing directory")
    try:
        print(json.dumps(stage(args.root, args.ipa, args.data_root, args.allow_arm64e, args.merge_scene_domains)))
    except (BadZipFile, KeyError, OSError, ValueError) as error:
        parser.exit(1, f"{error}\n")


if __name__ == "__main__":
    main()
