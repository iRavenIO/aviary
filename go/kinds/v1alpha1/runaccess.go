package v1alpha1

import (
	"time"

	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
)

// The roles of a RunAccess.
const (
	// RoleUse is view, control and answer together.
	RoleUse = "use"
	// RoleDelete removes the records of a run.
	RoleDelete = "delete"
)

// The verbs on `runs` that the caller must hold for a role. Neither is a verb of Kubernetes itself, so
// nobody has them by a role that was made for something else.
const (
	VerbUse           = "use"
	VerbDeleteRecords = "deleterecords"
)

// RunAccess lets one client key into one run for a short time. It lies beside its Run. For a run whose
// object is gone it lies in the namespace of the system.
//
// +kubebuilder:object:root=true
// +kubebuilder:resource:scope=Namespaced,categories=aviary
// +kubebuilder:metadata:annotations="helm.sh/resource-policy=keep"
// +kubebuilder:printcolumn:name="Role",type=string,JSONPath=`.spec.role`
// +kubebuilder:printcolumn:name="Minutes",type=integer,JSONPath=`.spec.validMinutes`
// +kubebuilder:printcolumn:name="By",type=string,JSONPath=`.spec.createdBy`
// +kubebuilder:printcolumn:name="Age",type=date,JSONPath=`.metadata.creationTimestamp`
type RunAccess struct {
	metav1.TypeMeta   `json:",inline"`
	metav1.ObjectMeta `json:"metadata,omitempty"`

	// +required
	// +kubebuilder:validation:XValidation:rule="self == oldSelf",message="an access cannot be changed; create another one"
	Spec RunAccessSpec `json:"spec"`
}

// RunAccessList is a list of accesses.
//
// +kubebuilder:object:root=true
type RunAccessList struct {
	metav1.TypeMeta `json:",inline"`
	metav1.ListMeta `json:"metadata,omitempty"`
	Items           []RunAccess `json:"items"`
}

// RunAccessSpec is one key, one run, one role.
//
// +kubebuilder:validation:XValidation:rule="has(self.run) != has(self.endedRun)",message="either run or endedRun"
type RunAccessSpec struct {
	// CreatedBy is the name of whoever creates the object, as the API server knows it. A client writes its
	// own name here, and the admission part refuses any other. It is the actor in the record.
	//
	// +required
	// +kubebuilder:validation:MinLength=1
	// +kubebuilder:validation:MaxLength=512
	CreatedBy string `json:"createdBy"`

	// Run is the object beside this one.
	//
	// +optional
	Run *RunRef `json:"run,omitempty"`

	// EndedRun is a run whose object is gone. The core decides whether CreatedBy may read it.
	//
	// +optional
	EndedRun RunID `json:"endedRun,omitempty"`

	// PublicKey is the client's key on the curve P-384, in base64 of its SubjectPublicKeyInfo.
	//
	// +required
	// +kubebuilder:validation:MaxLength=160
	// +kubebuilder:validation:Pattern=`^MHYwEAYHKoZIzj0CAQYFK4EEACIDYgAE[A-Za-z0-9+/]{128}$`
	PublicKey string `json:"publicKey"`

	// +required
	// +kubebuilder:validation:Enum=use;delete
	Role string `json:"role"`

	// ValidMinutes counts from the creation of the object. A length and not a date: the API server sets the
	// time of creation, so nobody can ask for more than a day, whatever his clock says.
	//
	// +required
	// +kubebuilder:validation:Minimum=1
	// +kubebuilder:validation:Maximum=1440
	ValidMinutes int32 `json:"validMinutes"`
}

// RunRef names one Run. With its uid it never means a later Run of the same name.
type RunRef struct {
	// +required
	// +kubebuilder:validation:MinLength=1
	// +kubebuilder:validation:MaxLength=253
	// +kubebuilder:validation:Pattern=`^[a-z0-9]([-a-z0-9]*[a-z0-9])?([.][a-z0-9]([-a-z0-9]*[a-z0-9])?)*$`
	Name string `json:"name"`
	// +required
	// +kubebuilder:validation:MinLength=36
	// +kubebuilder:validation:MaxLength=36
	UID string `json:"uid"`
}

// ExpiresAt is the time from which the key gives nothing.
func (a *RunAccess) ExpiresAt() time.Time {
	return a.CreationTimestamp.Add(time.Duration(a.Spec.ValidMinutes) * time.Minute)
}
