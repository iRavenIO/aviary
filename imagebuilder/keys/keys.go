// Package keys carries the public keys the image builder trusts. They are part of the binary,
// so no key server is asked at run time.
package keys

import _ "embed"

// UbuntuCloudImages is the armoured public key that signs the SHA256SUMS of Ubuntu's cloud
// images: "UEC Image Automatic Signing Key <cdimage@ubuntu.com>" (plan section 1, task 24).
//
//go:embed ubuntu-cloud-images.asc
var UbuntuCloudImages []byte

// UbuntuCloudImagesFingerprint is the fingerprint of UbuntuCloudImages in upper-case hex,
// as recorded in ADR 0008 and plan section 1.
const UbuntuCloudImagesFingerprint = "D2EB44626FDDC30B513D5BB71A5D6C4C7DB87C81"
