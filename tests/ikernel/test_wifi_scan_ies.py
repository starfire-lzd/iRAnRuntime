import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]


class WifiScanIesTest(unittest.TestCase):
    def test_actual_encoder(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            stub = root / 'android/net/wifi/ScanResult.java'
            stub.parent.mkdir(parents=True)
            stub.write_text('''package android.net.wifi;
import java.nio.ByteBuffer;
public class ScanResult {
 public static class InformationElement {
  int id, ext; ByteBuffer data;
  public InformationElement(int i,int e,int n) {id=i;ext=e;data=ByteBuffer.allocate(n);}
  public int getId(){return id;} public int getIdExt(){return ext;}
  public ByteBuffer getBytes(){return data.asReadOnlyBuffer();}
 }
}''')
            test = root / 'Check.java'
            test.write_text('''package dev.iosruntime.ikernel;
import java.util.*;
import android.net.wifi.ScanResult.InformationElement;
public class Check {
 static InformationElement ie(int id,int ext,int n){return new InformationElement(id,ext,n);}
 static void check(boolean b){if(!b)throw new AssertionError();}
 public static void main(String[] args){
  WifiScanIes a=WifiScanIes.encode(Arrays.asList(ie(1,0,1),ie(255,35,2),ie(0,0,0),ie(48,0,2)));
  check(a.length==14 && a.count==4 && a.rsn);
  check(a.bytes[0]==1 && (a.bytes[3]&255)==255 && a.bytes[4]==3 && a.bytes[5]==35);
  WifiScanIes b=WifiScanIes.encode(Arrays.asList(ie(221,0,255),ie(221,0,255),ie(0,0,32),ie(48,0,20)));
  check(b.count==3 && b.length==313 && b.rsn && b.bytes[0]==0 && b.bytes[34]==48);
  WifiScanIes c=WifiScanIes.encode(Arrays.asList(ie(255,1,255),ie(255,2,254),ie(1,0,253)));
  check(c.count==2 && c.length==512 && (c.bytes[1]&255)==255);
  check(WifiScanIes.encode(null).length==0);
 }
}''')
            source = ROOT / 'app/src/debug/java/dev/iosruntime/ikernel/WifiScanIes.java'
            subprocess.run(['javac', '-d', tmp, str(stub), str(source), str(test)], check=True)
            subprocess.run(['java', '-cp', tmp, 'dev.iosruntime.ikernel.Check'], check=True)
