// SPDX-License-Identifier: GPL-3.0-or-later

// mach_make_memory_entry_64 extracts an entry without changing the source's VM
// protection (mach/mach_vm.defs and mach/vm_region.h).
#include "abi.h"
#include <mach/mach.h>
#include <stdint.h>
extern kern_return_t mach_vm_allocate(vm_map_t, mach_vm_address_t*, mach_vm_size_t, int);
extern kern_return_t mach_vm_protect(vm_map_t, mach_vm_address_t, mach_vm_size_t, boolean_t, vm_prot_t);
extern kern_return_t mach_vm_region(vm_map_t, mach_vm_address_t*, mach_vm_size_t*, vm_region_flavor_t,
                                    vm_region_info_t, mach_msg_type_number_t*, mach_port_t*);

static vm_prot_t protection(mach_vm_address_t address) {
  mach_vm_size_t size = 0;
  vm_region_basic_info_data_64_t info = {0};
  mach_msg_type_number_t count = VM_REGION_BASIC_INFO_COUNT_64;
  mach_port_t object = MACH_PORT_NULL;
  kern_return_t kr = mach_vm_region(mach_task_self(), &address, &size, VM_REGION_BASIC_INFO_64,
                                    (vm_region_info_t)&info, &count, &object);
  if (object) mach_port_deallocate(mach_task_self(), object);
  return kr ? -1 : info.protection;
}

__attribute__((noinline)) static int executable(void) { return 42; }
static void text_entry(void) {
  memory_object_size_t size = vm_page_size;
  memory_object_offset_t address = (uintptr_t)executable & ~((uintptr_t)vm_page_size - 1);
  vm_prot_t before = protection(address);
  mach_port_t entry = MACH_PORT_NULL;
  kern_return_t kr = mach_make_memory_entry_64(mach_task_self(), &size, address, VM_PROT_READ, &entry, MACH_PORT_NULL);
  REC("text.entry", "%d", kr);
  REC("text.protection", "%d", protection(address) == before);
  int (*volatile function)(void) = executable;
  REC("text.execution", "%d", function());
  if (entry) mach_port_deallocate(mach_task_self(), entry);
}

int main(void) {
  for (int i = 0; i < 2; ++i) {
    mach_vm_address_t address = 0;
    mach_vm_allocate(mach_task_self(), &address, vm_page_size, VM_FLAGS_ANYWHERE);
    vm_prot_t prot = i ? VM_PROT_READ : VM_PROT_READ | VM_PROT_WRITE;
    mach_vm_protect(mach_task_self(), address, vm_page_size, FALSE, prot);
    memory_object_size_t size = vm_page_size;
    mach_port_t entry = MACH_PORT_NULL;
    kern_return_t kr = mach_make_memory_entry_64(mach_task_self(), &size, address, VM_PROT_READ, &entry, MACH_PORT_NULL);
    REC(i ? "readonly.entry" : "writable.entry", "%d", kr);
    REC(i ? "readonly.protection" : "writable.protection", "%d", protection(address) == prot);
    if (entry) mach_port_deallocate(mach_task_self(), entry);
  }
  abi_child("text.child", text_entry);
  ABI_END();
  return 0;
}
