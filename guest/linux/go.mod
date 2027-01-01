module github.com/iRavenIO/aviary/guest/linux

go 1.26.0

require (
	github.com/iRavenIO/aviary/go/files v0.0.0
	github.com/iRavenIO/aviary/go/link v0.0.0
	github.com/mdlayher/vsock v1.4.0
	golang.org/x/net v0.62.0
	golang.org/x/sys v0.49.0
)

require (
	github.com/mdlayher/socket v0.8.0 // indirect
	golang.org/x/sync v0.24.0 // indirect
)

replace (
	github.com/iRavenIO/aviary/go/files => ../../go/files
	github.com/iRavenIO/aviary/go/link => ../../go/link
)
