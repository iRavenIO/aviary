// Spike 1 netstack, copied unchanged into spike 2. Throwaway code.
//
// Serves one guest from gVisor's tcpip stack through gvisor-tap-vsock:
// DHCP, DNS (forwarded to the Mac's resolver) and outbound TCP relayed to
// the real network. The guest's frames arrive on an inherited datagram
// socket, one Ethernet frame per datagram.
package main

import (
	"context"
	"flag"
	"log"
	"net"
	"net/http"
	"os"
	"strconv"
	"syscall"

	"github.com/containers/gvisor-tap-vsock/pkg/types"
	"github.com/containers/gvisor-tap-vsock/pkg/virtualnetwork"
)

const (
	subnet    = "192.168.127.0/24"
	gatewayIP = "192.168.127.1"
	guestIP   = "192.168.127.2"
)

func main() {
	fd := flag.Int("fd", 3, "inherited datagram socket to the VM")
	mac := flag.String("mac", "", "guest MAC address, for a fixed lease")
	pcap := flag.String("pcap", "", "write every frame to this capture file (debugging only)")
	flag.Parse()
	log.SetFlags(log.Ltime | log.Lmicroseconds)

	for _, opt := range []struct{ name, value int }{
		{syscall.SO_SNDBUF, 1 << 20},
		{syscall.SO_RCVBUF, 4 << 20},
	} {
		if err := syscall.SetsockoptInt(*fd, syscall.SOL_SOCKET, opt.name, opt.value); err != nil {
			log.Printf("setsockopt %d: %v", opt.name, err)
		}
	}

	file := os.NewFile(uintptr(*fd), "vm-net")
	conn, err := net.FileConn(file)
	if err != nil {
		log.Fatalf("socket: %v", err)
	}
	file.Close()

	config := types.Configuration{
		MTU:               1500,
		Subnet:            subnet,
		GatewayIP:         gatewayIP,
		GatewayMacAddress: "5a:94:ef:e4:0c:dd",
		Protocol:          types.VfkitProtocol,
	}
	config.CaptureFile = *pcap
	if *mac != "" {
		config.DHCPStaticLeases = map[string]string{guestIP: *mac}
	}
	vn, err := virtualnetwork.New(&config)
	if err != nil {
		log.Fatalf("virtual network: %v", err)
	}

	// A sink inside the stack, to measure the stack without the internet.
	ln, err := vn.Listen("tcp", gatewayIP+":8080")
	if err != nil {
		log.Fatalf("listen: %v", err)
	}
	go func() {
		log.Fatal(http.Serve(ln, http.HandlerFunc(zeros)))
	}()

	log.Printf("netstack ready, pid %d, gateway %s", os.Getpid(), gatewayIP)
	err = vn.AcceptVfkit(context.Background(), conn)
	log.Fatalf("guest link ended: %v", err)
}

// zeros sends ?mb= mebibytes of zero bytes.
func zeros(w http.ResponseWriter, r *http.Request) {
	mb, err := strconv.Atoi(r.URL.Query().Get("mb"))
	if err != nil || mb <= 0 {
		mb = 1024
	}
	w.Header().Set("Content-Type", "application/octet-stream")
	w.Header().Set("Content-Length", strconv.FormatInt(int64(mb)<<20, 10))
	chunk := make([]byte, 1<<20)
	for i := 0; i < mb; i++ {
		if _, err := w.Write(chunk); err != nil {
			return
		}
	}
}
