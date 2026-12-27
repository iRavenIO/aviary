# crd

The CustomResourceDefinitions of Aviary, one file for each kind. They are made from
[`../v1alpha1`](../v1alpha1/README.md) by `GOWORK=off go generate .` in `go/kinds`; do not edit them. The chart has
a copy in [`chart/files/crds`](../../../chart/files/crds/README.md), and a test fails when the two differ.
`helm.sh/resource-policy: keep` keeps the kinds, and with them every `Run`, when the chart is removed.
