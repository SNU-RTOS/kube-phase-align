// Package v1 contains the autonomous RTACC control-plane API.
// +kubebuilder:object:generate=true
// +groupName=scheduling.cecoperator.io
package v1

import (
	"k8s.io/apimachinery/pkg/runtime/schema"
	"sigs.k8s.io/controller-runtime/pkg/scheme"
)

const ResourcePlural = "ceckubes"

var (
	GroupVersion  = schema.GroupVersion{Group: "scheduling.cecoperator.io", Version: "v1"}
	SchemeBuilder = &scheme.Builder{GroupVersion: GroupVersion}
	AddToScheme   = SchemeBuilder.AddToScheme
)
