set -euo pipefail
test "$(git -C curl-src rev-parse HEAD)" = "$BASE"
if [[ $TEST_SDK = 10.15 ]]; then
  sdk="$RUNNER_TEMP/MacOSX10.15.sdk"
  test "$(uname -m)" = x86_64
else
  sdk=$(xcrun --sdk macosx --show-sdk-path)
  test "$(xcrun --sdk macosx --show-sdk-version)" = "$TEST_SDK"
fi
test -d "$sdk"
df=$(printf '#include <netinet/in.h>\n' | xcrun clang -isysroot "$sdk" -D__APPLE_USE_RFC_3542 -dM -E -x c - | awk '$2 == "IPV6_DONTFRAG" {print $3}')
[[ $df =~ ^[0-9]+$ ]]
ssl_formula=$(brew deps libngtcp2 | awk '/^openssl(@|$)/ {print}' | tail -1)
ssl=$(brew --prefix "$ssl_formula")
ngtcp=$(brew --prefix libngtcp2)
nghttp=$(brew --prefix libnghttp3)
export PKG_CONFIG_PATH="$ssl/lib/pkgconfig:$ngtcp/lib/pkgconfig:$nghttp/lib/pkgconfig"
echo "curl=$BASE sdk=$sdk option=$df openssl=$ssl"
pkg-config --modversion openssl libngtcp2 libngtcp2_crypto_ossl libnghttp3
tmp=$RUNNER_TEMP/df-test
mkdir -p "$tmp"
"$ssl/bin/openssl" req -x509 -newkey rsa:2048 -nodes -days 1 -subj /CN=localhost -keyout "$tmp/key.pem" -out "$tmp/cert.pem"
"$RUNNER_TEMP/h3env/bin/python" server.py "$tmp/cert.pem" "$tmp/key.pem" "$tmp/ready" >"$tmp/server.log" 2>&1 &
srv=$!
trap 'kill "$srv" 2>/dev/null || true; cat "$tmp/server.log"' EXIT
for i in {1..50}; do [[ -f "$tmp/ready" ]] && break; sleep .2; done
test -f "$tmp/ready"
for variant in master pr23825 final; do
  echo "::group::Build $variant"
  src="$tmp/$variant"
  build="$src-build"
  git -C curl-src worktree add --detach "$src" "$BASE"
  if [[ $variant != master ]]; then git -C "$src" apply "$PWD/$variant.patch"; fi
  python3 instrument.py "$src" "$variant" "$df"
  git -C "$src" diff --check
  git -C "$src" diff
  cmake -S "$src" -B "$build" -G Ninja -DCMAKE_UNITY_BUILD=ON -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_OSX_SYSROOT="$sdk" -DCMAKE_OSX_ARCHITECTURES="$(uname -m)" -DCMAKE_OSX_DEPLOYMENT_TARGET="$TEST_SDK" \
    -DCMAKE_EXPORT_COMPILE_COMMANDS=ON -DCURL_USE_OPENSSL=ON -DOPENSSL_ROOT_DIR="$ssl" \
    -DCMAKE_PREFIX_PATH="$ssl;$ngtcp;$nghttp" -DUSE_NGTCP2=ON -DBUILD_SHARED_LIBS=OFF \
    -DBUILD_TESTING=OFF -DBUILD_EXAMPLES=OFF -DBUILD_LIBCURL_DOCS=OFF -DBUILD_MISC_DOCS=OFF
  python3 - "$build" <<'PY'
import sys
from pathlib import Path
files = [p for p in Path(sys.argv[1]).rglob("unity*.c") if "/cf-socket.c\"" in p.read_text()]
assert files, "cf-socket.c missing from generated unity sources"
for file in files:
    lines = file.read_text().splitlines()
    a, c = [next(i for i, s in enumerate(lines, 1) if s.endswith("/" + name + '"')) for name in ("api.c", "cf-socket.c")]
    assert a < c
    print(f"{file}: api.c line {a}, cf-socket.c line {c}")
PY
  cmake --build "$build" --target curl --parallel 3
  python3 - "$build/compile_commands.json" "$sdk" <<'PY'
import json, sys
commands = [r["command"] for r in json.load(open(sys.argv[1])) if "libcurl_static.dir/Unity/" in r["file"]]
assert commands and all(sys.argv[2] in cmd for cmd in commands), commands
print("SDK used to compile libcurl:", sys.argv[2])
PY
  exe="$build/src/curl"
  "$exe" -V | tee "$src/version.txt"
  grep '^Features:.*HTTP3' "$src/version.txt"
  echo "::endgroup::"
  for attempt in 1 2 3; do
    trace="$tmp/$variant-$attempt.log"
    result=$("$exe" -q -6 --noproxy '*' --http3-only --insecure --max-time 12 \
      --resolve 'localhost:18443:[::1]' --output "$tmp/body" --silent --show-error \
      --write-out '%{http_version} %{response_code} %{remote_ip}' https://localhost:18443/ 2>"$trace") || { cat "$trace"; exit 1; }
    cat "$trace"
    test "$result" = '3 200 ::1'
    test "$(cat "$tmp/body")" = socket-test
    test "$(grep -c '^DF_READBACK ' "$trace")" = 1
    line=$(grep '^DF_READBACK ' "$trace")
    [[ $line =~ rc=0\ errno=0\ len=4\ value=[01]$ ]]
    echo "$variant attempt=$attempt $result $line" | tee -a "$tmp/results"
  done
done
cat "$tmp/results" >> "$GITHUB_STEP_SUMMARY"
bash mtu.sh "$tmp"
git -C curl-src worktree add --detach "$tmp/prior" "$BASE"
git -C "$tmp/prior" apply "$PWD/scoped.patch"
cmake -S "$tmp/final" -B "$tmp/final-build" -DCURL_DISABLE_HTTP=ON
python3 http_off.py "$tmp"
