#!/bin/bash
# Spike 1 guest checks. Runs once from cloud-init, prints to the console.
# Every result line starts with "S1 " so the host can pick it out.

out() { echo "S1 $*"; }
up() { cut -d' ' -f1 /proc/uptime; }
prefix() { sed "s/^/S1 $1 /"; }

IF=$(ip -o -4 route show default | awk '{print $5; exit}')
[ -n "$IF" ] || IF=$(ls /sys/class/net | grep -v '^lo$' | head -1)

out "BEGIN uptime=$(up) kernel=$(uname -r) iface=$IF"
out "IFACES $(ls /sys/class/net | tr '\n' ' ')"

# Phase A: the network works.
ip -4 -o addr show | prefix A-ADDR
ip route | prefix A-ROUTE
networkctl status "$IF" --no-pager 2>&1 | grep -E 'State|Address|Gateway|DNS|DHCP' | prefix A-LINK
resolvectl dns "$IF" 2>&1 | prefix A-RESOLVER

resolvectl query example.com 2>&1 | head -4 | prefix A-DNS
out "A-DNS rc=${PIPESTATUS[0]}"

curl -sS -o /tmp/page.html -w 'http=%{http_code} remote=%{remote_ip} tls=%{ssl_verify_result} secs=%{time_total}\n' \
    --max-time 30 https://example.com/ 2>&1 | prefix A-HTTPS
out "A-HTTPS rc=${PIPESTATUS[0]} title=$(grep -o '<title>[^<]*' /tmp/page.html | head -1)"

curl -sS -o /dev/null -w 'http=%{http_code} secs=%{time_total}\n' --connect-timeout 8 --max-time 10 \
    https://1.1.1.1/ 2>&1 | prefix A-TCP-IP
out "A-TCP-IP rc=${PIPESTATUS[0]}"

ping -c 2 -W 2 192.168.127.1 2>&1 | tail -2 | prefix A-PING-GW
ethtool -k "$IF" 2>&1 | grep -E '^(rx-checksumming|tx-checksumming|scatter-gather|tcp-segmentation-offload|generic-segmentation-offload|generic-receive-offload|large-receive-offload|rx-gro-hw):' | tr '\n' ' ' | prefix A-OFFLOAD
echo

# Throughput: the stack alone, then the internet through the stack.
for n in $(seq 1 "${S1_STACK_RUNS:-3}"); do
    curl -sS -o /dev/null -w "run=$n bytes=%{size_download} secs=%{time_total} bytes_per_sec=%{speed_download}\n" \
        --max-time 60 'http://192.168.127.1:8080/?mb=2048' 2>&1 | prefix A-SPEED-STACK
done
for n in $(seq 1 "${S1_WAN_RUNS:-3}"); do
    curl -sS -o /dev/null -w "run=$n bytes=%{size_download} secs=%{time_total} bytes_per_sec=%{speed_download}\n" \
        --max-time 40 "$S1_SPEED_URL" 2>&1 | prefix A-SPEED-WAN
done

out "A-END uptime=$(up)"

# The host may kill the netstack when it sees this line.
out "PHASE-A-DONE"
sleep 15

# Phase B: the same checks again. With the netstack dead they must all fail;
# in a control run they must all pass.
out "B-BEGIN uptime=$(up)"
resolvectl flush-caches
timeout 20 resolvectl query ubuntu.com 2>&1 | head -3 | prefix B-DNS
out "B-DNS rc=${PIPESTATUS[0]}"

curl -sS -o /dev/null -w 'http=%{http_code}\n' --connect-timeout 8 --max-time 10 https://1.1.1.1/ 2>&1 | prefix B-TCP-IP
out "B-TCP-IP rc=${PIPESTATUS[0]}"

curl -sS -o /dev/null -w 'http=%{http_code}\n' --connect-timeout 8 --max-time 20 https://example.com/ 2>&1 | prefix B-HTTPS
out "B-HTTPS rc=${PIPESTATUS[0]}"

ip neigh flush dev "$IF"
ping -c 2 -W 2 192.168.127.1 2>&1 | tail -2 | prefix B-PING-GW
out "B-PING-GW rc=${PIPESTATUS[0]}"

# DHCP last: drop the address and ask again.
ip addr flush dev "$IF"
networkctl reconfigure "$IF"
sleep 20
ip -4 -o addr show dev "$IF" | prefix B-DHCP-ADDR
out "B-DHCP addresses=$(ip -4 -o addr show dev "$IF" | wc -l)"

ip -s link show "$IF" | prefix B-LINK
out "ALIVE uptime=$(up) load=$(cut -d' ' -f1-3 /proc/loadavg)"
out "DONE"
[ -n "$S1_NO_POWEROFF" ] && exit 0
sync
poweroff
# If the guest is still up after half a minute, say what shutdown waits for.
sleep 30
systemctl list-jobs --no-pager 2>&1 | head -20 | prefix SHUTDOWN-JOBS
