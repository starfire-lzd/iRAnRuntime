// SPDX-License-Identifier: GPL-3.0-or-later
package dev.iosruntime.ikernel;

/** Hands one byte-stream endpoint to a new session only after its previous owner exits. */
final class SerialConnectionSession implements AutoCloseable {
    interface Session extends Runnable {
        void close();
    }

    private Session active;
    private Session pending;
    private Thread worker;
    private boolean closed;

    // Called by the single connection acceptor.
    void replace(Session next) {
        Session previous;
        Thread previousWorker;
        synchronized (this) {
            if (closed) {
                next.close();
                return;
            }
            pending = next;
            previous = active;
            previousWorker = worker;
        }
        if (previous != null) previous.close();
        await(previousWorker);
        synchronized (this) {
            pending = null;
            if (closed) {
                next.close();
                return;
            }
            active = next;
            worker = new Thread(next, "iap-session");
            worker.start();
        }
    }

    @Override public void close() {
        Thread current;
        synchronized (this) {
            closed = true;
            if (pending != null) pending.close();
            if (active != null) active.close();
            current = worker;
        }
        await(current);
    }

    static void await(Thread thread) {
        if (thread == null || thread == Thread.currentThread()) return;
        boolean interrupted = false;
        while (thread.isAlive()) {
            try { thread.join(); } catch (InterruptedException error) { interrupted = true; }
        }
        if (interrupted) Thread.currentThread().interrupt();
    }
}
