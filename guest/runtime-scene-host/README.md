# RuntimeSceneHost

`RuntimeSceneHost` uses the native BackBoard Core Animation service for one foreground IPA window on the primary display. The app must already have a real activated UIKit scene and a committed window CAContext. The host associates that context with a native `CALayerHost` under its own remote `CAContext`. QuartzCore and BackBoard enforce their regular authorization checks.

## Build and run

```sh
guest/runtime-scene-host/build.sh
```

Stage the signed host as `/usr/local/bin/runtime-scene-host` in an isolated root. Launch it with the existing RuntimeManager and the stock `com.apple.CARenderServer` service owned by native BackBoard. In the display probe use:

```text
--app-persona mobile --app /usr/local/bin/runtime-scene-host --probe
```

The probe requests a native parent context on `CADisplay.mainDisplay`, records the actual returned display ID and exits. The hosted window path uses this provider declaration:

```text
--provider-no-args dev.iosruntime.scene-host /usr/local/bin/runtime-scene-host --provider-persona 1000 501 501
```

Before initializing UIKit, the app requests a foreground slot with native XPC operation `foreground-request` and its `bundle-id`. The host reserves at most one actual peer PID and returns `scene-id`, `display-id`, `width`, `height` and the `foreground` decision using the native primary display's geometry. `accepted` separately records native activation. Until the native workspace accepts the scene, the host returns `accepted=false` and `error=ENOTSUP`.

After native activation, the same app process sends native XPC dictionary operation `window-context`, with `context-id`, `display-id` and `commit-id` as unsigned 64-bit values. The host replies with the context ID, `accepted` and an errno-style `error`. A positive reply records QuartzCore acknowledgement of the host's transaction. Native panel output containing the fixture's color sequence is the end-to-end criterion. The host records diagnostics at `/private/var/tmp/runtime-scene-host.log`.

`--native-workspace` starts the host's own named service and calls the native `FBWorkspaceDomain` listener initializer. The diagnostic records the returned object. The host retains the native object for the lifetime of the service. An initialized domain alone does not establish that UIKit received a workspace endpoint or connected a scene.

## K70 limits observed

- `build/runtime-render/backboard.RQ15Vb/scene-host.log` records a successful native CA lookup and a valid CAContext. The primary LCD was display 1 at 1170×2532. The context returned display 0 and the strict display probe returned `EXDEV`. The panel contained the native boot overlay.
- `build/runtime-render/backboard.E52XTG/scene-host.log` records the original UIKit process requesting the owned foreground slot before UIKit initialization. The native geometry was available and UIKit reached its delegate. UIKit found no native shell workspace endpoint and created no scene.
- `build/runtime-render/backboard.DkP8vk/guest.log:7066` records the native `FBWorkspaceDomain` listener stopping at `FBWorkspaceEventDispatcher` registration. The native RunningBoard lookup returned 1102 and the dispatcher rejected its unresolved process handle with PID −1. The domain supplied no endpoint in this no-RunningBoard configuration.

The matched RunningBoard comparison used `backboard.sv6qXl` and `backboard.bMTYUH`. Without the native service aliases the dispatcher rejected the inert process handle. With native RunningBoard, process monitoring succeeded and the native listener initializer returned `nil`. Neither sample delivered an endpoint to the app. `--initialize-workspace` tests the separate native `FBSWorkspaceInitialize` entry point using endpoint monitoring with the default system-shell endpoint disabled. It logs the genuine incoming workspace endpoint, if available from `FBProcessManager`.

With `--initialize-workspace BUNDLE_ID`, the host creates the native workspace for that bundle on
its main thread and installs a scene delegate. It returns the genuine endpoint to the requesting
application. The K70 named-service control reached native scene request handling, which returned
FBSWorkspaceErrorDomain Code 3 for the requested workspace. The delegate was installed and did
not receive a scene request. See [the K70 procedure and evidence](../runtime-render/README.md#独立场景宿主原生面板实验).
