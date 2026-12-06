set -euo pipefail
tmp=$1
orig=$(ifconfig lo0 | awk '/mtu/{for(i=1;i<=NF;i++) if($i=="mtu") {print $(i+1); exit}}')
[[ $orig =~ ^[0-9]+$ ]]
cap=
pidfile="$tmp/capture.pid"
stopcap() {
  if [[ -n "$cap" ]]; then
    real=$(cat "$pidfile")
    if [[ $(ps -p "$real" -o comm=) == *tcpdump* ]]; then
      sudo kill -TERM "$real" || true
      for i in {1..40}; do
        if ! sudo kill -0 "$real" 2>/dev/null; then break; fi
        sleep .1
      done
      if [[ $(ps -p "$real" -o comm=) == *tcpdump* ]]; then
        sudo kill -KILL "$real" || true
      fi
    fi
    wait "$cap" || true
    cap=
  fi
}
cleanup() { stopcap; sudo ifconfig lo0 mtu "$orig"; }
trap cleanup EXIT
sudo ifconfig lo0 mtu 1280
ifconfig lo0
route -n get -inet6 ::1
for variant in master pr23825 final; do
  pcap="$tmp/$variant.pcap"
  capturelog="$tmp/$variant.capturelog"
  sudo sh -c 'echo $$ > "$1"; exec /usr/sbin/tcpdump -U -i lo0 -n -s 0 -w "$2" "ip6 and host ::1"' sh "$pidfile" "$pcap" 2>"$capturelog" &
  cap=$!
  for i in {1..50}; do if grep -q 'listening on' "$capturelog"; then break; fi; sleep .1; done
  grep 'listening on' "$capturelog"
  for attempt in 1 2 3; do
    trace="$tmp/$variant-mtu-$attempt.log"
    rc=0
    result=$("$tmp/$variant-build/src/curl" -q -6 --noproxy '*' --http3-only --insecure --max-time 10 \
      --resolve 'localhost:18443:[::1]' --output "$tmp/body" --silent --show-error \
      --write-out '%{http_version} %{response_code} %{remote_ip}' https://localhost:18443/ 2>"$trace") || rc=$?
    cat "$trace"
    large=$(awk '/DF_LARGE_SEND/{n++} END{print n+0}' "$trace")
    oversize=$(awk '/DF_EMSGSIZE/{n++} END{print n+0}' "$trace")
    echo "LOW_MTU variant=$variant try=$attempt curl_rc=$rc transfer=($result) oversized_sends=$large EMSGSIZE=$oversize" | tee -a "$GITHUB_STEP_SUMMARY"
  done
  sleep 1
  stopcap
  cat "$capturelog"
  # First outgoing fragment with a UDP destination port matching our HTTP/3 server.
  sudo tcpdump -nnr "$pcap" 'ip6[6] = 44 and ip6[40] = 17 and (ip6[42:2] & 0xfff8) = 0 and ip6[50:2] = 18443' > "$tmp/$variant.first"
  count=$(wc -l < "$tmp/$variant.first" | tr -d ' ')
  cat "$tmp/$variant.first"
  echo "CAPTURE variant=$variant client_first_fragments=$count" | tee -a "$GITHUB_STEP_SUMMARY"
done
