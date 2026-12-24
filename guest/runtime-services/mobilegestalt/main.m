// SPDX-License-Identifier: GPL-3.0-or-later
#import <Foundation/Foundation.h>
#include "service.h"

int main(void) {
    @autoreleasepool {
        int error = runtime_gestalt_start();
        if (error) return error;
        dispatch_main();
    }
}
