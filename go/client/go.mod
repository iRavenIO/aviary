module github.com/iRavenIO/aviary/go/client

// go/record needs 1.27 for ML-DSA, and a module cannot ask for less than what it uses.
go 1.27.0

require (
	github.com/iRavenIO/aviary/go/agentdef v0.0.0
	github.com/iRavenIO/aviary/go/core v0.0.0
	github.com/iRavenIO/aviary/go/files v0.0.0-00010101000000-000000000000
	github.com/iRavenIO/aviary/go/line v0.0.0
	github.com/iRavenIO/aviary/go/link v0.0.0
	github.com/iRavenIO/aviary/go/record v0.0.0
	github.com/iRavenIO/aviary/go/run v0.0.0
)

replace (
	github.com/iRavenIO/aviary/go/core => ../core
	github.com/iRavenIO/aviary/go/line => ../line
	github.com/iRavenIO/aviary/go/link => ../link
	github.com/iRavenIO/aviary/go/record => ../record
	github.com/iRavenIO/aviary/go/recordsqlite => ../recordsqlite
)

replace github.com/iRavenIO/aviary/go/run => ../run

replace github.com/iRavenIO/aviary/go/agentdef => ../agentdef

replace github.com/iRavenIO/aviary/go/files => ../files
