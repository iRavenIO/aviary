module github.com/iRavenIO/aviary/go/recordsqlite

go 1.27.0

require (
	github.com/iRavenIO/aviary/go/record v0.0.0-00010101000000-000000000000
	modernc.org/sqlite v1.64.0
)

require (
	github.com/dustin/go-humanize v1.1.0 // indirect
	github.com/google/uuid v1.6.0 // indirect
	github.com/mattn/go-isatty v0.0.24 // indirect
	github.com/ncruces/go-strftime v1.1.0 // indirect
	github.com/remyoudompheng/bigfft v0.0.0-20230129092748-24d4a6f8daec // indirect
	golang.org/x/sys v0.49.0 // indirect
	modernc.org/libc v1.80.1 // indirect
	modernc.org/mathutil v1.7.1 // indirect
	modernc.org/memory v1.12.1 // indirect
)

// Until go/record has a tag of its own, the two are built from one tree.
replace github.com/iRavenIO/aviary/go/record => ../record
