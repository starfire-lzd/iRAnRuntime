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
