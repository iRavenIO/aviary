//go:build aviary_devrelay

package main

import (
	"log/slog"

	"gitlab.com/koushamad/aviary/gateway/internal/devrelay"
	"gitlab.com/koushamad/aviary/gateway/internal/netstack"
)

// relayBuilt says whether this build holds the development relay.
const relayBuilt = true

// installRelay adds the development relay to n.
func installRelay(n *netstack.Netstack, logger *slog.Logger) error {
	r := &devrelay.Relay{Logger: logger}
	return r.Install(n)
}
