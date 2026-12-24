# SPDX-License-Identifier: GPL-3.0-or-later
from pathlib import Path
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
KERNEL = ROOT / 'app/src/main/cpp/kernel'


class ProcessSuspensionTest(unittest.TestCase):
    def test_guest_gate_keeps_host_calls_running_and_resumes_nested_requests(self):
        signals = (KERNEL / 'signals.cpp').read_text()
        gate = signals[signals.index('void leave_guest_execution('):signals.index('// Darwin arm64 signal ABI structures')].replace('ucontext_t*', 'void*')
        harness = r'''
#include "process_execution.h"
#include <cassert>
#include <atomic>
#include <chrono>
#include <condition_variable>
#include <cstdint>
#include <mutex>
#include <pthread.h>
#include <thread>
struct ThreadHost { int32_t guest_execution=0, suspend_count=0, terminating=0; };
std::mutex wake_lock, shared_kernel_lock;
std::condition_variable wake;
int32_t requests=0;
std::atomic<int> terminated{0};
idroid::proc::ProcessExecution execution;
int32_t load(const int32_t* value) { return __atomic_load_n(value,__ATOMIC_SEQ_CST); }
namespace proc {
void wait_cpu_budget(ThreadHost*) {}
bool begin_guest_execution() { return execution.enter(requests); }
void end_guest_execution() { execution.leave(); wake.notify_all(); }
void wait_process_resume(const ThreadHost* thread) {
    std::unique_lock<std::mutex> lock(wake_lock);
    wake.wait(lock,[&] { return !load(&requests) || load(&thread->terminating) || load(&thread->suspend_count); });
}
}
void park(ThreadHost* thread,void*) {
    std::unique_lock<std::mutex> lock(wake_lock);
    wake.wait(lock,[&] { return !load(&thread->suspend_count) || load(&thread->terminating); });
    if(load(&thread->terminating)) { ++terminated; pthread_exit(nullptr); }
}
'''
        checks = r'''
void publish(std::atomic<bool>& value) {
    std::lock_guard<std::mutex> lock(wake_lock); value=true; wake.notify_all();
}
void change_requests(int delta) {
    std::lock_guard<std::mutex> lock(wake_lock);
    __atomic_add_fetch(&requests,delta,__ATOMIC_SEQ_CST); wake.notify_all();
}
template<class Predicate> void await(Predicate ready) {
    std::unique_lock<std::mutex> lock(wake_lock);
    assert(wake.wait_for(lock,std::chrono::seconds(3),ready));
}
int main() {
    std::atomic<bool> in_kernel{false}, allow_finish{false}, kernel_finished{false};
    std::atomic<bool> user_resumed{false}, new_guest_attempted{false}, new_guest_ran{false};
    ThreadHost existing, new_guest;
    std::thread syscall_thread([&] {
        enter_guest_execution(&existing,nullptr);
        assert(execution.active()==1);
        leave_guest_execution(&existing);
        {
            std::lock_guard<std::mutex> held(shared_kernel_lock);
            publish(in_kernel);
            await([&] { return allow_finish.load(); });
        }
        publish(kernel_finished);
        enter_guest_execution(&existing,nullptr);
        user_resumed=true;
        leave_guest_execution(&existing);
    });
    await([&] { return in_kernel.load(); });
    change_requests(2);
    assert(execution.active()==0);
    std::thread new_thread([&] {
        publish(new_guest_attempted);
        enter_guest_execution(&new_guest,nullptr);
        new_guest_ran=true;
        leave_guest_execution(&new_guest);
    });
    await([&] { return new_guest_attempted.load(); });
    publish(allow_finish);
    await([&] { return kernel_finished.load(); });
    // A paused application cannot strand this shared lock in a host syscall.
    { std::lock_guard<std::mutex> other_process(shared_kernel_lock); }
    assert(!user_resumed && !new_guest_ran && execution.active()==0);
    change_requests(-1);
    assert(!execution.enter(requests));
    assert(execution.active()==0);
    // The manager's own process has no suspension request.
    idroid::proc::ProcessExecution manager; int32_t manager_requests=0;
    assert(manager.enter(manager_requests)); manager.leave();
    change_requests(-1);
    syscall_thread.join(); new_thread.join();
    assert(user_resumed && new_guest_ran && execution.active()==0);
    ThreadHost ending;
    std::atomic<bool> attempted{false};
    change_requests(1);
    std::thread ending_thread([&] {
        publish(attempted);
        enter_guest_execution(&ending,nullptr);
        assert(false);
    });
    await([&] { return attempted.load(); });
    { std::lock_guard<std::mutex> lock(wake_lock);
      __atomic_store_n(&ending.terminating,1,__ATOMIC_SEQ_CST); wake.notify_all(); }
    ending_thread.join();
    assert(terminated==1 && execution.active()==0);
    return 0;
}
'''
        with tempfile.TemporaryDirectory() as directory:
            work = Path(directory)
            (work / 'check.cpp').write_text(harness + gate + checks)
            result = subprocess.run(['c++', '-std=c++20', '-Wall', '-Wextra', '-Werror', '-pthread',
                                     '-I', str(KERNEL), str(work / 'check.cpp'), '-o', str(work / 'check')],
                                    capture_output=True, text=True)
            self.assertEqual(result.returncode, 0, result.stderr)
            result = subprocess.run([str(work / 'check')], capture_output=True, text=True, timeout=10)
            self.assertEqual(result.returncode, 0, result.stderr)

    def test_kernel_entry_points_use_guest_safe_points_and_active_acknowledgement(self):
        proc = (KERNEL / 'proc.cpp').read_text()
        signals = (KERNEL / 'signals.cpp').read_text()
        entry = (KERNEL / 'entry.S').read_text()
        suspend = proc[proc.index('trap::Sys suspend_resume('):proc.index('int task_suspend_resume(')]
        self.assertIn('p.execution.active() == 0', suspend)
        self.assertIn('notify_process_suspend(host)', suspend)
        self.assertIn('d::ETIMEDOUT_', suspend)
        self.assertNotIn('SIGSTOP', suspend)
        wait = proc[proc.index('void wait_process_resume('):proc.index('static void notify_process_suspend(')]
        self.assertIn('sequence, -1', wait)
        self.assertIn('thread->terminating', wait)
        self.assertIn('thread->suspend_count', wait)
        self.assertIn('vm::in_guest(pc)) stop_if_suspended', signals)
        self.assertIn('leave_guest_execution(th);\n  th->in_call', signals)
        self.assertIn('enter_guest_execution(th, uc);', signals)
        self.assertIn('enter_guest_execution(th, nullptr);', signals)
        self.assertIn('proc::wake_process_suspend();', signals)
        self.assertIn('TH_PROCESS_SUSPEND', entry)
        self.assertIn('[x17, #TH_PROCESS_SUSPEND]', entry)


if __name__ == '__main__':
    unittest.main()
