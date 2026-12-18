// SPDX-License-Identifier: GPL-3.0-or-later

// TASK_DYLD_INFO layout and count semantics: mach/task_info.h and mach-o/dyld_images.h.
#include "abi.h"
#include <mach/mach.h>
// mach_vm.defs; the iOS SDK exports the entry point without a public mach_vm.h.
extern kern_return_t mach_vm_read_overwrite(vm_map_t, mach_vm_address_t, mach_vm_size_t,
                                           mach_vm_address_t, mach_vm_size_t*);
#include <mach-o/dyld_images.h>
#include <mach-o/loader.h>
#include <stdint.h>
#include <string.h>

static void images(void) {
  task_dyld_info_data_t info = {0};
  mach_msg_type_number_t count = TASK_DYLD_INFO_COUNT;
  kern_return_t kr = task_info(mach_task_self(), TASK_DYLD_INFO, (task_info_t)&info, &count);
  REC("images.kr", "%d", kr);
  REC("images.count", "%u", count);
  REC("images.format", "%d", info.all_image_info_format);
  REC("images.range", "%d", info.all_image_info_addr != 0 && info.all_image_info_size > 0);
  if (kr == KERN_SUCCESS && info.all_image_info_addr) {
    const struct dyld_all_image_infos* images = (const void*)(uintptr_t)info.all_image_info_addr;
    REC("images.populated", "%d", images->version > 0 && images->infoArrayCount > 0 && images->infoArray != NULL);
    REC("images.header", "%d", images->infoArray && images->infoArray[0].imageLoadAddress &&
        images->infoArray[0].imageLoadAddress->magic == 0xfeedfacf);
  }
  struct dyld_all_image_infos copy = {0};
  mach_vm_size_t copied = 0;
  kr = mach_vm_read_overwrite(mach_task_self(), info.all_image_info_addr, sizeof copy,
                             (mach_vm_address_t)(uintptr_t)&copy, &copied);
  REC("read.kr", "%d", kr);
  REC("read.size", "%d", copied == sizeof copy);
  REC("read.populated", "%d", copy.version > 0 && copy.infoArrayCount > 0 && copy.infoArray != NULL);
  copied = 99;
  kr = mach_vm_read_overwrite(mach_task_self(), 0, 0, 0, &copied);
  REC("read.empty.kr", "%d", kr);
  REC("read.empty.size", "%llu", (unsigned long long)copied);
  kr = mach_vm_read_overwrite(mach_task_self(), 0, sizeof copy,
                             (mach_vm_address_t)(uintptr_t)&copy, &copied);
  REC("read.invalid.kr", "%d", kr);
  count = 3;
  kr = task_info(mach_task_self(), TASK_DYLD_INFO, (task_info_t)&info, &count);
  REC("short.kr", "%d", kr);
  count = 4;
  kr = task_info(mach_task_self(), TASK_DYLD_INFO, (task_info_t)&info, &count);
  REC("legacy.kr", "%d", kr);
  REC("legacy.count", "%u", count);
}

static int populated(void) {
  task_dyld_info_data_t info = {0};
  mach_msg_type_number_t count = TASK_DYLD_INFO_COUNT;
  if (task_info(mach_task_self(), TASK_DYLD_INFO, (task_info_t)&info, &count) != KERN_SUCCESS ||
      !info.all_image_info_addr || info.all_image_info_format != TASK_DYLD_ALL_IMAGE_INFO_64) return 1;
  const struct dyld_all_image_infos* images = (const void*)(uintptr_t)info.all_image_info_addr;
  return !(images->version && images->infoArrayCount && images->infoArray);
}

static void child(void) { _exit(populated()); }

int main(int argc, char** argv) {
  if (argc > 1 && !strcmp(argv[1], "exec")) { return populated(); }
  images();
  abi_child("fork", child);
  fflush(stdout);
  pid_t pid = fork();
  if (pid == 0) { execl(argv[0], argv[0], "exec", NULL); _exit(127); }
  int status = 0;
  if (pid > 0 && waitpid(pid, &status, 0) == pid && WIFEXITED(status))
    REC("exec", "%d", WEXITSTATUS(status));
  else REC("exec", "failed");
  ABI_END();
  return 0;
}
