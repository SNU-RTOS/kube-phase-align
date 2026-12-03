package v1alpha1

import (
	corev1 "k8s.io/api/core/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
)

const (
	ManagedLabel      = "rtacc.io/managed"
	RuntimeIDLabel    = "rtacc.io/runtime-id"
	TaskUIDLabel      = "rtacc.io/task-uid"
	TaskNameLabel     = "rtacc.io/task-name"
	SpecRevisionLabel = "rtacc.io/spec-revision"
)

// TaskTiming is supplied offline analysis, not a request for online RTA.
// +kubebuilder:validation:XValidation:rule="self.periodUs % 1000 == 0",message="periodUs must be a whole millisecond"
// +kubebuilder:validation:XValidation:rule="self.wcetUs <= self.wcrtUs && self.wcrtUs <= self.deadlineUs && self.deadlineUs == self.periodUs",message="require 0 < WCET <= WCRT <= D = T"
type TaskTiming struct {
	// +kubebuilder:validation:Minimum=1
	PeriodUs int64 `json:"periodUs"`
	// +kubebuilder:validation:Minimum=1
	WCETUs int64 `json:"wcetUs"`
	// +kubebuilder:validation:Minimum=1
	DeadlineUs int64 `json:"deadlineUs"`
	// +kubebuilder:validation:Minimum=1
	WCRTUs int64 `json:"wcrtUs"`
}
type DataLabel struct {
	// +kubebuilder:validation:Pattern=`^[a-z0-9]([-a-z0-9]*[a-z0-9])?$`
	// +kubebuilder:validation:MaxLength=63
	Name string `json:"name"`
	// +kubebuilder:validation:Minimum=1
	// +kubebuilder:validation:Maximum=1048576
	SizeBytes int64 `json:"size_bytes"`
}
type DataLabels struct {
	// +optional
	Reads []DataLabel `json:"reads,omitempty"`
	// +optional
	Writes []DataLabel `json:"writes,omitempty"`
}
type TaskRuntimeSpec struct {
	// Offline-selected single-node deployment target.
	// +kubebuilder:validation:MinLength=1
	NodeName string `json:"nodeName"`
	// Optional evaluation logging; not task binaries or timing settings.
	// +optional
	EnvConfigMap string `json:"envConfigMap,omitempty"`
}
type RealtimeTaskSpec struct {
	// +kubebuilder:validation:MinLength=1
	Image string `json:"image"`
	// +optional
	// +kubebuilder:validation:Enum=Always;IfNotPresent;Never
	ImagePullPolicy corev1.PullPolicy `json:"imagePullPolicy,omitempty"`
	// +optional
	Command []string `json:"command,omitempty"`
	// +optional
	Args []string `json:"args,omitempty"`
	// Recreate preserves the current single-writer execution assumption.
	// +kubebuilder:validation:Enum=Recreate
	// +kubebuilder:default=Recreate
	UpdateStrategy string `json:"updateStrategy,omitempty"`
	// A normal application readiness probe; not a graph-completeness probe.
	// +optional
	ReadinessProbe *corev1.Probe   `json:"readinessProbe,omitempty"`
	Timing         TaskTiming      `json:"timing"`
	DataLabel      DataLabels      `json:"data_label"`
	Runtime        TaskRuntimeSpec `json:"runtime"`
}

// ActiveContract is the input last selected from a Ready Pod of the desired
// execution revision. It is retained while a Recreate replacement is pending.
type ActiveContract struct {
	ExecutionRevision string     `json:"executionRevision"`
	Timing            TaskTiming `json:"timing"`
	DataLabel         DataLabels `json:"data_label"`
	NodeName          string     `json:"nodeName"`
}
type ResolvedConnection struct {
	DataLabel string `json:"data_label"`
	Producer  string `json:"producer"`
	Consumer  string `json:"consumer"`
	SizeBytes int64  `json:"size_bytes"`
}
type RealtimeTaskStatus struct {
	ObservedGeneration int64  `json:"observedGeneration,omitempty"`
	ActiveGeneration   int64  `json:"activeGeneration,omitempty"`
	ActivePod          string `json:"activePod,omitempty"`
	// +optional
	ActiveContract *ActiveContract      `json:"activeContract,omitempty"`
	GraphHash      string               `json:"graphHash,omitempty"`
	ComponentTasks []string             `json:"componentTasks,omitempty"`
	Connections    []ResolvedConnection `json:"connections,omitempty"`
	// +optional
	PhaseUs        *int64 `json:"phaseUs,omitempty"`
	PhaseInputHash string `json:"phaseInputHash,omitempty"`
	// +optional
	// +listType=map
	// +listMapKey=type
	Conditions []metav1.Condition `json:"conditions,omitempty"`
}

// +kubebuilder:object:root=true
// +kubebuilder:subresource:status
// +kubebuilder:resource:shortName=rttask
type RealtimeTask struct {
	metav1.TypeMeta   `json:",inline"`
	metav1.ObjectMeta `json:"metadata,omitempty"`
	Spec              RealtimeTaskSpec   `json:"spec"`
	Status            RealtimeTaskStatus `json:"status,omitempty"`
}

// +kubebuilder:object:root=true
type RealtimeTaskList struct {
	metav1.TypeMeta `json:",inline"`
	metav1.ListMeta `json:"metadata,omitempty"`
	Items           []RealtimeTask `json:"items"`
}

func init() { SchemeBuilder.Register(&RealtimeTask{}, &RealtimeTaskList{}) }
