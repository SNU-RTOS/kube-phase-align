package controller

import (
	"context"
	rt "github.com/SNU-RTOS/RTACC/api/v1"
	"github.com/SNU-RTOS/RTACC/pkg/phasing"
	corev1 "k8s.io/api/core/v1"
	apierrors "k8s.io/apimachinery/pkg/api/errors"
	"k8s.io/apimachinery/pkg/api/meta"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/runtime"
	"k8s.io/apimachinery/pkg/types"
	"reflect"
	ctrl "sigs.k8s.io/controller-runtime"
	"sigs.k8s.io/controller-runtime/pkg/builder"
	"sigs.k8s.io/controller-runtime/pkg/client"
	"sigs.k8s.io/controller-runtime/pkg/event"
	"sigs.k8s.io/controller-runtime/pkg/predicate"
	"sort"
	"strconv"
)

type PhasingReconciler struct {
	client.Client
	Scheme    *runtime.Scheme
	APIReader client.Reader
}
type phaseSnapshot struct {
	tasks []rt.CECKube
	hash  string
}

func (r *PhasingReconciler) snapshot(ctx context.Context, ns string) (phaseSnapshot, error) {
	list := &rt.CECKubeList{}
	if e := reader(r.Client, r.APIReader).List(ctx, list, client.InNamespace(ns)); e != nil {
		return phaseSnapshot{}, e
	}
	sort.Slice(list.Items, func(i, j int) bool { return list.Items[i].Name < list.Items[j].Name })
	type input struct {
		Name             string
		UID              types.UID
		Generation       int64
		Spec             rt.CECKubeSpec
		Active           *rt.ActiveContract
		Ready            bool
		ActiveGeneration int64
	}
	inputs := []input{}
	tasks := []rt.CECKube{}
	for _, t := range list.Items {
		if !t.DeletionTimestamp.IsZero() || t.Spec.Timing.PhaseUs != nil {
			continue
		}
		tasks = append(tasks, t)
		inputs = append(inputs, input{t.Name, t.UID, t.Generation, t.Spec, t.Status.ActiveContract, meta.IsStatusConditionTrue(t.Status.Conditions, "ExecutionReady"), t.Status.ActiveGeneration})
	}
	return phaseSnapshot{tasks, hash(inputs)}, nil
}

type componentPlan struct {
	graph           graphComponent
	ready           bool
	reason, message string
	phases          map[string]int64
}

func computePlan(ctx context.Context, s phaseSnapshot, old map[string]string) (map[string]string, []componentPlan) {
	data := map[string]string{}
	plans := []componentPlan{}
	// Hold only current tasks' last-known-good values while their graph/runtime is incomplete.
	for _, t := range s.tasks {
		id := rt.RuntimeID(t.Namespace, t.UID, t.Name)
		p, pok := old[id+".period"]
		v, vok := old[id+".phase"]
		if pok && vok {
			data[id+".period"] = p
			data[id+".phase"] = v
		}
	}
	for _, g := range components(s.tasks) {
		p := componentPlan{graph: g, ready: g.resolved, reason: g.reason, message: g.message, phases: map[string]int64{}}
		if p.ready {
			for _, t := range g.tasks {
				if !activeCurrent(&t) {
					p.ready = false
					p.reason = "PendingActiveContract"
					p.message = "waiting for every desired execution revision to become Ready"
					break
				}
			}
		}
		if p.ready {
			in := []phasing.Task{}
			for _, t := range g.tasks {
				pred := []string{}
				for _, n := range g.pred[t.Name] {
					for _, producer := range g.tasks {
						if producer.Name == n {
							pred = append(pred, rt.RuntimeID(producer.Namespace, producer.UID, producer.Name))
						}
					}
				}
				in = append(in, phasing.Task{ID: rt.RuntimeID(t.Namespace, t.UID, t.Name), PeriodUs: t.Status.ActiveContract.Timing.PeriodUs, ResponseUs: t.Status.ActiveContract.Timing.WCRTUs, Predecessors: pred})
			}
			result, e := phasing.Compute(ctx, in)
			if e != nil {
				p.ready = false
				p.reason = "ComputationFailed"
				p.message = e.Error()
			} else {
				p.reason = "Published"
				p.message = "phase plan published from Ready task contracts"
				for _, t := range in {
					data[t.ID+".period"] = strconv.FormatInt(t.PeriodUs/1000, 10)
					data[t.ID+".phase"] = strconv.FormatInt(result.Tasks[t.ID].PhaseUs, 10)
					p.phases[t.ID] = result.Tasks[t.ID].PhaseUs
				}
			}
		}
		plans = append(plans, p)
	}
	return data, plans
}
func (r *PhasingReconciler) Reconcile(ctx context.Context, req ctrl.Request) (ctrl.Result, error) {
	s, e := r.snapshot(ctx, req.Namespace)
	if e != nil {
		return ctrl.Result{}, e
	}
	key := types.NamespacedName{Namespace: req.Namespace, Name: "task-phases"}
	cm := &corev1.ConfigMap{}
	e = r.Get(ctx, key, cm)
	if apierrors.IsNotFound(e) {
		if len(s.tasks) == 0 {
			return ctrl.Result{}, nil
		}
		cm = &corev1.ConfigMap{ObjectMeta: metav1.ObjectMeta{Name: key.Name, Namespace: key.Namespace}}
	} else if e != nil {
		return ctrl.Result{}, e
	}
	data, plans := computePlan(ctx, s, cm.Data)
	latest, e := r.snapshot(ctx, req.Namespace)
	if e != nil {
		return ctrl.Result{}, e
	}
	if latest.hash != s.hash {
		return ctrl.Result{Requeue: true}, nil
	}
	if !reflect.DeepEqual(cm.Data, data) ||
		cm.Annotations["scheduling.cecoperator.io/input-hash"] != s.hash ||
		cm.Annotations["scheduling.cecoperator.io/algorithm"] != phasing.Algorithm {
		cm.Data = data
		if cm.Annotations == nil {
			cm.Annotations = map[string]string{}
		}
		cm.Annotations["scheduling.cecoperator.io/input-hash"] = s.hash
		cm.Annotations["scheduling.cecoperator.io/algorithm"] = phasing.Algorithm
		cm.Annotations["scheduling.cecoperator.io/timing-source"] = "ready-offline-task-contracts"
		if cm.ResourceVersion == "" {
			e = r.Create(ctx, cm)
		} else {
			e = r.Update(ctx, cm)
		}
		if e != nil {
			return ctrl.Result{}, e
		}
	}
	for _, plan := range plans {
		for _, t := range plan.graph.tasks {
			p := plan
			e = mutateStatus(ctx, r.Client, r.APIReader, t, func(n *rt.CECKube) {
				n.Status.GraphHash = p.graph.graphHash
				n.Status.ComponentTasks = nil
				for _, x := range p.graph.tasks {
					n.Status.ComponentTasks = append(n.Status.ComponentTasks, x.Name)
				}
				n.Status.Connections = nil
				for _, edge := range p.graph.edges {
					if edge.Producer == n.Name || edge.Consumer == n.Name {
						n.Status.Connections = append(n.Status.Connections, edge)
					}
				}
				reason, msg := p.graph.reason, p.graph.message
				if p.graph.resolved {
					reason = "Resolved"
					msg = "all declared data endpoints form a converging tree"
				}
				setCondition(n, "GraphResolved", p.graph.resolved, reason, msg)
				setCondition(n, "PhaseComputed", p.ready, p.reason, p.message)
				setCondition(n, "PhasePublished", p.ready, p.reason, p.message)
				if p.ready {
					v := p.phases[rt.RuntimeID(n.Namespace, n.UID, n.Name)]
					n.Status.PhaseUs = &v
					n.Status.PhaseInputHash = s.hash
				}
			})
			if e != nil {
				return ctrl.Result{}, e
			}
		}
	}
	return ctrl.Result{}, nil
}
func phaseInputsChanged(e event.UpdateEvent) bool {
	a, aok := e.ObjectOld.(*rt.CECKube)
	b, bok := e.ObjectNew.(*rt.CECKube)
	return !aok || !bok || a.Generation != b.Generation || !reflect.DeepEqual(a.DeletionTimestamp, b.DeletionTimestamp) || a.Status.ActiveGeneration != b.Status.ActiveGeneration || !reflect.DeepEqual(a.Status.ActiveContract, b.Status.ActiveContract) || meta.IsStatusConditionTrue(a.Status.Conditions, "ExecutionReady") != meta.IsStatusConditionTrue(b.Status.Conditions, "ExecutionReady")
}
func (r *PhasingReconciler) SetupWithManager(mgr ctrl.Manager) error {
	r.APIReader = mgr.GetAPIReader()
	return ctrl.NewControllerManagedBy(mgr).For(&rt.CECKube{}, builder.WithPredicates(predicate.Funcs{CreateFunc: func(event.CreateEvent) bool { return true }, DeleteFunc: func(event.DeleteEvent) bool { return true }, GenericFunc: func(event.GenericEvent) bool { return true }, UpdateFunc: phaseInputsChanged})).Named("phasing").Complete(r)
}
