// SPDX-License-Identifier: GPL-3.0-or-later
#include <xpc/xpc.h>
#include <Block.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdlib.h>
#include <unistd.h>
#include "../../guest/xpc/listener.h"

typedef struct {
    int kind;
    atomic_int references;
    dispatch_queue_t queue;
    xpc_handler_t handler;
    bool canceled;
} Connection;
static Connection *latest;
static atomic_int connections, opened, messages, closed;
static RuntimeXpcListener *stop_in_message;
static int dictionary;
static void check(bool value) { if (!value) abort(); }

xpc_type_t xpc_get_type(xpc_object_t object) {
    if (object == XPC_ERROR_CONNECTION_INVALID) return XPC_TYPE_ERROR;
    return object == (xpc_object_t)&dictionary ? XPC_TYPE_DICTIONARY : XPC_TYPE_CONNECTION;
}
xpc_object_t xpc_retain(xpc_object_t object) {
    atomic_fetch_add(&((Connection *)object)->references,1);return object;
}
void xpc_release(xpc_object_t object) {
    Connection *value=(Connection *)object;
    if(atomic_fetch_sub(&value->references,1)!=1)return;
    if(value->handler)Block_release(value->handler);
    if(value->queue)dispatch_release(value->queue);
    atomic_fetch_sub(&connections,1);free(value);
}
static Connection *make_connection(void) {
    Connection *value=calloc(1,sizeof *value);atomic_init(&value->references,1);atomic_fetch_add(&connections,1);return value;
}
void xpc_connection_set_target_queue(xpc_connection_t connection,dispatch_queue_t queue) {
    Connection *value=(Connection *)connection;if(value->queue)dispatch_release(value->queue);
    value->queue=queue;if(queue)dispatch_retain(queue);
}
xpc_connection_t xpc_connection_create_mach_service(const char *name,dispatch_queue_t queue,uint64_t flags) {
    (void)name;check(flags==XPC_CONNECTION_MACH_SERVICE_LISTENER);
    latest=make_connection();xpc_connection_set_target_queue((xpc_connection_t)latest,queue);return (xpc_connection_t)latest;
}
void xpc_connection_set_event_handler(xpc_connection_t connection,xpc_handler_t handler) {
    Connection *value=(Connection *)connection;
    if(value->handler)Block_release(value->handler);value->handler=Block_copy(handler);
}
void xpc_connection_resume(xpc_connection_t connection) { (void)connection; }
void xpc_connection_cancel(xpc_connection_t connection) {
    Connection *value=(Connection *)connection;
    if(value->canceled)return;value->canceled=true;xpc_retain((xpc_object_t)value);
    dispatch_async(value->queue,^{value->handler(XPC_ERROR_CONNECTION_INVALID);xpc_release((xpc_object_t)value);});
}
static void *open_peer(xpc_connection_t peer,void *context) {
    (void)peer;atomic_fetch_add(&opened,1);return context;
}
static void receive(void *context,xpc_object_t event) {
    check(context==&dictionary&&event==(xpc_object_t)&dictionary);atomic_fetch_add(&messages,1);
    if(stop_in_message){RuntimeXpcListener *value=stop_in_message;stop_in_message=NULL;runtime_xpc_listener_stop(value);}
}
static void close_peer(void *context) { check(context==&dictionary);atomic_fetch_add(&closed,1); }
static Connection *connect_peer(Connection *listener) {
    Connection *peer=make_connection();
    dispatch_sync(listener->queue,^{listener->handler((xpc_object_t)peer);});return peer;
}
static void send_message(Connection *peer) {
    dispatch_sync(peer->queue,^{if(!peer->canceled)peer->handler((xpc_object_t)&dictionary);});
}
static void await_release(int count) {
    for(int i=0;i<1000&&atomic_load(&connections)!=count;i++)usleep(1000);
    check(atomic_load(&connections)==count);
}
int main(void) {
    RuntimeXpcCallbacks callbacks={open_peer,receive,close_peer};int error=-1;
    RuntimeXpcListener *dns=runtime_xpc_listener_start("dns","dns.queue",&callbacks,&dictionary,&error);check(dns&&error==0);
    Connection *dns_listener=latest,*a=connect_peer(dns_listener),*b=connect_peer(dns_listener);
    check(runtime_xpc_listener_queue(dns)==dns_listener->queue);send_message(a);send_message(b);
    RuntimeXpcListener *trust=runtime_xpc_listener_start("trust","trust.queue",&callbacks,&dictionary,&error);check(trust);
    Connection *trust_listener=latest,*c=connect_peer(trust_listener);send_message(c);
    runtime_xpc_listener_stop(dns);check(atomic_load(&closed)==2&&!c->canceled);
    xpc_release((xpc_object_t)a);xpc_release((xpc_object_t)b);send_message(c);
    check(atomic_load(&messages)==4);
    stop_in_message=trust;send_message(c);xpc_release((xpc_object_t)c);
    await_release(0);check(atomic_load(&opened)==3&&atomic_load(&closed)==3);
    RuntimeXpcListener *again=runtime_xpc_listener_start("dns","dns.restart",&callbacks,&dictionary,&error);check(again);
    Connection *next=connect_peer(latest);send_message(next);runtime_xpc_listener_stop(again);xpc_release((xpc_object_t)next);
    await_release(0);check(atomic_load(&opened)==4&&atomic_load(&closed)==4);
    return 0;
}
