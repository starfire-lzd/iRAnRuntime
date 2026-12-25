# SPDX-License-Identifier: GPL-3.0-or-later
from pathlib import Path
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]


def method(source, signature):
    start = source.index(signature)
    brace = source.index('{', start)
    depth = 1
    end = brace + 1
    while depth:
        depth += (source[end] == '{') - (source[end] == '}')
        end += 1
    return source[start:end]


class PromptOverlayTest(unittest.TestCase):
    def test_request_queue_and_alert_lifecycle(self):
        source = (ROOT / 'app/src/main/java/dev/iosruntime/ikernel/PromptLink.java').read_text()
        methods = '\n'.join(method(source, signature) for signature in (
            'private void received(', 'private void respond(', 'private void closeAlert(',
            'public void close('))
        harness = r'''
import java.util.*;
import java.io.IOException;
import java.nio.charset.StandardCharsets;
public class OverlayTest {
    static class LocalSocket { boolean closed; void close() throws IOException { closed=true; } }
    static class CarPlayPromptProtocol {
        static final int PROMPT_HELLO=1, PROMPT_CONNECT=2, PROMPT_REQUEST=3,
            PROMPT_RESPONSE=4, PROMPT_CANCEL=5, PROMPT_STATE=6, PROMPT_PRESENT=7,
            PROMPT_PRESENTED=8, PROMPT_DISMISS=9, PROMPT_DISMISSED=10;
        static class PromptMessage { int command, requestId; byte[] payload = new byte[0]; }
    }
    static class Handler {
        ArrayDeque<Runnable> work=new ArrayDeque<>();
        void post(Runnable value) { work.add(value); }
        void drain() { while(!work.isEmpty()) work.remove().run(); }
    }
    static class Context { void unregisterComponentCallbacks(Object value) { } }
    static class Server { boolean closed; void close() throws IOException { closed=true; } }
    static class Log { static void w(String a, String b, Exception e) { } }
    Handler mainHandler=new Handler(); Context context=new Context();
    Object configuration=new Object(), card; Server server=new Server();
    LocalSocket presenter; boolean stopped, connectPending, available=true;
    int displayed, alertToken;
    Map<Integer,String> requests=new LinkedHashMap<>();
    ArrayList<String> sent=new ArrayList<>();
    boolean isAvailable() { return available && !stopped; }
    boolean send(int command,int id,boolean value) { sent.add(command+":"+id+":"+value); return true; }
    void dismiss() { card=null; displayed=0; }
    void showNext() {
        if (!isAvailable() || card!=null) return;
        if (!requests.isEmpty()) { displayed=requests.keySet().iterator().next(); card=new Object(); }
        else if(alertToken!=0) { displayed=0; card=new Object(); }
    }
    void receive(LocalSocket peer,int command,int id,String kind) {
        CarPlayPromptProtocol.PromptMessage message=new CarPlayPromptProtocol.PromptMessage();
        message.command=command; message.requestId=id; message.payload=kind.getBytes(StandardCharsets.UTF_8);
        received(peer,message);
    }
'''
        runner = r'''
    static void check(boolean value) { if(!value) throw new AssertionError(); }
    public static void main(String[] args) {
        OverlayTest host=new OverlayTest(); LocalSocket peer=new LocalSocket();
        host.receive(peer,1,0,""); check(host.sent.contains("6:0:true"));
        host.receive(peer,7,40,"carplaySetup"); check(host.card!=null && host.sent.contains("8:40:true"));
        host.receive(peer,3,11,"connect"); host.receive(peer,3,12,"useWireless");
        check(host.displayed==11); host.receive(peer,5,12,""); check(host.displayed==11);
        host.receive(peer,3,13,"allowWhileLocked"); host.receive(peer,5,11,"");
        check(host.displayed==13); host.respond(13,true);
        check(host.sent.contains("4:13:true") && host.alertToken==40 && host.card!=null);
        host.receive(peer,3,14,"assetConnect"); host.closeAlert();
        check(host.sent.contains("10:40:false") && host.requests.isEmpty() && host.card==null);
        host.available=false; host.receive(peer,7,41,"carplaySetup"); check(host.sent.contains("8:41:false"));
        host.available=true; host.receive(peer,7,42,"carplaySetup");
        host.receive(peer,9,41,""); check(host.alertToken==42);
        host.receive(peer,9,42,""); check(host.card==null && host.alertToken==0);
        host.receive(peer,3,15,"connect"); LocalSocket replacement=new LocalSocket();
        host.receive(replacement,1,0,""); check(peer.closed && host.requests.isEmpty() && host.card==null);
        host.receive(peer,3,16,"connect"); check(host.requests.isEmpty());
        host.receive(replacement,3,17,"connect"); host.close();
        check(host.stopped && host.server.closed); host.mainHandler.drain();
        check(host.card==null && host.requests.isEmpty() && host.presenter==null);
        host.receive(replacement,3,18,"connect"); check(host.requests.isEmpty());
    }
}
'''
        with tempfile.TemporaryDirectory() as directory:
            code = Path(directory) / 'OverlayTest.java'
            code.write_text(harness + methods + runner)
            subprocess.run(['javac', str(code)], check=True)
            subprocess.run(['java', '-cp', directory, 'OverlayTest'], check=True, timeout=10)


if __name__ == '__main__':
    unittest.main()
