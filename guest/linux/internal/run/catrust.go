package run

// SystemCABundle is the system certificate bundle that update-ca-certificates
// rebuilds. It holds the run CA once the CA is installed.
const SystemCABundle = "/etc/ssl/certs/ca-certificates.crt"

// caVariables are the variables that point tools which ignore the system
// store at the system bundle. They are set only when a CA was installed for
// the run.
var caVariables = []string{
	"NODE_EXTRA_CA_CERTS", "SSL_CERT_FILE", "REQUESTS_CA_BUNDLE", "CURL_CA_BUNDLE", "GIT_SSL_CAINFO",
}

// applyCATrust sets the CA variables to the system bundle. A value that the
// host gave for one of these names is overridden, not refused: the host is
// trusted, but a later change must not point trust elsewhere by accident.
func applyCATrust(env map[string]string) {
	for _, k := range caVariables {
		env[k] = SystemCABundle
	}
}
