// SPDX-License-Identifier: GPL-3.0-or-later
#import <Foundation/Foundation.h>
#include <stdatomic.h>
#include <pthread.h>
#include "../../guest/runtime-services/builtins.h"

static dispatch_semaphore_t dns_entered, dns_release, dns_stopped, trust_stopped;
static atomic_int dns_running, trust_running, board_running, gestalt_running, location_running, motion_running, permissions_running, text_running, prompt_running, acc_running;
enum { SERVICE_COUNT = 10 };
static atomic_int motion_starts, prompt_starts, acc_starts, stop_count;
static pthread_mutex_t stop_lock = PTHREAD_MUTEX_INITIALIZER;
static BOOL recording;
static int stop_order[SERVICE_COUNT];
static void record_stop(int service) {
    pthread_mutex_lock(&stop_lock);
    if (recording) {
        int index = atomic_load(&stop_count);
        if (index >= SERVICE_COUNT) abort();
        stop_order[index] = service;
        atomic_store(&stop_count, index + 1);
    }
    pthread_mutex_unlock(&stop_lock);
}
int runtime_dns_start(void) {
    if (atomic_exchange(&dns_running,1)) return 0;
    dispatch_semaphore_signal(dns_entered);
    dispatch_semaphore_wait(dns_release,DISPATCH_TIME_FOREVER);
    return 0;
}
void runtime_dns_stop(void) { if(atomic_exchange(&dns_running,0)){record_stop(0);dispatch_semaphore_signal(dns_stopped);} }
int runtime_trust_start(void) { atomic_store(&trust_running,1);return 0; }
void runtime_trust_stop(void) { if(atomic_exchange(&trust_running,0)){record_stop(1);dispatch_semaphore_signal(trust_stopped);} }
int runtime_board_start(void) { atomic_store(&board_running,1);return 0; }
void runtime_board_stop(void) { if(atomic_exchange(&board_running,0))record_stop(2); }
int runtime_gestalt_start(void) { atomic_store(&gestalt_running,1);return 0; }
void runtime_gestalt_stop(void) { if(atomic_exchange(&gestalt_running,0))record_stop(3); }
int runtime_location_start(void) { atomic_store(&location_running,1);return 0; }
void runtime_location_stop(void) { if(atomic_exchange(&location_running,0))record_stop(4); }
int runtime_motion_start(void) { if(!atomic_exchange(&motion_running,1))atomic_fetch_add(&motion_starts,1);return 0; }
void runtime_motion_stop(void) { if(atomic_exchange(&motion_running,0))record_stop(5); }
int runtime_permissions_start(void) { atomic_store(&permissions_running,1);return 0; }
void runtime_permissions_stop(void) { if(atomic_exchange(&permissions_running,0))record_stop(6); }
int runtime_text_start(void) { atomic_store(&text_running,1);return 0; }
void runtime_text_stop(void) { if(atomic_exchange(&text_running,0))record_stop(7); }
int runtime_prompt_start(void) { if(!atomic_exchange(&prompt_running,1))atomic_fetch_add(&prompt_starts,1);return 0; }
void runtime_prompt_stop(void) { if(atomic_exchange(&prompt_running,0))record_stop(8); }
int runtime_acc_start(void) { if(!atomic_exchange(&acc_running,1))atomic_fetch_add(&acc_starts,1);return 0; }
void runtime_acc_stop(void) { if(atomic_exchange(&acc_running,0))record_stop(9); }
static void check(BOOL value) { if(!value)abort(); }
static void await(BOOL (^ready)(void)) {
    for(int i=0;i<1000&&!ready();++i)usleep(1000);
    check(ready());
}
int main(void) {
    @autoreleasepool {
        dns_entered=dispatch_semaphore_create(0);dns_release=dispatch_semaphore_create(0);
        dns_stopped=dispatch_semaphore_create(0);trust_stopped=dispatch_semaphore_create(0);
        check(runtime_builtin_handles("com.apple.runningboard")&&runtime_builtin_handles("com.apple.mobilegestalt.xpc"));
        check(!runtime_builtin_handles("other")&&runtime_builtin_start("other")==ENOENT);
        runtime_services_device(false);
        runtime_services_start();
        check(!dispatch_semaphore_wait(dns_entered,dispatch_time(DISPATCH_TIME_NOW,NSEC_PER_SEC)));
        await(^BOOL{return atomic_load(&trust_running)&&atomic_load(&board_running)&&atomic_load(&gestalt_running)&&atomic_load(&location_running)&&atomic_load(&motion_running)&&atomic_load(&permissions_running)&&atomic_load(&text_running);});
        check(runtime_builtin_handles("com.apple.locationd.registration")&&runtime_builtin_handles("com.apple.locationd.synchronous"));
        check(runtime_builtin_handles("dev.iosruntime.motion")&&atomic_load(&motion_starts)==1);
        check(runtime_builtin_handles("com.apple.SharingServices"));
        check(!atomic_load(&prompt_running)&&!atomic_load(&acc_running));
        runtime_builtin_stop("com.apple.remote-text-editing-legacy");
        await(^BOOL{return !atomic_load(&text_running);});
        check(atomic_load(&board_running)&&atomic_load(&location_running)&&atomic_load(&motion_running));
        check(runtime_builtin_start("com.apple.remote-text-editing-legacy")==0);
        await(^BOOL{return atomic_load(&text_running);});
        runtime_builtin_stop("com.apple.locationd.synchronous");
        await(^BOOL{return !atomic_load(&location_running);});
        check(runtime_builtin_start("com.apple.locationd.synchronous")==0);
        await(^BOOL{return atomic_load(&location_running);});
        check(atomic_load(&trust_running)&&atomic_load(&board_running)&&atomic_load(&gestalt_running)&&atomic_load(&motion_running));
        runtime_builtin_stop("dev.iosruntime.motion");
        await(^BOOL{return !atomic_load(&motion_running);});
        check(atomic_load(&location_running));
        check(runtime_builtin_start("dev.iosruntime.motion")==0);
        await(^BOOL{return atomic_load(&motion_running)&&atomic_load(&motion_starts)==2;});
        runtime_services_device(true);runtime_services_device(true);
        await(^BOOL{return atomic_load(&prompt_running)&&atomic_load(&acc_running);});
        check(atomic_load(&prompt_starts)==1&&atomic_load(&acc_starts)==1&&atomic_load(&motion_starts)==2);
        runtime_services_device(false);runtime_services_device(false);
        await(^BOOL{return !atomic_load(&prompt_running)&&!atomic_load(&acc_running);});
        check(atomic_load(&trust_running)&&atomic_load(&board_running)&&atomic_load(&gestalt_running)&&atomic_load(&motion_running));
        runtime_services_device(true);
        await(^BOOL{return atomic_load(&prompt_starts)==2&&atomic_load(&acc_starts)==2;});
        runtime_builtin_stop("com.apple.dnssd.service");
        check(dispatch_semaphore_wait(dns_stopped,dispatch_time(DISPATCH_TIME_NOW,20*NSEC_PER_MSEC))!=0);
        check(atomic_load(&trust_running)==1);
        dispatch_semaphore_signal(dns_release);
        check(!dispatch_semaphore_wait(dns_stopped,dispatch_time(DISPATCH_TIME_NOW,NSEC_PER_SEC)));
        check(runtime_builtin_start("com.apple.dnssd.service")==0);
        check(!dispatch_semaphore_wait(dns_entered,dispatch_time(DISPATCH_TIME_NOW,NSEC_PER_SEC)));
        pthread_mutex_lock(&stop_lock);
        atomic_store(&stop_count,0);recording=YES;
        pthread_mutex_unlock(&stop_lock);
        runtime_builtins_stop();runtime_builtins_stop();
        check(!runtime_builtins_stopped()&&runtime_builtin_start("com.apple.trustd")==ECANCELED);
        check(!dispatch_semaphore_wait(trust_stopped,dispatch_time(DISPATCH_TIME_NOW,NSEC_PER_SEC)));
        check(atomic_load(&stop_count)==SERVICE_COUNT-1);
        dispatch_semaphore_signal(dns_release);
        check(!dispatch_semaphore_wait(dns_stopped,dispatch_time(DISPATCH_TIME_NOW,NSEC_PER_SEC)));
        await(^BOOL{return runtime_builtins_stopped();});
        pthread_mutex_lock(&stop_lock);
        check(atomic_load(&stop_count)==SERVICE_COUNT);
        for(int i=0;i<SERVICE_COUNT;++i)check(stop_order[i]==SERVICE_COUNT-1-i);
        recording=NO;
        pthread_mutex_unlock(&stop_lock);
        runtime_services_device(false);runtime_services_device(true);
        check(atomic_load(&prompt_starts)==2&&atomic_load(&acc_starts)==2);
    }
    return 0;
}
