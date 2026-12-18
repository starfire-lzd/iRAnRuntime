# CoreLocation on ikernel

`libRuntimeLocation.dylib` connects the existing `guest/location.m` manager implementation
to Android LocationManager and sensors. The guest uses native CLLocation and
CLLocationSourceInformation values. Heading values use a CLHeading subclass.

`AndroidLocationBridge` runs in the foreground viewer, with Android's location permission.
Each guest process has one loopback connection on port 37979. The bridge carries
permission state, location subscriptions, fixes and compass samples. It stops Android
subscriptions when the viewer pauses and closes them when the viewer is destroyed.
Coordinates, timestamps, accuracy, speed, bearing and the Android mock-provider flag are
preserved. Cached fixes must be no older than two minutes.

RuntimeManager scopes the library to the application:

```sh
runtime-manager --app-env DYLD_INSERT_LIBRARIES=/usr/local/lib/libRuntimeLocation.dylib \
    --app /absolute/guest/executable
```

The Android host build includes the library as an asset. `HostActivity` installs it and
sets the application environment; `test-backboard.sh` stages it for native panel runs.
NativePanelActivity and HostActivity request foreground coarse/fine location permission.

With the Android viewer in the foreground:

```sh
ANDROID_SERIAL=aeeed727 tests/ikernel/test-location-service.sh \
    /data/local/tmp/iosruntime-backboard.EXAMPLE
```

The native test requires fresh real fixes, valid coordinates and accuracy, source
information, main-thread delegate delivery and compass delivery when available. K70
passed with four fixes and one heading; Android reported 30 m network/fused accuracy.

Background navigation and GPS reception depend on the host lifecycle and the device's
actual providers. The bridge does not generate positions or improve reported accuracy.

## Android text input

The library connects to ikernel on the existing panel port, supplied through
IOSRUNTIME_PANEL_PORT. Android text and focus notifications share the panel
connection with touch and display controls.
It hooks successful UIKit becomeFirstResponder and resignFirstResponder calls,
then reports the resulting focus on the main run loop. A responder
implementing UIKeyInput opens Android's input method; leaving the input control
closes it. Connection setup reports the current focus immediately. Committed UTF-8 text is inserted on the guest main run loop through
UIKeyInput, including Chinese candidates and newlines. An empty message deletes
one character backward. Android composition stays in the Android input method
until committed. The little-endian panel protocol uses IDTX for committed UTF-8 text and IDIF
for focus. ikernel forwards text to the focused guest and focus to the Android
viewer. No separate text port is used. Android also owns dictation and the
keyboard controls. The bridge suppresses the unused UIKit keyboard dock update
on the supplied firmware to keep its dictation services out of text editing.

The bridge supports NativePanelActivity and applications using the injected
library. Selection synchronization, guest marked text and keyboard-type matching
are not implemented.

## Android Back

The panel sends `IDBK` over the existing control socket. The guest handles it
on UIKit's main run loop: end text editing, invoke the foreground AJX page's
Back handler, pop a navigation controller,
dismiss a presented controller, or return to the first tab. An `IDBR` reply
reports whether UIKit handled the event; otherwise Android returns to the
launcher. Text commits and focus updates also use the main run loop's common
modes. The Android panel keeps its display and touch geometry while the input
method is visible.

With a live guest at a login page, verify the Back request and reply:

```sh
ANDROID_SERIAL=DEVICE tests/ikernel/test-panel-back.sh 39784 1
```

The command performs one actual Back operation and requires a handled reply.
Use expected result `0` at the application's root to check return to Android.
