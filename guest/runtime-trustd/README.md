# Android certificate trust

`runtime-trustd` receives native Security XPC requests on `com.apple.trustd`.
It sends the public certificate chain, hostname, explicit anchors and verification date
through loopback TCP port 37878 to `AndroidTrustService` in `ikernel-host`.
The service calls the existing `dev.iosruntime.counter.ServerTrust` implementation;
Gradle copies that source into the host build rather than maintaining a second policy.

The backend checks Android trust roots, PKIX chains and HTTPS hostnames. The receiver
returns the verified DER chain to native Security. Basic X.509 and SSL policies are
supported; other operations or policy options fail. Android trust policy remains the
backend's policy, including its existing limitations described in
`app/src/main/cpp/runtime/crypto/README.md`.

`HostActivity` and `NativePanelActivity` start the Android service. RuntimeManager launches
the guest receiver using:

```
--provider-no-args com.apple.trustd /usr/local/bin/runtime-trustd
```

`guest/runtime-render/test-backboard.sh` builds and registers it. The host application's
guest asset is named `RuntimeTrust` and is registered by `HostActivity` when it launches an app.

With the Android viewer running and a prepared device root:

```sh
ANDROID_SERIAL=aeeed727 tests/ikernel/test-trust-service.sh /data/local/tmp/iosruntime-backboard.EXAMPLE
```

The test runs native SecTrust through RuntimeManager in a separate scratch arena.
An ephemeral test root is supplied only in the evaluation request. It accepts its valid
leaf and rejects a wrong hostname, an untrusted root, an expired verification date and
an altered signature. No certificate is installed into the Android trust store.
