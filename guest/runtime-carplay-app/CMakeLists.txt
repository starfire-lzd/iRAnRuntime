# SPDX-License-Identifier: GPL-3.0-or-later
add_library(RuntimeCarPlayApp SHARED
    main.m vehicle-templates.m vehicle-navigation.m carplay.m)
set_target_properties(RuntimeCarPlayApp PROPERTIES OSX_ARCHITECTURES arm64e NO_SONAME YES)
target_compile_options(RuntimeCarPlayApp PRIVATE
    -fno-objc-arc -fobjc-weak -O1 -Wno-error
    -Wno-unused-parameter -Wno-deprecated-declarations)
target_link_libraries(RuntimeCarPlayApp PRIVATE
    "-framework Foundation" "-framework UIKit" "-framework CarPlay"
    "-framework MapKit" "-framework CoreGraphics" "-framework QuartzCore")
target_link_options(RuntimeCarPlayApp PRIVATE "-Wl,-install_name,/usr/local/lib/$<TARGET_FILE_NAME:RuntimeCarPlayApp>")
guest_sign(RuntimeCarPlayApp)
