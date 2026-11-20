//go:build !aviary_devrelay

package main

import (
	"log/slog"

	"gitlab.com/koushamad/aviary/gateway/internal/netstack"
)

// relayBuilt says whether this build holds the development relay. Without
// the build tag it does not: the netstack answers DHCP and nothing else.
const relayBuilt = false

// installRelay does nothing in a build without the relay.
func installRelay(*netstack.Netstack, *slog.Logger) error { return nil }
