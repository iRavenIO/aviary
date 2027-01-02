module github.com/iRavenIO/aviary/go/core

// go/record needs 1.27 for ML-DSA, and a module cannot ask for less than what it uses.
go 1.27.0

require (
	github.com/iRavenIO/aviary/go/client v0.0.0-00010101000000-000000000000
	github.com/iRavenIO/aviary/go/record v0.0.0
	github.com/iRavenIO/aviary/go/recordsqlite v0.0.0-00010101000000-000000000000
	github.com/iRavenIO/aviary/go/run v0.0.0
	modernc.org/sqlite v1.64.0
)

require (
	github.com/dustin/go-humanize v1.1.0 // indirect
	github.com/google/uuid v1.6.0 // indirect
	github.com/iRavenIO/aviary/go/agentdef v0.0.0 // indirect
	github.com/iRavenIO/aviary/go/files v0.0.0-00010101000000-000000000000 // indirect
	github.com/iRavenIO/aviary/go/line v0.0.0 // indirect
	github.com/iRavenIO/aviary/go/link v0.0.0 // indirect
	github.com/mattn/go-isatty v0.0.24 // indirect
	github.com/ncruces/go-strftime v1.1.0 // indirect
	github.com/remyoudompheng/bigfft v0.0.0-20230129092748-24d4a6f8daec // indirect
	golang.org/x/sys v0.49.0 // indirect
	modernc.org/libc v1.80.1 // indirect
	modernc.org/mathutil v1.7.1 // indirect
	modernc.org/memory v1.12.1 // indirect
)

// Until the two have tags of their own, the modules are built from one tree.
replace (
	github.com/iRavenIO/aviary/go/line => ../line
	github.com/iRavenIO/aviary/go/link => ../link
	github.com/iRavenIO/aviary/go/record => ../record
	github.com/iRavenIO/aviary/go/recordsqlite => ../recordsqlite
)

replace github.com/iRavenIO/aviary/go/run => ../run

replace github.com/iRavenIO/aviary/go/client => ../client

replace github.com/iRavenIO/aviary/go/agentdef => ../agentdef

replace github.com/iRavenIO/aviary/go/files => ../files
