// SPDX-License-Identifier: GPL-3.0-or-later
#pragma once

namespace idroid::hostlink {

// Optional diagnostic TCP listener; honors IDROID_PANEL_BIND.
int listen_tcp(int port, int backlog, const char* name, bool retry = false);

}  // namespace idroid::hostlink
