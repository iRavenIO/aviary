module github.com/iRavenIO/aviary/go/keeper

// go/record needs 1.27 for ML-DSA.
go 1.27.0

require (
	github.com/iRavenIO/aviary/gateway v0.0.0
	github.com/iRavenIO/aviary/go/agentdef v0.0.0
	github.com/iRavenIO/aviary/go/core v0.0.0
	github.com/iRavenIO/aviary/go/defaults v0.0.0
	github.com/iRavenIO/aviary/go/files v0.0.0
	github.com/iRavenIO/aviary/go/line v0.0.0
	github.com/iRavenIO/aviary/go/link v0.0.0
	github.com/iRavenIO/aviary/go/policy v0.0.0
	github.com/iRavenIO/aviary/go/record v0.0.0
	github.com/iRavenIO/aviary/go/run v0.0.0
)

require (
	github.com/dustin/go-humanize v1.1.0 // indirect
	github.com/google/uuid v1.6.0 // indirect
	github.com/iRavenIO/aviary/go/recordsqlite v0.0.0-00010101000000-000000000000 // indirect
	github.com/mattn/go-isatty v0.0.24 // indirect
	github.com/ncruces/go-strftime v1.1.0 // indirect
	github.com/remyoudompheng/bigfft v0.0.0-20230129092748-24d4a6f8daec // indirect
	golang.org/x/sys v0.49.0 // indirect
	modernc.org/libc v1.80.1 // indirect
	modernc.org/mathutil v1.7.1 // indirect
	modernc.org/memory v1.12.1 // indirect
	modernc.org/sqlite v1.64.0 // indirect
)

replace (
	github.com/iRavenIO/aviary/gateway => ../../gateway
	github.com/iRavenIO/aviary/go/agentdef => ../agentdef
	github.com/iRavenIO/aviary/go/core => ../core
	github.com/iRavenIO/aviary/go/defaults => ../defaults
	github.com/iRavenIO/aviary/go/files => ../files
	github.com/iRavenIO/aviary/go/line => ../line
	github.com/iRavenIO/aviary/go/link => ../link
	github.com/iRavenIO/aviary/go/policy => ../policy
	github.com/iRavenIO/aviary/go/record => ../record
	github.com/iRavenIO/aviary/go/recordsqlite => ../recordsqlite
	github.com/iRavenIO/aviary/go/run => ../run
)
