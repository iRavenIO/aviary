// Package v1alpha1 has the Kubernetes kinds of Aviary on a cluster: Run, RunAccess and ClusterPolicy.
//
// A Run holds what is asked, never the content: a prompt, an environment, files and secrets are uploaded
// or lie in a Kubernetes Secret. The members say the same as RunRequest in api/run/v1/openapi.yaml, with
// names in the form that Kubernetes uses.
//
// +kubebuilder:object:generate=true
// +groupName=aviary.iraven.io
package v1alpha1
