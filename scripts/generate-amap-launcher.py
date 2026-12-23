# SPDX-License-Identifier: GPL-3.0-or-later
import json
import os
import plistlib
import subprocess
import sys
from pathlib import Path

out = Path(sys.argv[1])
use_cmm = sys.argv[2] == "1"
use_notifyd = sys.argv[3] == "1"
use_cmm_agent_persona = sys.argv[4] == "1"
scene_host_mode = sys.argv[5]
workspace_mode = sys.argv[6]
mode = sys.argv[7] if len(sys.argv) > 7 else "amap"
if mode not in ("network", "amap", "carplay", "carplay-desktop"):
    raise SystemExit(f"unknown runtime mode: {mode}")
app = json.loads((out / "launch.json").read_text()) if mode in ("amap", "carplay-desktop") and scene_host_mode in ("none", "app") else None
jobs = {}

def collect(node):
    if isinstance(node, dict):
        label = node.get("Label")
        if isinstance(label, str) and "MachServices" in node:
            jobs[label] = node
        for value in node.values():
            collect(value)
    elif isinstance(node, list):
        for value in node:
            collect(value)

collect(plistlib.loads((out / "launchd.plist").read_bytes()))
manager = "/usr/local/bin/runtime-manager"
args = [manager, "--provider-no-args", "com.apple.trustd", "/usr/local/bin/runtime-trustd"]
if (out / "idroid-dns").is_file():
    args += ["--autostart-provider", "com.apple.dnssd.service", "/usr/local/bin/idroid-dns"]
if use_cmm:
    args += ["--init-user"]
if app:
    injected = "/usr/local/lib/libRuntimeLocation.dylib"
    if mode == "carplay-desktop" and os.getenv("IOSRUNTIME_WIRELESS_DISPLAY") != "1":
        injected += ":/usr/local/lib/libRuntimeCarPlayDesktop.dylib"
    args += ["--home", app["env"]["HOME"], "--app-env",
             "DYLD_INSERT_LIBRARIES=" + injected]
domains = {"com.apple.frontboard": {
    "MachName": "com.apple.frontboard.systemappservices",
    "Start": "Automatic", "Multiplexing": "Default",
    "Services": {name: {} for name in (
        "com.apple.frontboard.workspace-service",
        "com.apple.frontboard.layout-monitor",
        "com.apple.frontboard.system-service",
        "com.apple.uis.applicationSupportService")}}}
domains_json = json.dumps(domains, separators=(",", ":"))
# Local IPA bundles are staged outside installd. Import declared developer capabilities
# for the launch catalog without changing the application's executable or signature.
catalog = []
for metadata in sorted(out.glob("extra-launch-*.json")):
    item = json.loads(metadata.read_text())
    executable = item.get("app", "")
    if not executable.startswith("/private/var/containers/Bundle/Application/"):
        continue
    bundle = Path(executable).parent
    local = out / "bundle" / bundle.relative_to("/")
    if not local.is_dir():
        continue
    data = subprocess.run(["codesign", "-d", "--entitlements", ":-", str(local)],
                          stdout=subprocess.PIPE, stderr=subprocess.DEVNULL).stdout
    declared = plistlib.loads(data) if data else {}
    capabilities = {k: v for k, v in declared.items() if k.startswith("com.apple.developer.")}
    if capabilities:
        catalog.append({"CFBundleIdentifier": item["bundle_id"], "Path": str(bundle),
                        "ApplicationType": "User", "Container": item["env"]["HOME"],
                        "Containerized": True, "Entitlements": capabilities,
                        "EnvironmentVariables": item["env"]})
if catalog:
    (out / "applications.plist").write_bytes(plistlib.dumps(catalog))

if app and workspace_mode == "--default-shell" and not app.get("scene_domains_merged"):
    args += ["--app-env", "BSServiceDomains=" + domains_json]
stock_labels = ["com.apple.cfprefsd.xpc.daemon", "com.apple.mobilegestalt.xpc"]
if mode in ("amap", "carplay-desktop") or (
        mode == "carplay" and "com.apple.backboardd.virtualframebuffer" in
        jobs.get("com.apple.backboardd", {}).get("MachServices", {})):
    stock_labels.insert(0, "com.apple.backboardd")
if use_cmm:
    stock_labels += ["com.apple.containermanagerd.system", "com.apple.containermanagerd",
                     "com.apple.mobile.usermanagerd", "com.apple.lsd"]
if (out / "installd").exists() and "com.apple.mobile.installd" in jobs:
    stock_labels.append("com.apple.mobile.installd")
if (out / "iconservicesagent").exists() and "com.apple.iconservices.iconservicesagent" in jobs:
    stock_labels.append("com.apple.iconservices.iconservicesagent")
if use_notifyd:
    stock_labels += ["com.apple.notifyd"]
    if os.getenv("IOSRUNTIME_KEYBAGD") == "1" and "com.apple.mobile.keybagd" in jobs:
        stock_labels.append("com.apple.mobile.keybagd")
if mode == "network":
    stock_labels += ["com.apple.configd", "com.apple.wifid"]
if mode in ("carplay", "carplay-desktop"):
    if "com.apple.configd" in jobs:
        stock_labels.append("com.apple.configd")
    stock_labels += ["com.apple.carkitd", "com.apple.accessoryd"]
    if "com.apple.wifid" in jobs:
        stock_labels += ["com.apple.wifid"]
    if "com.apple.powerd" in jobs:
        stock_labels.append("com.apple.powerd")
    if "com.apple.airplayd" in jobs:
        stock_labels += ["com.apple.airplayd"]
    if "com.apple.audiomxd" in jobs:
        stock_labels += ["com.apple.audiomxd"]
if "com.apple.wifid" in stock_labels and "com.apple.nehelper" in jobs:
    stock_labels.append("com.apple.nehelper")
# The system pairing identity and peer directory are provided on demand.
if "com.apple.airplayd" in stock_labels:
    stock_labels.extend(label for label in ("com.apple.rapportd", "com.apple.securityd") if label in jobs)
if "com.apple.audiomxd" in stock_labels:
    stock_labels.extend(label for label in ("com.apple.mediaremoted", "com.apple.mediaplaybackd") if label in jobs)
    service = "com.apple.extensionkitservice"
    args += ["--provider-no-args", service,
             "/System/Library/Frameworks/ExtensionFoundation.framework/XPCServices/extensionkitservice.xpc/extensionkitservice",
             "--provider-env", "XPC_SERVICE_NAME=" + service,
             "--provider-env", "XPC_FLAGS=0x1",
             "--provider-env", "__CFBundleIdentifier=" + service]
seen_services = set()
for label in stock_labels:
    job = jobs[label]
    executable, *program_args = job.get("ProgramArguments", [job.get("Program")])
    # RuntimeManager associates check-in with the process it launched.
    if label == "com.apple.configd" and "-d" not in program_args:
        program_args.append("-d")
    for service, config in job["MachServices"].items():
        if service in seen_services:
            continue
        seen_services.add(service)
        autostart = label in ("com.apple.configd", "com.apple.wifid", "com.apple.airplayd", "com.apple.audiomxd")
        if label == "com.apple.mobile.keybagd":
            autostart = service == "com.apple.mobile.keybagd.xpc"
        kind = "--autostart-provider" if autostart else "--provider-no-args"
        args += [kind, service, executable]
        if isinstance(config, dict) and config.get("ResetAtClose"):
            args += ["--reset-at-close"]
        if label == "com.apple.containermanagerd" and use_cmm_agent_persona:
            args += ["--provider-persona", "1000", "0", "0"]
        elif job.get("UserName") == "_installd":
            args += ["--provider-persona", "1000", "33", "33"]
        elif job.get("UserName") == "_iconservices":
            args += ["--provider-persona", "1000", "276", "276",
                     "--provider-env", "HOME=/private/var/db/iconservices",
                     "--provider-env", "CFFIXED_USER_HOME=/private/var/db/iconservices"]
        elif job.get("UserName") == "mobile" or label == "com.apple.mobilegestalt.xpc":
            args += ["--provider-persona", "1000", "501", "501"]
        for argument in program_args:
            args += ["--provider-arg", argument]
        if label == "com.apple.carkitd" and mode in ("carplay", "carplay-desktop"):
            args += ["--provider-env", "DYLD_INSERT_LIBRARIES=/usr/local/lib/libRuntimeCarPlayPairing.dylib:/usr/local/lib/libRuntimeCarPlaySession.dylib"]
        if label == "com.apple.wifid" and mode in ("carplay", "carplay-desktop"):
            args += ["--provider-env", "DYLD_INSERT_LIBRARIES=/usr/local/lib/libRuntimeCarPlayPairing.dylib",
                     "--provider-env", "RUNTIME_WIFI_ITEMS=1"]
        if label == "com.apple.airplayd":
            libraries = []
            if mode in ("carplay", "carplay-desktop"):
                libraries.append("/usr/local/lib/libRuntimeCarPlaySession.dylib")
            if (out / "libRuntimeVideo.dylib").is_file():
                libraries.append("/usr/local/lib/libRuntimeVideo.dylib")
            if libraries:
                args += ["--provider-env", "DYLD_INSERT_LIBRARIES=" + ":".join(libraries)]
if mode in ("carplay", "carplay-desktop") and "com.apple.wifid" in jobs:
    if "com.apple.wifi.manager" not in seen_services:
        args += ["--autostart-provider", "com.apple.wifi.manager", "/usr/sbin/wifid",
                 "--provider-env", "DYLD_INSERT_LIBRARIES=/usr/local/lib/libRuntimeCarPlayPairing.dylib",
                 "--provider-env", "RUNTIME_WIFI_ITEMS=1"]
scene_host = "/usr/local/bin/runtime-scene-host"
if scene_host_mode == "app":
    args += ["--provider-no-args", "com.apple.runningboard", "/usr/local/bin/runtime-board-xpc"]
    extra = out / "extra-launch-0.json"
    if extra.is_file():
        args += ["--provider-env", "RUNTIME_ALTERNATE_BUNDLE=" + json.loads(extra.read_text())["bundle_id"]]
    args += ["--provider-no-args", "dev.iosruntime.scene-host", scene_host,
             "--provider-persona", "1000", "501", "501"]
    if workspace_mode != "none":
        args += ["--provider-arg", workspace_mode]
        if workspace_mode in ("--initialize-workspace", "--default-shell"):
            args += ["--provider-arg", app["bundle_id"]]
        if workspace_mode == "--default-shell":
            args += ["--provider-no-args", "com.apple.frontboard.systemappservices", scene_host,
                     "--provider-persona", "1000", "501", "501",
                     "--provider-arg", workspace_mode, "--provider-arg", app["bundle_id"]]
if mode == "carplay-desktop":
    args += ["--app-env", "XPC_SERVICE_NAME=com.apple.CarPlayApp",
             "--app-env", "__CFBundleIdentifier=com.apple.CarPlayApp"]
    for service in jobs["com.apple.CarPlayApp"].get("MachServices", {}):
        args += ["--service", service]
    extra = out / "extra-launch-0.json"
    if extra.is_file():
        alt = json.loads(extra.read_text())
        if alt.get("app") and alt.get("bundle_id") and alt.get("env", {}).get("HOME"):
            args += ["--alt-bundle", alt["bundle_id"], "--alt-app", alt["app"],
                     "--alt-home", alt["env"]["HOME"]]
            if os.environ.get("IOSRUNTIME_WIRELESS_DISPLAY") == "1":
                args += ["--alt-env", "DYLD_INSERT_LIBRARIES=/usr/local/lib/libRuntimeLocation.dylib"]
            elif not os.environ.get("IOSRUNTIME_AUDIO_PROBE"):
                args += ["--alt-env", "DYLD_INSERT_LIBRARIES=/usr/local/lib/libRuntimeLocation.dylib:/usr/local/lib/libRuntimeTouch.dylib:/usr/local/lib/libRuntimeCarPlayApp.dylib"]
            # BSServiceDomains declares services owned by the process. A child
            # application connects to its workspace as a client.
            args += ["--alt-env", "XPC_SERVICE_NAME=" + alt["bundle_id"],
                     "--alt-env", "__CFBundleIdentifier=" + alt["bundle_id"]]
if mode in ("carplay", "carplay-desktop") and (out / "runtime-acc-transport").is_file():
    args += ["--autostart-provider", "dev.iosruntime.acc-transport", "/usr/local/bin/runtime-acc-transport"]
if mode in ("carplay", "carplay-desktop"):
    args += ["--provider-no-args", "com.apple.coreaccessories.ACCCarPlayService",
             "/System/Library/PrivateFrameworks/CoreAccessories.framework/XPCServices/ACCCarPlayService.xpc/ACCCarPlayService",
             "--provider-env", "XPC_SERVICE_NAME=com.apple.coreaccessories.ACCCarPlayService",
             "--provider-env", "XPC_FLAGS=0x1",
             "--provider-env", "__CFBundleIdentifier=com.apple.coreaccessories.ACCCarPlayService",
             "--provider-env", "DYLD_INSERT_LIBRARIES=/usr/local/lib/libRuntimeCarPlayService.dylib"]
    args += ["--autostart-provider", "dev.iosruntime.carplay-prompt", "/usr/local/bin/runtime-carplay-prompt"]
if mode in ("carplay", "carplay-desktop") and (out / "runtime-ea-consumer").is_file():
    args += ["--autostart-provider", "dev.iosruntime.ea-consumer", "/usr/local/libexec/runtime-ea-consumer.app/runtime-ea-consumer"]
args += ["--app-persona", "mobile", "--app"]
if mode == "network":
    args += ["/usr/local/bin/network-probe"]
elif mode == "carplay":
    args += ["/usr/local/bin/runtime-carplay"]
elif scene_host_mode == "probe":
    args += [scene_host, "--probe"]
    if __import__("os").environ.get("IOSRUNTIME_DISMISS_BOOTUI") == "1":
        args += ["--dismiss-bootui"]
else:
    args += [app["app"]]
literals = "".join("        " + json.dumps(arg) + ",\n" for arg in args)
(out / "launch.c").write_text(
    "// SPDX-License-Identifier: GPL-3.0-or-later\n"
    "#include <stdio.h>\n#include <unistd.h>\n\nextern char **environ;\n\n"
    "int main(void) {\n    char *args[] = {\n" + literals +
    "        NULL\n    };\n    execve(args[0], args, environ);\n"
    "    perror(args[0]);\n    return 1;\n}\n"
)
