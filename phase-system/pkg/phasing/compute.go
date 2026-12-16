// Package phasing implements BOUND greedy left extension.
package phasing

import (
	"context"
	"fmt"
	"math"
)

const Algorithm = "bound-greedy-left-v2"
const maxEndpoints = 1000000
const maxTotalEndpoints = 2000000
const maxWork = 20000000

type Task struct {
	ID                   string
	PeriodUs, ResponseUs int64
	Predecessors         []string
}
type Value struct{ PhaseUs, AgeUs int64 }
type Result struct {
	Control string
	Tasks   map[string]Value
}
type endpoint struct{ s, w int64 }
type extensionPeriods struct{ hyperperiod, gcd int64 }

func mod(a, b int64) int64 {
	r := a % b
	if r < 0 {
		r += b
	}
	return r
}
func gcd(a, b int64) int64 {
	for b != 0 {
		a, b = b, a%b
	}
	return a
}

// Compute fixes the terminal control phase to zero. Input predecessor order is preserved.
// Resource and arithmetic limits return errors, never a partial successful plan.
func Compute(ctx context.Context, tasks []Task) (out Result, err error) {
	out.Tasks = map[string]Value{}
	if len(tasks) == 0 || len(tasks) > 64 {
		return out, fmt.Errorf("expected 1..64 tasks")
	}
	by := map[string]Task{}
	successors := map[string]int{}
	// This conservative domain also bounds every signed intermediate and negative READ.
	timingLimit := int64(math.MaxInt64) / (32 * int64(len(tasks)))
	for _, t := range tasks {
		if t.ID == "" || by[t.ID].ID != "" {
			return out, fmt.Errorf("empty or duplicate task ID")
		}
		if t.PeriodUs <= 0 || t.PeriodUs > timingLimit || t.ResponseUs <= 0 || t.ResponseUs > t.PeriodUs {
			return out, fmt.Errorf("invalid timing for %s", t.ID)
		}
		by[t.ID] = t
	}
	for _, t := range tasks {
		seen := map[string]bool{}
		for _, p := range t.Predecessors {
			if by[p].ID == "" || p == t.ID || seen[p] {
				return out, fmt.Errorf("invalid predecessor for %s", t.ID)
			}
			seen[p] = true
			successors[p]++
			if successors[p] > 1 {
				return out, fmt.Errorf("fan-out at %s is outside tree model", p)
			}
		}
	}
	roots := 0
	for _, t := range tasks {
		if successors[t.ID] == 0 {
			out.Control = t.ID
			roots++
		}
	}
	if roots != 1 {
		return out, fmt.Errorf("expected one terminal control, found %d", roots)
	}
	periods := map[string]extensionPeriods{}
	colors := map[string]int{}
	visited := 0
	var plan func(string, int64, int64) error
	plan = func(id string, h, g int64) error {
		if colors[id] != 0 {
			return fmt.Errorf("cycle or repeated task %s", id)
		}
		colors[id] = 1
		visited++
		periods[id] = extensionPeriods{hyperperiod: h, gcd: g}
		for _, pid := range by[id].Predecessors {
			p := by[pid]
			g := gcd(h, p.PeriodUs)
			if h/g > int64(math.MaxInt64)/16/p.PeriodUs {
				return fmt.Errorf("hyperperiod overflow at %s", pid)
			}
			if err := plan(pid, (h/g)*p.PeriodUs, g); err != nil {
				return err
			}
		}
		colors[id] = 2
		return nil
	}
	control := by[out.Control]
	if err = plan(out.Control, control.PeriodUs, 0); err != nil {
		return Result{}, err
	}
	if visited != len(tasks) {
		return Result{}, fmt.Errorf("disconnected cycle or graph")
	}
	out.Tasks[out.Control] = Value{AgeUs: control.ResponseUs}
	work, total := int64(0), int64(1)
	charge := func(n int64) error {
		work += n
		if work > maxWork {
			return fmt.Errorf("computation work limit exceeded")
		}
		return ctx.Err()
	}
	var visit func(string, []endpoint) error
	visit = func(id string, endpoints []endpoint) error {
		parent := periods[id]
		for _, pid := range by[id].Predecessors {
			p := by[pid]
			child := periods[pid]
			chosen, best := int64(-1), int64(math.MaxInt64)
			candidates := map[int64]struct{}{}
			for _, e := range endpoints {
				candidates[mod(e.s-p.ResponseUs, child.gcd)] = struct{}{}
			}
			for phi := range candidates {
				if err := charge(int64(len(endpoints))); err != nil {
					return err
				}
				score := int64(0)
				for _, e := range endpoints {
					x := e.w - e.s + mod(e.s-phi-p.ResponseUs, child.gcd)
					if x > score {
						score = x
					}
				}
				score += p.ResponseUs + p.PeriodUs - child.gcd
				if score < best || (score == best && phi < chosen) {
					best, chosen = score, phi
				}
			}
			out.Tasks[pid] = Value{chosen, best}
			if len(p.Predecessors) == 0 {
				continue
			}
			count := child.hyperperiod / control.PeriodUs
			if count > maxEndpoints || total+count > maxTotalEndpoints {
				return fmt.Errorf("endpoint memory limit exceeded at %s", pid)
			}
			if err := charge(count); err != nil {
				return err
			}
			total += count
			extended := make([]endpoint, 0, int(count))
			checked := int64(0)
			for q := int64(0); q < child.hyperperiod/parent.hyperperiod; q++ {
				for _, e := range endpoints {
					s, w := e.s+q*parent.hyperperiod, e.w+q*parent.hyperperiod
					next := endpoint{s - mod(s-chosen-p.ResponseUs, p.PeriodUs) - p.ResponseUs, w}
					extended = append(extended, next)
					if next.w-next.s > checked {
						checked = next.w - next.s
					}
				}
			}
			if checked != best {
				return fmt.Errorf("endpoint score mismatch at %s", pid)
			}
			if err := visit(pid, extended); err != nil {
				return err
			}
		}
		return nil
	}
	if err = ctx.Err(); err != nil {
		return Result{}, err
	}
	err = visit(out.Control, []endpoint{{0, control.ResponseUs}})
	if err != nil {
		return Result{}, err
	}
	return out, nil
}
