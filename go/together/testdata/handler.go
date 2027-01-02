// This file takes the place of gateway/internal/standin/handler.go in the one build of secret_test.go. The server
// behind the injector then says what it got, as digests: its log holds no value.
package standin

import (
	"crypto/sha256"
	"fmt"
	"io"
	"log/slog"
	"net/http"
	"strings"
)

func handler(log *slog.Logger, _ func() []string) http.Handler {
	digest := func(s string) string { return fmt.Sprintf("%x", sha256.Sum256([]byte(s))) }
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		body, err := io.ReadAll(r.Body)
		headers := map[string]string{}
		for name, values := range r.Header {
			headers[name] = digest(strings.Join(values, ","))
		}
		log.Info("upstream", "host", r.Host, "path", r.URL.Path, "query", r.URL.RawQuery, "headers", headers,
			"body", digest(string(body)), "whole", err == nil)
		_, _ = io.WriteString(w, "ok")
	})
}
