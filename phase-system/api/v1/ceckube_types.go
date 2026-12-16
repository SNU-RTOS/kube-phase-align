package v1

import (
	corev1 "k8s.io/api/core/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
)

const (
	ManagedLabel           = "scheduling.cecoperator.io/managed"
	RuntimeIDLabel         = "scheduling.cecoperator.io/runtime-id"
	TaskUIDLabel           = "scheduling.cecoperator.io/task-uid"
	TaskNameLabel          = "scheduling.cecoperator.io/task-name"
	SpecRevisionLabel      = "scheduling.cecoperator.io/spec-revision"
	FIFOPriorityAnnotation = "scheduling.cecoperator.io/fifo-priority"
)

// TaskTiming is supplied offline analysis, not a request for online RTA.
// +kubebuilder:validation:XValidation:rule="self.periodUs % 1000 == 0",message="periodUs must be a whole millisecond"
// +kubebuilder:validation:XValidation:rule="(has(self.wcetUs) && has(self.wcrtUs) && has(self.deadlineUs) && self.wcetUs <= self.wcrtUs && self.wcrtUs <= self.deadlineUs && self.deadlineUs == self.periodUs) || (!has(self.wcetUs) && !has(self.wcrtUs) && !has(self.deadlineUs))",message="omit all analysis bounds or require 0 < WCET <= WCRT <= D = T"
// +kubebuilder:validation:XValidation:rule="!has(self.phaseUs) || self.phaseUs < self.periodUs",message="phaseUs must be less than periodUs"
// +kubebuilder:validation:XValidation:rule="self.periodUs == oldSelf.periodUs",message="periodUs is immutable"
type TaskTiming struct {
	// Explicit release phase in microseconds. Omit only for legacy workloads.
	// +optional
	// +kubebuilder:validation:Minimum=0
	PhaseUs *int64 `json:"phaseUs,omitempty"`
	// +kubebuilder:validation:Minimum=1
	PeriodUs int64 `json:"periodUs"`
	// Legacy phasing analysis input.
	// +optional
	// +kubebuilder:validation:Minimum=1
	WCETUs int64 `json:"wcetUs,omitempty"`
	// Legacy phasing analysis input.
	// +optional
	// +kubebuilder:validation:Minimum=1
	DeadlineUs int64 `json:"deadlineUs,omitempty"`
	// Legacy phasing analysis input.
	// +optional
	// +kubebuilder:validation:Minimum=1
	WCRTUs int64 `json:"wcrtUs,omitempty"`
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

// +kubebuilder:validation:XValidation:rule="!has(oldSelf.cpuID) || has(self.cpuID)",message="cpuID cannot be removed from an existing pinned task"
// +kubebuilder:validation:XValidation:rule="!has(oldSelf.fifoPriority) || has(self.fifoPriority)",message="fifoPriority cannot be removed from an existing managed task"
type TaskRuntimeSpec struct {
	// Linux logical CPU on the selected node.
	// +optional
	// +kubebuilder:validation:Minimum=0
	CPUID *int32 `json:"cpuID,omitempty"`
	// Linux SCHED_FIFO priority for the compatible task startup.
	// +optional
	// +kubebuilder:validation:Minimum=1
	// +kubebuilder:validation:Maximum=99
	FIFOPriority *int32 `json:"fifoPriority,omitempty"`
	// Offline-selected single-node deployment target.
	// +kubebuilder:validation:MinLength=1
	NodeName string `json:"nodeName"`
	// Optional evaluation logging; not task binaries or timing settings.
	// +optional
	EnvConfigMap string `json:"envConfigMap,omitempty"`
}

// +kubebuilder:validation:XValidation:rule="has(self.deploymentName) || (has(self.image) && has(self.data_label) && has(self.timing.wcetUs))",message="legacy tasks require image, data_label and analysis bounds"
// +kubebuilder:validation:XValidation:rule="!has(self.deploymentName) || (!has(self.image) && (!has(self.data_label) || (!has(self.data_label.reads) && !has(self.data_label.writes))) && has(self.timing.phaseUs) && has(self.runtime.cpuID) && has(self.runtime.fifoPriority))",message="external Deployments require phase, CPU, and FIFO; image and SHM belong to the workload"
// +kubebuilder:validation:XValidation:rule="has(self.deploymentName) == has(oldSelf.deploymentName) && (!has(self.deploymentName) || self.deploymentName == oldSelf.deploymentName)",message="deployment binding is immutable"
type CECKubeSpec struct {
	// Points to a workload-owned, opt-in Deployment in the same namespace.
	// +optional
	// +kubebuilder:validation:MinLength=1
	// +kubebuilder:validation:MaxLength=253
	DeploymentName string `json:"deploymentName,omitempty"`
	// +optional
	// +kubebuilder:validation:MinLength=1
	Image string `json:"image,omitempty"`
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
	ReadinessProbe *corev1.Probe `json:"readinessProbe,omitempty"`
	Timing         TaskTiming    `json:"timing"`
	// +optional
	DataLabel DataLabels      `json:"data_label,omitempty"`
	Runtime   TaskRuntimeSpec `json:"runtime"`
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
type CECKubeStatus struct {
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
// +kubebuilder:resource:shortName=cec
type CECKube struct {
	metav1.TypeMeta   `json:",inline"`
	metav1.ObjectMeta `json:"metadata,omitempty"`
	Spec              CECKubeSpec   `json:"spec"`
	Status            CECKubeStatus `json:"status,omitempty"`
}

// +kubebuilder:object:root=true
type CECKubeList struct {
	metav1.TypeMeta `json:",inline"`
	metav1.ListMeta `json:"metadata,omitempty"`
	Items           []CECKube `json:"items"`
}

func init() { SchemeBuilder.Register(&CECKube{}, &CECKubeList{}) }
