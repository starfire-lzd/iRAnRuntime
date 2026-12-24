// SPDX-License-Identifier: GPL-3.0-or-later
#import <Foundation/Foundation.h>
#include <stdatomic.h>
#include "../../guest/runtime-services/device.h"

static atomic_int active[10];
#define SERVICE(name,index,label) \
int runtime_##name##_start(void) { \
    if(!atomic_exchange(&active[index],1))fprintf(stderr,"start:%s\n",label);return 0; \
} \
void runtime_##name##_stop(void) { \
    if(!atomic_exchange(&active[index],0))return;fprintf(stderr,"stop:%s\n",label); \
    if(index==0&&getenv("RUNTIME_TEST_SLOW_DNS_STOP"))dispatch_semaphore_wait(dispatch_semaphore_create(0),DISPATCH_TIME_FOREVER); \
}
SERVICE(dns,0,"dns")
SERVICE(trust,1,"trust")
SERVICE(board,2,"board")
SERVICE(gestalt,3,"gestalt")
SERVICE(location,4,"location")
SERVICE(motion,5,"motion")
SERVICE(permissions,6,"permissions")
SERVICE(text,7,"text")
SERVICE(prompt,8,"prompt")
SERVICE(acc,9,"acc")
void runtime_device_watch(void (*changed)(bool)) { changed(false); }
