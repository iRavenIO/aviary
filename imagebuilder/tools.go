//go:build tools

// Package tools pins modules that later M1 tasks import (plan task 24, approval point D1).
// The build tag keeps this file out of every build; go mod tidy still reads it, so the
// pins stay in go.mod and go.sum. Remove a line once real code imports that module.
package tools

import (
	// Signature check of SHA256SUMS, plan task 25 and ADR 0008.
	_ "github.com/ProtonMail/go-crypto/openpgp"
	// ISO 9660 seed writer, plan task 25.
	_ "github.com/kdomanski/iso9660"
	// qcow2 to RAW conversion, plan task 25.
	_ "github.com/lima-vm/go-qcow2reader"
)
