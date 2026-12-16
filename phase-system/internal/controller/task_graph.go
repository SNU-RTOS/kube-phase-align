package controller

import (
	"bytes"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"
	rt "github.com/SNU-RTOS/RTACC/api/v1"
	"k8s.io/apimachinery/pkg/api/meta"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"reflect"
	"sort"
)

func hash(v any) string {
	b, _ := json.Marshal(v)
	s := sha256.Sum256(b)
	return hex.EncodeToString(s[:])
}
func executionRevision(s rt.CECKubeSpec) string {
	s.Timing.PhaseUs = nil
	s.Runtime.CPUID = nil
	s.Runtime.FIFOPriority = nil
	s.Timing.WCRTUs = 0
	s.Timing.WCETUs = 0
	s.Timing.DeadlineUs = 0
	if s.DeploymentName != "" {
		return hash(s)
	}
	// Preserve the existing revision of controller-owned Deployments. Their
	// normalized timing encoded explicit zeros before these fields were optional.
	encoded, _ := json.Marshal(s)
	timing, _ := json.Marshal(s.Timing)
	key := append([]byte(`"timing":`), timing...)
	legacy := append(bytes.Clone(key[:len(key)-1]), []byte(`,"wcetUs":0,"deadlineUs":0,"wcrtUs":0}`)...)
	digest := sha256.Sum256(bytes.Replace(encoded, key, legacy, 1))
	return hex.EncodeToString(digest[:])
}
func activeContract(t *rt.CECKube) *rt.ActiveContract {
	timing := t.Spec.Timing
	timing.PhaseUs = nil
	return &rt.ActiveContract{ExecutionRevision: executionRevision(t.Spec), Timing: timing, DataLabel: t.Spec.DataLabel, NodeName: t.Spec.Runtime.NodeName}
}
func activeCurrent(t *rt.CECKube) bool {
	return t.Status.ActiveGeneration == t.Generation && reflect.DeepEqual(t.Status.ActiveContract, activeContract(t)) && meta.IsStatusConditionTrue(t.Status.Conditions, "ExecutionReady")
}
func setCondition(t *rt.CECKube, kind string, ok bool, reason, message string) {
	v := metav1.ConditionFalse
	if ok {
		v = metav1.ConditionTrue
	}
	meta.SetStatusCondition(&t.Status.Conditions, metav1.Condition{Type: kind, Status: v, Reason: reason, Message: message, ObservedGeneration: t.Generation})
}
func validateTask(t *rt.CECKube) error {
	s := t.Spec
	x := s.Timing
	if s.Runtime.NodeName == "" || (s.DeploymentName == "" && s.Image == "") {
		return fmt.Errorf("nodeName is required; legacy tasks also require image")
	}
	if s.Runtime.CPUID != nil && *s.Runtime.CPUID < 0 {
		return fmt.Errorf("runtime.cpuID must be nonnegative")
	}
	if p := s.Runtime.FIFOPriority; p != nil && (*p < 1 || *p > 99) {
		return fmt.Errorf("runtime.fifoPriority must be in [1,99]")
	}
	if s.UpdateStrategy != "" && s.UpdateStrategy != "Recreate" {
		return fmt.Errorf("only Recreate is implemented")
	}
	if x.PeriodUs <= 0 || x.PeriodUs%1000 != 0 {
		return fmt.Errorf("period must be a positive whole millisecond")
	}
	analysisBounds := x.WCETUs != 0 || x.WCRTUs != 0 || x.DeadlineUs != 0
	if (s.DeploymentName == "" || analysisBounds) &&
		(x.WCETUs <= 0 || x.WCRTUs < x.WCETUs || x.WCRTUs > x.DeadlineUs || x.DeadlineUs != x.PeriodUs) {
		return fmt.Errorf("require 0<C<=R<=D=T when analysis bounds are used")
	}
	if x.PhaseUs != nil && (*x.PhaseUs < 0 || *x.PhaseUs >= x.PeriodUs) {
		return fmt.Errorf("timing.phaseUs must be in [0,periodUs)")
	}
	if s.DeploymentName != "" {
		if x.PhaseUs == nil || s.Runtime.CPUID == nil || s.Runtime.FIFOPriority == nil || s.Image != "" ||
			len(s.DataLabel.Reads)+len(s.DataLabel.Writes) != 0 || s.ImagePullPolicy != "" ||
			len(s.Command)+len(s.Args) != 0 || s.ReadinessProbe != nil || s.Runtime.EnvConfigMap != "" {
			return fmt.Errorf("external deployment binding requires phase, CPU and FIFO; execution and SHM configuration belong to the Deployment")
		}
		return nil
	}
	seen := map[string]bool{}
	for _, ls := range [][]rt.DataLabel{s.DataLabel.Reads, s.DataLabel.Writes} {
		for _, l := range ls {
			if l.Name == "" || l.SizeBytes <= 0 || l.SizeBytes > 1048576 || seen[l.Name] {
				return fmt.Errorf("invalid/repeated label %s", l.Name)
			}
			seen[l.Name] = true
		}
	}
	if len(seen) == 0 {
		return fmt.Errorf("at least one data label is required")
	}
	return nil
}

// Missing peers are allowed. Conflicting declarations must not start a second
// writer/reader or map incompatible sample sizes to the same shared file.
func compatible(t *rt.CECKube, all []rt.CECKube) error {
	for _, other := range all {
		if other.UID == t.UID || !other.DeletionTimestamp.IsZero() {
			continue
		}
		if other.Spec.Runtime.NodeName != t.Spec.Runtime.NodeName {
			return fmt.Errorf("single-node namespace requires the same runtime.nodeName")
		}
		for k, ls := range [][]rt.DataLabel{t.Spec.DataLabel.Reads, t.Spec.DataLabel.Writes} {
			for j, rs := range [][]rt.DataLabel{other.Spec.DataLabel.Reads, other.Spec.DataLabel.Writes} {
				for _, l := range ls {
					for _, v := range rs {
						if l.Name != v.Name {
							continue
						}
						if l.SizeBytes != v.SizeBytes {
							return fmt.Errorf("size mismatch for %s", l.Name)
						}
						if k == j {
							return fmt.Errorf("duplicate endpoint for %s", l.Name)
						}
					}
				}
			}
		}
	}
	return nil
}

type graphComponent struct {
	tasks                      []rt.CECKube
	edges                      []rt.ResolvedConnection
	pred                       map[string][]string
	graphHash, reason, message string
	resolved                   bool
}
type endpoint struct {
	name  string
	size  int64
	write bool
}

func components(all []rt.CECKube) []graphComponent {
	byName := map[string]rt.CECKube{}
	labels := map[string][]endpoint{}
	adj := map[string]map[string]bool{}
	for _, t := range all {
		if !t.DeletionTimestamp.IsZero() {
			continue
		}
		byName[t.Name] = t
		adj[t.Name] = map[string]bool{}
		for k, ls := range [][]rt.DataLabel{t.Spec.DataLabel.Reads, t.Spec.DataLabel.Writes} {
			for _, l := range ls {
				labels[l.Name] = append(labels[l.Name], endpoint{t.Name, l.SizeBytes, k == 1})
			}
		}
	}
	for _, es := range labels {
		for _, x := range es {
			for _, y := range es {
				if x.name != y.name {
					adj[x.name][y.name] = true
				}
			}
		}
	}
	names := []string{}
	for n := range byName {
		names = append(names, n)
	}
	sort.Strings(names)
	seen := map[string]bool{}
	out := []graphComponent{}
	for _, start := range names {
		if seen[start] {
			continue
		}
		members := map[string]bool{}
		queue := []string{start}
		for len(queue) > 0 {
			n := queue[0]
			queue = queue[1:]
			if seen[n] {
				continue
			}
			seen[n] = true
			members[n] = true
			for v := range adj[n] {
				queue = append(queue, v)
			}
		}
		g := graphComponent{pred: map[string][]string{}, resolved: true}
		fail := func(reason, msg string) {
			if g.resolved || g.reason == "PendingPeers" {
				g.resolved = false
				g.reason = reason
				g.message = msg
			}
		}
		for _, n := range names {
			if members[n] {
				g.tasks = append(g.tasks, byName[n])
				if e := validateTaskPtr(byName[n]); e != nil {
					fail("InvalidGraph", e.Error())
				}
			}
		}
		ls := []string{}
		for label, es := range labels {
			if members[es[0].name] {
				ls = append(ls, label)
			}
		}
		sort.Strings(ls)
		for _, label := range ls {
			es := labels[label]
			writes, reads := []endpoint{}, []endpoint{}
			for _, e := range es {
				if e.write {
					writes = append(writes, e)
				} else {
					reads = append(reads, e)
				}
			}
			if len(writes) > 1 || len(reads) > 1 {
				fail("InvalidGraph", "duplicate endpoint: "+label)
				continue
			}
			if len(writes) == 0 || len(reads) == 0 {
				fail("PendingPeers", "waiting for producer/consumer of "+label)
				continue
			}
			p, c := writes[0], reads[0]
			if p.name == c.name || p.size != c.size {
				fail("InvalidGraph", "self edge or size mismatch: "+label)
				continue
			}
			g.edges = append(g.edges, rt.ResolvedConnection{DataLabel: label, Producer: p.name, Consumer: c.name, SizeBytes: p.size})
			duplicate := false
			for _, n := range g.pred[c.name] {
				if n == p.name {
					duplicate = true
				}
			}
			if !duplicate {
				g.pred[c.name] = append(g.pred[c.name], p.name)
			}
		}
		if g.resolved {
			succ := map[string]map[string]bool{}
			for _, e := range g.edges {
				if succ[e.Producer] == nil {
					succ[e.Producer] = map[string]bool{}
				}
				succ[e.Producer][e.Consumer] = true
			}
			terminal := ""
			node := ""
			for _, t := range g.tasks {
				if node == "" {
					node = t.Spec.Runtime.NodeName
				}
				if t.Spec.Runtime.NodeName != node {
					fail("InvalidGraph", "multi-node component")
				}
				if len(succ[t.Name]) == 0 {
					if terminal != "" {
						fail("InvalidGraph", "multiple controls")
					}
					terminal = t.Name
				} else if len(succ[t.Name]) != 1 {
					fail("InvalidGraph", "non-tree successor count")
				}
			}
			visited, visiting := map[string]bool{}, map[string]bool{}
			var visit func(string) bool
			visit = func(n string) bool {
				if visiting[n] {
					return false
				}
				if visited[n] {
					return true
				}
				visiting[n] = true
				for _, p := range g.pred[n] {
					if !visit(p) {
						return false
					}
				}
				delete(visiting, n)
				visited[n] = true
				return true
			}
			if terminal == "" || !visit(terminal) || len(visited) != len(g.tasks) {
				fail("InvalidGraph", "cycle/disconnected component")
			}
		}
		g.graphHash = hash(g.edges)
		out = append(out, g)
	}
	return out
}
func validateTaskPtr(t rt.CECKube) error { return validateTask(&t) }
