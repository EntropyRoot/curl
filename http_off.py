import json
import shlex
import subprocess
import sys
from pathlib import Path

tmp = Path(sys.argv[1])
commands = json.loads((tmp / "final-build/compile_commands.json").read_text())
row = next(r for r in commands if "libcurl_static.dir/Unity/" in r["file"])
args = shlex.split(row["command"])
output_index = args.index("-o")
del args[output_index:output_index + 2]
args.remove("-c")
args.remove(row["file"])
for variant, expected in [("prior", True), ("final", False)]:
    header = tmp / variant / "lib/curl_setup.h"
    source = f'#include "{header}"\n#include <netinet/in.h>\n'
    process = subprocess.run(args + ["-E", "-dM", "-x", "c", "-"], cwd=row["directory"],
                             input=source, capture_output=True, text=True)
    if process.returncode:
        sys.exit(process.stderr)
    definitions = {line.split()[1] for line in process.stdout.splitlines() if line.startswith("#define ")}
    for required in ("CURL_DISABLE_HTTP", "USE_HTTP3", "USE_IPV6", "BUILDING_LIBCURL"):
        assert required in definitions, (variant, required)
    opted = "__APPLE_USE_RFC_3542" in definitions
    visible = "IPV6_DONTFRAG" in definitions
    print(f"HTTP_DISABLED {variant=} USE_HTTP3=1 USE_IPV6=1 automatic_RFC3542={int(opted)} IPV6_DONTFRAG={int(visible)}")
    assert opted == expected and visible == expected
