# SPDX-License-Identifier: GPL-3.0-or-later
import json
import plistlib
import sys
from pathlib import Path

out = Path(sys.argv[1])
use_cmm = sys.argv[2] == "1"
use_notifyd = sys.argv[3] == "1"
use_cmm_agent_persona = sys.argv[4] == "1"
scene_host_mode = sys.argv[5]
workspace_mode = sys.argv[6]
app = json.loads((out / "launch.json").read_text()) if scene_host_mode in ("none", "app") else None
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
    args += ["--provider-no-args", "com.apple.dnssd.service", "/usr/local/bin/idroid-dns"]
if use_cmm:
    args += ["--init-user"]
if app:
    args += ["--home", app["env"]["HOME"], "--app-env",
             "DYLD_INSERT_LIBRARIES=/usr/local/lib/libRuntimeLocation.dylib"]
if app and workspace_mode == "--default-shell":
    domains = {"RuntimeSceneHost": {
        "MachName": "com.apple.frontboard.systemappservices",
        "Start": "Automatic", "Multiplexing": "Default",
        "Services": {name: {} for name in (
            "com.apple.frontboard.workspace-service",
            "com.apple.frontboard.system-service",
            "com.apple.uis.applicationSupportService")}}}
    args += ["--app-env", "BSServiceDomains=" + json.dumps(domains, separators=(",", ":"))]
stock_labels = ["com.apple.backboardd", "com.apple.cfprefsd.xpc.daemon", "com.apple.mobilegestalt.xpc"]
if use_cmm:
    stock_labels += ["com.apple.containermanagerd.system", "com.apple.containermanagerd",
                     "com.apple.mobile.usermanagerd", "com.apple.lsd"]
if use_notifyd:
    stock_labels += ["com.apple.notifyd"]
for label in stock_labels:
    job = jobs[label]
    executable, *program_args = job.get("ProgramArguments", [job.get("Program")])
    for service, config in job["MachServices"].items():
        if label == "com.apple.lsd" and service != "com.apple.lsd.mapdb":
            continue
        args += ["--provider-no-args", service, executable]
        if isinstance(config, dict) and config.get("ResetAtClose"):
            args += ["--reset-at-close"]
        if label == "com.apple.containermanagerd" and use_cmm_agent_persona:
            args += ["--provider-persona", "1000", "0", "0"]
        elif job.get("UserName") == "mobile" or label == "com.apple.mobilegestalt.xpc":
            args += ["--provider-persona", "1000", "501", "501"]
        for argument in program_args:
            args += ["--provider-arg", argument]
scene_host = "/usr/local/bin/runtime-scene-host"
if scene_host_mode == "app":
    args += ["--provider-no-args", "com.apple.runningboard", "/usr/local/bin/runtime-board-xpc"]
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
args += ["--app-persona", "mobile", "--app"]
if scene_host_mode == "probe":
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
