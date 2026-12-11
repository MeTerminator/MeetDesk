"""Build a per-machine x64 MSI from a MeetDesk Windows distribution ZIP."""
import argparse
import hashlib
from pathlib import Path, PurePosixPath
import re
import shutil
import subprocess
import tempfile
import uuid
import xml.etree.ElementTree as xml
from zipfile import ZipFile

import pefile


# Stable across upgrades of the x64 client.
UPGRADE_CODE = uuid.UUID("331bee89-85c7-4bd9-9ab3-e76ef3c81bfc")


def guid(name):
    return str(uuid.uuid5(UPGRADE_CODE, name)).upper()


def identifier(prefix, path):
    return prefix + hashlib.sha256(str(path).casefold().encode()).hexdigest()[:32]


def file_version(source):
    with pefile.PE(str(source), fast_load=True) as image:
        image.parse_data_directories(directories=[pefile.DIRECTORY_ENTRY["IMAGE_DIRECTORY_ENTRY_RESOURCE"]])
        for info in getattr(image, "VS_FIXEDFILEINFO", []):
            high, low = info.FileVersionMS, info.FileVersionLS
            return f"{high >> 16}.{high & 65535}.{low >> 16}.{low & 65535}"


def build(archive, version, output):
    wix = xml.Element("Wix", xmlns="http://schemas.microsoft.com/wix/2006/wi")
    product = xml.SubElement(wix, "Product", Id=guid("product/" + version),
                             Name="MeetDesk", Version=version, Language="1033",
                             Manufacturer="MeetDesk", UpgradeCode=str(UPGRADE_CODE).upper())
    xml.SubElement(product, "Package", InstallerVersion="500", Compressed="yes",
                   InstallScope="perMachine")
    xml.SubElement(product, "MajorUpgrade", DowngradeErrorMessage="A newer version of MeetDesk is installed.")
    xml.SubElement(product, "Media", Id="1", Cabinet="client.cab", EmbedCab="yes")
    actions = xml.SubElement(product, "InstallExecuteSequence")
    uninstall = 'Installed AND REMOVE~="ALL" AND NOT UPGRADINGPRODUCTCODE'

    def schedule(name, condition, **position):
        xml.SubElement(actions, "Custom", Action=name, **position).text = condition

    for name, mode, impersonate in (("ChooseUserData", "immediate", "yes"),
                                    ("StopClients", "deferred", "no"),
                                    ("MigrateStartup", "commit", "yes"),
                                    ("RemoveLogonTask", "commit", "no"),
                                    ("StartInstalledService", "commit", "no"),
                                    ("RemoveUserData", "commit", "yes")):
        xml.SubElement(product, "CustomAction", Id=name, BinaryKey="Maintenance",
                       DllEntry=name, Execute=mode, Impersonate=impersonate, Return="check")
    schedule("ChooseUserData", uninstall + " AND UILevel >= 3", Before="InstallInitialize")
    schedule("StopClients", 'Installed OR WIX_UPGRADE_DETECTED', After="StopServices")
    installing = 'NOT (REMOVE~="ALL")'
    for name, condition, sequence in (("MigrateStartup", installing, 6500),
                                      ("RemoveLogonTask", installing, 6502),
                                      ("RemoveUserData", uninstall + ' AND PurgeMeetDeskData="1"', 6504)):
        prepare = "Set" + name
        xml.SubElement(product, "CustomAction", Id=prepare, Property=name, Value="[UserSID]")
        schedule(prepare, condition, Sequence=str(sequence))
        schedule(name, condition, Sequence=str(sequence + 1))
    # Starting the service also opens the dashboard in active sessions. Do it
    # last, after file installation and all fallible migration commit actions.
    schedule("StartInstalledService", installing, Sequence="6506")
    root = xml.SubElement(product, "Directory", Id="TARGETDIR", Name="SourceDir")
    programs = xml.SubElement(root, "Directory", Id="ProgramFiles64Folder")
    menu = xml.SubElement(root, "Directory", Id="ProgramMenuFolder")
    app = xml.SubElement(programs, "Directory", Id="MeetDeskInstallDir", Name="MeetDesk")
    xml.SubElement(product, "Condition", Message="MeetDesk requires 64-bit Windows with Program Files.").text = "Installed OR (VersionNT64 AND ProgramFiles64Folder)"
    feature = xml.SubElement(product, "Feature", Id="Client", Title="MeetDesk", Level="1")
    directories = {PurePosixPath("."): app}

    def install_dir(path):
        if path not in directories:
            directories[path] = xml.SubElement(install_dir(path.parent), "Directory",
                                               Id=identifier("D", path), Name=path.name)
        return directories[path]

    output.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=output.parent) as temp:
        staging = Path(temp)
        names = set()
        with ZipFile(archive) as package:
            for item in package.infolist():
                path = PurePosixPath(item.filename)
                if (not path.parts or path.parts[0] != "MeetDesk" or
                        any(part in (".", "..") or re.search(r'[\\:<>"|?*\x00-\x1f]', part)
                            for part in path.parts)):
                    raise ValueError(f"Invalid package path: {item.filename}")
                relative = path.relative_to("MeetDesk")
                if item.is_dir() or relative.as_posix().casefold() == "portable.dat":
                    continue
                if relative.parts[0].casefold() == "data":
                    raise ValueError("User data cannot be included in the installer")
                key = relative.as_posix().casefold()
                if key in names:
                    raise ValueError(f"Duplicate Windows filename: {relative}")
                names.add(key)
                # Keep compiler-side paths short and independent of ZIP entry names.
                source = identifier("F", relative)
                with package.open(item) as src, (staging / source).open("xb") as dst:
                    shutil.copyfileobj(src, dst)
                if key == "meetdesk-maintenance.dll":
                    xml.SubElement(product, "Binary", Id="Maintenance", SourceFile=source)
                    continue
                component_id = identifier("C", relative)
                component = xml.SubElement(install_dir(relative.parent), "Component",
                                           Id=component_id, Guid=guid(key), Win64="yes")
                file = xml.SubElement(component, "File", Id=source, Source=source,
                                      Name=relative.name, KeyPath="yes")
                # MSI costs the new files while the previous version is still installed.
                # An empty File.Version can make it skip a versioned DLL that the old MSI then removes.
                if relative.suffix.lower() in {".dll", ".exe", ".sys"}:
                    resource_version = file_version(staging / source)
                    if resource_version:
                        file.set("DefaultVersion", resource_version)
                if key == "meetdesk.exe":
                    xml.SubElement(file, "Shortcut", Id="StartMenuShortcut", Name="MeetDesk",
                                   Directory=menu.get("Id"), WorkingDirectory=app.get("Id"), Advertise="yes")
                if key == "meetdesk-devices.exe":
                    xml.SubElement(component, "ServiceInstall", Id="InstallDeviceService",
                                   Name="MeetDeskDevices", DisplayName="MeetDesk Device Service",
                                   Type="ownProcess", Start="auto", ErrorControl="normal",
                                   Description="Starts MeetDesk at user logon and provisions its device drivers.")
                    xml.SubElement(component, "ServiceControl", Id="ControlDeviceService",
                                   Name="MeetDeskDevices", Stop="both",
                                   Remove="uninstall", Wait="yes")
                xml.SubElement(feature, "ComponentRef", Id=component_id)

        required = {"meetdesk.exe", "meetdesk-devices.exe", "meetdesk-maintenance.dll", "meetdesk-core.exe", "meetdesk-rustdesk.exe",
                    "streaming/moonlight/meetdesk-moonlight.exe", "streaming/sunshine/meetdesk-sunshine.exe"}
        if required - names:
            raise ValueError("Incomplete client: " + ", ".join(sorted(required - names)))
        xml.ElementTree(wix).write(staging / "client.wxs", encoding="utf-8", xml_declaration=True)
        subprocess.run(["wixl", "-a", "x64", "-o", "client.msi", "client.wxs"], cwd=staging, check=True)
        (staging / "client.msi").replace(output)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("archive", type=Path)
    parser.add_argument("--version", required=True, help="MSI product version, e.g. 0.2.0")
    parser.add_argument("--output", type=Path)
    args = parser.parse_args()
    parts = args.version.split(".")
    if (len(parts) != 3 or not all(re.fullmatch(r"0|[1-9][0-9]{0,4}", p) for p in parts)
            or any(int(p) > limit for p, limit in zip(parts, (255, 255, 65535)))):
        parser.error("Expected a Windows Installer version within 255.255.65535")
    output = args.output or Path(__file__).resolve().parents[1] / "dist" / f"MeetDesk-{args.version}-windows-x64.msi"
    build(args.archive, args.version, output)
    print(output)
