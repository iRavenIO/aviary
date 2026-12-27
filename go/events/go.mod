module github.com/iRavenIO/aviary/go/events

// go/record needs 1.27 for ML-DSA, so a module that makes its events needs it too.
go 1.27.0

require github.com/iRavenIO/aviary/go/record v0.0.0

replace github.com/iRavenIO/aviary/go/record => ../record
