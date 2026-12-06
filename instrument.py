import os
import sys
from pathlib import Path

source = Path(sys.argv[1]) / "lib"
variant = sys.argv[2]
sdk_option = int(sys.argv[3])


def insert(file, anchor, replacement):
    path = source / file
    body = path.read_text()
    assert body.count(anchor) == 1, (path, anchor)
    path.write_text(body.replace(anchor, replacement))


assert variant in ("master", "pr23825", "final")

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

anchor = "  linux_ip_dontfrag(ctx);"
if os.environ["TEST_SDK"] == "10.15":
    insert("cf-socket.c", anchor, '#ifdef IP_DONTFRAG\n#error "expected Catalina SDK without IP_DONTFRAG"\n#endif\n' + anchor)
anchor = "    case SOCKEMSGSIZE:"
insert("vquic/vquic.c", anchor, anchor + '\n      fprintf(stderr, "DF_EMSGSIZE len=%zu\\n", pktlen);')
anchor = "  while((rv = sendmsg(qctx->sockfd, &msg, 0))"
insert("vquic/vquic.c", anchor, '  if(pktlen > 1232)\n    fprintf(stderr, "DF_LARGE_SEND len=%zu\\n", pktlen);\n' + anchor)
