// Package kinds carries the CustomResourceDefinitions of Aviary, made from the types in v1alpha1.
package kinds

import "embed"

//go:generate go tool -modfile=tools/go.mod controller-gen object crd:maxDescLen=300 paths=./v1alpha1 output:object:dir=./v1alpha1 output:crd:dir=./crd

// CRDs has the files `crd/aviary.iraven.io_*.yaml`.
//
//go:embed crd/*.yaml
var CRDs embed.FS
