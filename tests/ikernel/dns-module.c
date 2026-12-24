// SPDX-License-Identifier: GPL-3.0-or-later
#include <xpc/xpc.h>
#include <dispatch/dispatch.h>
#include <stdint.h>
#include <pthread.h>
#include <stdatomic.h>
#include <sys/types.h>
#include <string.h>
#include <stdlib.h>
#include <arpa/inet.h>

static dispatch_semaphore_t entered, release_query, completed;
static atomic_int delivered;
static uint64_t delivered_id;
static int fake_resolve(const char *name, void *old, size_t *length, void *host, size_t host_length) {
    if (strcmp(name,"net.idroid.resolve4")) return -1;
    if (host_length==4 && !memcmp(host,"slow",4)) {
        dispatch_semaphore_signal(entered);
        dispatch_semaphore_wait(release_query,DISPATCH_TIME_FOREVER);
    }
    uint32_t address=htonl(0x7f000001);memcpy(old,&address,4);*length=4;return 0;
}
static void fake_send(xpc_connection_t peer,xpc_object_t event) {
    (void)peer;
    xpc_object_t results=xpc_dictionary_get_value(event,"results");
    if(!results)abort();
    if(xpc_array_get_count(results)!=2)abort();
    delivered_id=xpc_dictionary_get_uint64(event,"id");
    atomic_fetch_add(&delivered,1);dispatch_semaphore_signal(completed);
}
#define RUNTIME_BUILTIN_SERVICE
#define sysctlbyname fake_resolve
#define xpc_connection_send_message fake_send
#include "../../guest/runtime-services/dns/idroid-dns.c"
#undef sysctlbyname
#undef xpc_connection_send_message

static void check(int value){if(!value)abort();}
static DnsPeer *client(void){
    DnsPeer *value=calloc(1,sizeof *value);atomic_init(&value->references,1);
    pthread_mutex_init(&value->lock,NULL);value->connection=(xpc_connection_t)xpc_dictionary_create(NULL,NULL,0);return value;
}
static xpc_object_t query(const char *name,uint64_t identifier){
    xpc_object_t message=xpc_dictionary_create(NULL,NULL,0), params=xpc_dictionary_create(NULL,NULL,0);
    xpc_dictionary_set_string(message,"command","getaddrinfo");xpc_dictionary_set_uint64(message,"id",identifier);
    xpc_dictionary_set_string(params,"hostname",name);xpc_dictionary_set_value(message,"params",params);xpc_release(params);return message;
}
int main(void){
    dns_work=dispatch_group_create();atomic_store(&dns_stopping,0);
    entered=dispatch_semaphore_create(0);release_query=dispatch_semaphore_create(0);completed=dispatch_semaphore_create(0);
    DnsPeer *a=client(),*b=client();xpc_object_t slow=query("slow",1),fast=query("fast",2);
    answer(a,slow);check(!dispatch_semaphore_wait(entered,dispatch_time(DISPATCH_TIME_NOW,NSEC_PER_SEC)));
    xpc_object_t cancel=xpc_dictionary_create(NULL,NULL,0);xpc_dictionary_set_string(cancel,"command","stop");xpc_dictionary_set_uint64(cancel,"id",1);
    answer(a,cancel);answer(b,fast);
    check(!dispatch_semaphore_wait(completed,dispatch_time(DISPATCH_TIME_NOW,NSEC_PER_SEC)));
    check(atomic_load(&delivered)==1&&delivered_id==2);
    dispatch_semaphore_signal(release_query);check(!dispatch_group_wait(dns_work,dispatch_time(DISPATCH_TIME_NOW,NSEC_PER_SEC)));
    check(atomic_load(&delivered)==1);
    answer(a,slow);check(!dispatch_semaphore_wait(entered,dispatch_time(DISPATCH_TIME_NOW,NSEC_PER_SEC)));
    pthread_mutex_lock(&a->lock);a->closed=1;pthread_mutex_unlock(&a->lock);
    dispatch_semaphore_signal(release_query);check(!dispatch_group_wait(dns_work,dispatch_time(DISPATCH_TIME_NOW,NSEC_PER_SEC)));
    check(atomic_load(&delivered)==1);
    peer_release(a);peer_release(b);xpc_release(slow);xpc_release(fast);xpc_release(cancel);dispatch_release(dns_work);
    return 0;
}
