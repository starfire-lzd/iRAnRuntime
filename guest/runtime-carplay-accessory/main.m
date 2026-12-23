// SPDX-License-Identifier: GPL-3.0-or-later
// Avoid the iAP2 CarPlay availability XPC round-trip in accessoryd.
// The native CarPlay service query is answered by carkitd over CarKit XPC; in
// this runtime the reply never reaches accessoryd before its 5 s timeout.
// Returning true for the two certificate queries keeps the iAP2 pairing flow
// moving so carkitd can continue to the StartSession handshake.
#import <Foundation/Foundation.h>
#import <mach-o/dyld.h>
#import <mach/mach.h>
#import <mach/vm_region.h>
#import <sys/mman.h>
#import <unistd.h>
#import <fcntl.h>
#import <string.h>
#import <libkern/OSCacheControl.h>
#import <dlfcn.h>

static void rt_log(NSString *message) {
    NSString *line = [message stringByAppendingString:@"\n"];
    fprintf(stderr, "[CarPlayAccessory] %s", line.UTF8String);
    int fd = open("/private/var/tmp/carplay-accessory.log", O_WRONLY | O_CREAT | O_APPEND, 0644);
    if (fd < 0) return;
    write(fd, line.UTF8String, strlen(line.UTF8String));
    close(fd);
}

static BOOL rt_patch_return_true(uintptr_t slide, uintptr_t vmaddr, const char *name) {
    (void)slide; (void)vmaddr;
    void *symbol = dlsym(RTLD_DEFAULT, name);
    if (!symbol) {
        NSString *underscored = [NSString stringWithFormat:@"_%s", name];
        symbol = dlsym(RTLD_DEFAULT, underscored.UTF8String);
    }
    if (!symbol) {
        rt_log([NSString stringWithFormat:@"dlsym %s failed (header=%p slide=%p)", name,
                _dyld_get_image_header(0), (void *)slide]);
        return NO;
    }
    uintptr_t address = (uintptr_t)symbol;
    uintptr_t page = address & ~(uintptr_t)0x3fff;
    kern_return_t kr = vm_protect(mach_task_self(), (vm_address_t)page, 0x4000, FALSE,
                                  VM_PROT_READ | VM_PROT_WRITE | VM_PROT_EXECUTE);
    if (kr != KERN_SUCCESS) {
        rt_log([NSString stringWithFormat:@"patch %s failed vm_protect kr=%d address=0x%lx",
                name, kr, (unsigned long)address]);
        return NO;
    }
    uint32_t *code = (uint32_t *)address;
    code[0] = 0x52800020u;  // mov w0, #1
    code[1] = 0xd65f03c0u;  // ret
    __builtin___clear_cache((char *)address, (char *)address + 8);
    vm_protect(mach_task_self(), (vm_address_t)page, 0x4000, FALSE,
               VM_PROT_READ | VM_PROT_EXECUTE);
    rt_log([NSString stringWithFormat:@"patched %s at 0x%lx", name, (unsigned long)address]);
    return YES;
}

__attribute__((constructor))
static void rt_carplay_accessory_init(void) {
    rt_log([NSString stringWithFormat:@"loaded pid=%d", getpid()]);
    uintptr_t slide = (uintptr_t)_dyld_get_image_vmaddr_slide(0);
    rt_log([NSString stringWithFormat:@"header=%p slide=0x%lx", _dyld_get_image_header(0), (unsigned long)slide]);
    rt_patch_return_true(slide, 0x100063e5cUL, "platform_CarPlay_isWirelessCarPlayAllowedForCertSerial");
    rt_patch_return_true(slide, 0x100064008UL, "platform_CarPlay_isCarPlayPairedWithCertSerial");
}
