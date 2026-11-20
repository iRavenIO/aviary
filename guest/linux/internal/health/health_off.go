//go:build !aviary_health

package health

import "context"

// Enabled tells whether this guest was built with the health loop.
const Enabled = false

// Start does nothing in a product guest. It returns a stop function that does
// nothing either.
func Start(_ context.Context, _ Config) (func(), error) {
	return func() {}, nil
}
