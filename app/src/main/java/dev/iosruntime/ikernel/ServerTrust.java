// SPDX-License-Identifier: GPL-3.0-or-later
package dev.iosruntime.ikernel;

import java.io.ByteArrayInputStream;
import android.net.http.X509TrustManagerExtensions;
import java.lang.reflect.Proxy;
import java.security.KeyStore;
import java.security.cert.*;
import java.util.*;
import javax.net.ssl.*;

// Android trust roots and PKIX path validation remain on the host. The guest
// retains SecTrust ownership and receives only the evaluated public chain.
public final class ServerTrust {
  private static final String APPLE_ACCESSORY_CRITICAL_EXTENSION = "1.2.840.113635.100.6.36";

  // Apple Accessory certificates mark 1.2.840.113635.100.6.36 critical under
  // trust policy 1.2.840.113635.100.1.52. PKIX still verifies signatures,
  // validity and chain to the supplied anchors; this checker records that the
  // host understands the Apple-defined marker extension.
  private static final class AppleAccessoryExtensionChecker extends PKIXCertPathChecker {
    @Override public void init(boolean forward) { }
    @Override public boolean isForwardCheckingSupported() { return false; }
    @Override public Set<String> getSupportedExtensions() {
      return Collections.singleton(APPLE_ACCESSORY_CRITICAL_EXTENSION);
    }
    @Override public void check(Certificate certificate, Collection<String> unresolved)
        throws CertPathValidatorException {
      unresolved.remove(APPLE_ACCESSORY_CRITICAL_EXTENSION);
    }
  }

  private static X509Certificate parse(byte[] der) throws Exception {
    return (X509Certificate)CertificateFactory.getInstance("X.509")
      .generateCertificate(new ByteArrayInputStream(der));
  }
  public static byte[][] evaluate(String host, byte[][] certificates, byte[][] anchors,
                                  boolean anchorsOnly, long dateMillis) {
    try {
      if(certificates.length==0) return null;
      ArrayList<X509Certificate> peer=new ArrayList<>();
      for(byte[] der:certificates) peer.add(parse(der));
      Set<TrustAnchor> roots=new HashSet<>();
      HashMap<X509Certificate,X509TrustManager> platformRoots=new HashMap<>();
      if(!anchorsOnly) {
        TrustManagerFactory factory=TrustManagerFactory.getInstance(TrustManagerFactory.getDefaultAlgorithm());
        factory.init((KeyStore)null);
        for(TrustManager manager:factory.getTrustManagers())
          if(manager instanceof X509TrustManager)
            for(X509Certificate root:((X509TrustManager)manager).getAcceptedIssuers()) {
              roots.add(new TrustAnchor(root,null));
              platformRoots.put(root,(X509TrustManager)manager);
            }
      }
      for(byte[] der:anchors) roots.add(new TrustAnchor(parse(der),null));
      if(roots.isEmpty()) return null;
      X509CertSelector target=new X509CertSelector();target.setCertificate(peer.get(0));
      if(!host.isEmpty()) target.setExtendedKeyUsage(Collections.singleton("1.3.6.1.5.5.7.3.1"));
      PKIXBuilderParameters parameters=new PKIXBuilderParameters(roots,target);
      parameters.setDate(new Date(dateMillis));parameters.setRevocationEnabled(false);
      parameters.addCertPathChecker(new AppleAccessoryExtensionChecker());
      parameters.addCertStore(CertStore.getInstance("Collection",new CollectionCertStoreParameters(peer)));
      PKIXCertPathBuilderResult path=(PKIXCertPathBuilderResult)CertPathBuilder.getInstance("PKIX").build(parameters);
      X509TrustManager platform=platformRoots.get(path.getTrustAnchor().getTrustedCert());
      if(platform!=null && !host.isEmpty())
        new X509TrustManagerExtensions(platform).checkServerTrusted(
          peer.toArray(new X509Certificate[0]),peer.get(0).getPublicKey().getAlgorithm(),host);
      if(!host.isEmpty()) {
        X509Certificate[] chain=peer.toArray(new X509Certificate[0]);
        SSLSession session=(SSLSession)Proxy.newProxyInstance(ServerTrust.class.getClassLoader(),
          new Class<?>[]{SSLSession.class},(proxy,method,args)->{
            switch(method.getName()) {
              case "getPeerCertificates":return chain.clone();
              case "getPeerPrincipal":return chain[0].getSubjectX500Principal();
              case "getPeerHost":return host;
              default:throw new UnsupportedOperationException(method.getName());
            }
          });
        if(!HttpsURLConnection.getDefaultHostnameVerifier().verify(host,session)) return null;
      }
      ArrayList<byte[]> verified=new ArrayList<>();
      for(java.security.cert.Certificate certificate:path.getCertPath().getCertificates())
        verified.add(certificate.getEncoded());
      verified.add(path.getTrustAnchor().getTrustedCert().getEncoded());
      return verified.toArray(new byte[0][]);
    } catch(Exception failure) {
      android.util.Log.i("iOSRuntime","Trust host validation rejected "+failure.getClass().getSimpleName());
      return null;
    }
  }
}
