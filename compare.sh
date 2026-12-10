set -euo pipefail
test "$(git -C curl-src rev-parse HEAD)" = "$BASE"
old_sdk="$RUNNER_TEMP/MacOSX10.15.sdk"
cur_sdk=$(xcrun --show-sdk-path)
test "$(uname -m)" = x86_64
test -d "$old_sdk"

# Numeric IPV6_DONTFRAG value, used only for the readback so the readback
# itself never changes what the code under test can see.
df=$(printf '#include <netinet/in.h>\n' | xcrun clang -isysroot "$old_sdk" -D__APPLE_USE_RFC_3542 -dM -E -x c - | awk '$2 == "IPV6_DONTFRAG" {print $3}')
[[ $df =~ ^[0-9]+$ ]]
cur_df=$(printf '#include <netinet/in.h>\n' | xcrun clang -isysroot "$cur_sdk" -D__APPLE_USE_RFC_3542 -dM -E -x c - | awk '$2 == "IPV6_DONTFRAG" {print $3}')
test "$df" = "$cur_df"
echo "IP_DONTFRAG in 10.15 SDK: $(printf '#include <netinet/in.h>\n' | xcrun clang -isysroot "$old_sdk" -dM -E -x c - | awk '$2 == "IP_DONTFRAG" {print $3}')"
echo "IP_DONTFRAG in current SDK: $(printf '#include <netinet/in.h>\n' | xcrun clang -isysroot "$cur_sdk" -dM -E -x c - | awk '$2 == "IP_DONTFRAG" {print $3}')"

ssl_formula=$(brew deps libngtcp2 | awk '/^openssl(@|$)/ {print}' | tail -1)
ssl=$(brew --prefix "$ssl_formula")
ngtcp=$(brew --prefix libngtcp2)
nghttp=$(brew --prefix libnghttp3)
export PKG_CONFIG_PATH="$ssl/lib/pkgconfig:$ngtcp/lib/pkgconfig:$nghttp/lib/pkgconfig"
echo "curl=$BASE option=$df current_sdk=$cur_sdk openssl=$ssl"

tmp=$RUNNER_TEMP/df-test
mkdir -p "$tmp"
"$ssl/bin/openssl" req -x509 -newkey rsa:2048 -nodes -days 1 -subj /CN=localhost -keyout "$tmp/key.pem" -out "$tmp/cert.pem"
"$RUNNER_TEMP/h3env/bin/python" server.py "$tmp/cert.pem" "$tmp/key.pem" "$tmp/ready" >"$tmp/server.log" 2>&1 &
srv=$!
trap 'kill "$srv" 2>/dev/null || true; cat "$tmp/server.log"' EXIT
for i in {1..50}; do [[ -f "$tmp/ready" ]] && break; sleep .2; done
test -f "$tmp/ready"

: > "$tmp/results"
# variant sdk expected-readback
for spec in "master old 0" "fix old 1" "master cur 1" "fix cur 1"; do
  read -r variant sdkname expect <<<"$spec"
  name="$variant-$sdkname"
  if [[ $sdkname == old ]]; then
    sdk=$old_sdk; sdkflags=(-DCMAKE_OSX_SYSROOT="$old_sdk" -DCMAKE_OSX_DEPLOYMENT_TARGET=10.15)
    sdkcheck='#ifdef IP_DONTFRAG\n#error "expected 10.15 SDK without IP_DONTFRAG"\n#endif\n'
  else
    sdk=$cur_sdk; sdkflags=(-DCMAKE_OSX_SYSROOT="$cur_sdk")
    sdkcheck='#ifndef IP_DONTFRAG\n#error "expected current SDK with IP_DONTFRAG"\n#endif\n'
  fi
  echo "::group::Build $name"
  src="$tmp/$name"
  build="$src-build"
  git -C curl-src worktree add --detach "$src" "$BASE"
  if [[ $variant == fix ]]; then
    git -C "$src" apply "$PWD/fix.patch"
  fi
  python3 - "$src/lib/cf-socket.c" "$df" "$sdkcheck" <<'PY'
import sys
path, opt, check = sys.argv[1], sys.argv[2], sys.argv[3].encode().decode("unicode_escape")
body = open(path).read()
anchor = "  linux_ip_dontfrag(ctx);"
assert body.count(anchor) == 1
readback = """
  if(ctx->addr.family == AF_INET6) {
    int df = -1;
    socklen_t len = sizeof(df);
    int res = getsockopt(ctx->sock, IPPROTO_IPV6, %s, &df, &len);
    int err = res ? errno : 0;
#ifdef IPV6_DONTFRAG
    const int visible = 1;
#else
    const int visible = 0;
#endif
    fprintf(stderr, "DF_READBACK visible=%%d rc=%%d errno=%%d len=%%u value=%%d\\n",
            visible, res, err, (unsigned)len, df);
  }""" % opt
body = body.replace(anchor, check + anchor + readback)
open(path, "w").write(body)
PY
  git -C "$src" diff
  cmake -S "$src" -B "$build" -G Ninja -DCMAKE_UNITY_BUILD=ON -DCMAKE_BUILD_TYPE=Release \
    "${sdkflags[@]}" -DCMAKE_OSX_ARCHITECTURES=x86_64 \
    -DCMAKE_EXPORT_COMPILE_COMMANDS=ON -DCURL_USE_OPENSSL=ON -DOPENSSL_ROOT_DIR="$ssl" \
    -DCMAKE_PREFIX_PATH="$ssl;$ngtcp;$nghttp" -DUSE_NGTCP2=ON -DBUILD_SHARED_LIBS=OFF \
    -DBUILD_TESTING=OFF -DBUILD_EXAMPLES=OFF -DBUILD_LIBCURL_DOCS=OFF -DBUILD_MISC_DOCS=OFF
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
    trace="$tmp/$name-$attempt.log"
    result=$("$exe" -q -6 --noproxy '*' --http3-only --insecure --max-time 12 \
      --resolve 'localhost:18443:[::1]' --output "$tmp/body" --silent --show-error \
      --write-out '%{http_version} %{response_code} %{remote_ip}' https://localhost:18443/ 2>"$trace") || { cat "$trace"; exit 1; }
    cat "$trace"
    test "$result" = '3 200 ::1'
    test "$(cat "$tmp/body")" = socket-test
    test "$(grep -c '^DF_READBACK ' "$trace")" = 1
    line=$(grep '^DF_READBACK ' "$trace")
    [[ $line =~ rc=0\ errno=0\ len=4\ value=([01])$ ]]
    got=${BASH_REMATCH[1]}
    verdict=OK; [[ $got == "$expect" ]] || verdict=UNEXPECTED
    echo "$name attempt=$attempt expect=$expect $line $verdict" | tee -a "$tmp/results"
  done
done
echo '```' >> "$GITHUB_STEP_SUMMARY"
cat "$tmp/results" | tee -a "$GITHUB_STEP_SUMMARY"
echo '```' >> "$GITHUB_STEP_SUMMARY"
! grep -q UNEXPECTED "$tmp/results"
