import sys
from pathlib import Path

source = Path(sys.argv[1]) / "lib"
variant = sys.argv[2]
sdk_option = int(sys.argv[3])
opt_in = """#if !defined(__APPLE_USE_RFC_3542) && !defined(__APPLE_USE_RFC_2292)
#define __APPLE_USE_RFC_3542
#endif
"""


def insert(file, anchor, replacement):
    path = source / file
    body = path.read_text()
    assert body.count(anchor) == 1, (path, anchor)
    path.write_text(body.replace(anchor, replacement))


if variant == "file-local":
    insert("cf-socket.c", '#include "curl_setup.h"', opt_in + '#include "curl_setup.h"')
elif variant == "shared-header":
    anchor = "#ifdef __APPLE__\n#include <sys/types.h>"
    insert("curl_setup.h", anchor, "#ifdef __APPLE__\n" + opt_in + "#include <sys/types.h>")
else:
    assert variant == "baseline"

# Use the SDK-derived numeric option for readback only. Exposing its real name
# to the baseline preprocessor would inadvertently enable the code under test.
after = """  if(ctx->addr.family == AF_INET6) {
    int df = -1;
    socklen_t len = sizeof(df);
    int res = getsockopt(ctx->sock, IPPROTO_IPV6, SDK_OPTION, &df, &len);
    int err = res ? errno : 0;
#ifdef IPV6_DONTFRAG
    const int visible = 1;
#else
    const int visible = 0;
#endif
    fprintf(stderr, "DF_READBACK fd=%d port=%d visible=%d rc=%d errno=%d len=%u value=%d\\n",
            (int)ctx->sock, ctx->ip.local_port, visible, res, err, (unsigned)len, df);
  }"""
anchor = "  linux_ip_dontfrag(ctx);"
insert("cf-socket.c", anchor, anchor + "\n" + after.replace("SDK_OPTION", str(sdk_option)))
