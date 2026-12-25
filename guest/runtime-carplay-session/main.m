#define _XOPEN_SOURCE 700
#define _DARWIN_C_SOURCE 1
// SPDX-License-Identifier: GPL-3.0-or-later
// Forward native CarPlay setup requests to the host prompt service.
#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import <unistd.h>
#include "../ipc/unix.h"
#include "../runtime-services/carplay-prompt/prompt-protocol.h"

static IMP g_launch_setup;

static void rt_launch_setup(id self, SEL cmd, id info, id errorHandler) {
    // The director has installed its session semaphore before requesting the UI.
    int fd = runtime_connect_unix("/private/var/tmp/carplay-prompt.sock");
    if (fd < 0) {
        ((void (*)(id, SEL, id, id))g_launch_setup)(self, cmd, info, errorHandler);
        return;
    }
    CP_PromptMessage message = { .magic = CP_PROMPT_MAGIC, .command = CP_PROMPT_CONNECT };
    uint8_t packet[CP_PROMPT_MESSAGE_MIN_BYTES];
    cp_write_PromptMessage(packet, sizeof packet, &message);
    int sent = runtime_write_all(fd, packet, sizeof packet);
    close(fd);
    if (!sent) {
        ((void (*)(id, SEL, id, id))g_launch_setup)(self, cmd, info, errorHandler);
        return;
    }
}

__attribute__((constructor))
static void rt_carplay_session_init(void) {
    Class cls = NSClassFromString(@"CRSetupLauncher");
    SEL selector = sel_registerName("launchCarPlaySetupWithUserInfo:errorHandler:");
    Method method = class_getInstanceMethod(cls, selector);
    if (method)
        g_launch_setup = method_setImplementation(method, (IMP)rt_launch_setup);
}
