// Package plan selects optimizations for a guest, decides which changes are
// safe to apply without cutting off the Packer WinRM session, compares them
// with the inspected state, verifies the result, and keeps the rollback
// journal. It is pure: all guest input comes in as facts and states.
package plan

import (
	"fmt"
	"slices"
	"strings"

	"github.com/larskroghdk/packer-plugin-windows-optimize/internal/catalog"
	"github.com/larskroghdk/packer-plugin-windows-optimize/internal/facts"
)

// Status is the outcome for one optimization.
type Status string

const (
	StatusCompliant   Status = "compliant"
	StatusPending     Status = "pending"
	StatusApplied     Status = "applied"
	StatusSkipped     Status = "skipped"
	StatusUnsupported Status = "unsupported"
	StatusFailed      Status = "failed"
)

// ChangeStatus is the outcome for one change.
type ChangeStatus string

const (
	ChangeCompliant     ChangeStatus = "compliant"
	ChangePending       ChangeStatus = "pending"
	ChangeApplied       ChangeStatus = "applied"
	ChangeRestored      ChangeStatus = "restored"
	ChangeNotApplicable ChangeStatus = "not_applicable"
	ChangeSkipped       ChangeStatus = "skipped"
	ChangeFailed        ChangeStatus = "failed"
)

// Options selects optimizations. Profile adds every optimization of that
// profile in Categories (all categories when empty). Include adds
// optimizations by ID pattern regardless of profile and category, but a
// high-risk optimization only by its exact ID. Exclude wins over both.
type Options struct {
	Profile    catalog.Profile
	Categories []catalog.Category
	Include    []string
	Exclude    []string
}

// Item is the plan entry for one selected optimization.
type Item struct {
	Optimization catalog.Optimization
	SelectedBy   string
	Status       Status
	Reason       string
	Changes      []*ChangeItem

	restartOutstanding bool
}

// ChangeItem is one change with its resolved target. Before is the state found
// by the first inspection, After the state after applying, and Restore the
// value that puts the target back into its Before state.
type ChangeItem struct {
	OptimizationID string
	RebootRequired bool
	Change         catalog.Change
	Before         *State
	After          *State
	Restore        *catalog.Value
	Status         ChangeStatus
	Reason         string
}

// ID returns the target ID of the change.
func (c *ChangeItem) ID() string { return c.Change.Target.ID() }

// Plan holds one item per selected optimization, in catalog order.
type Plan struct {
	Items []*Item

	scheme     string
	activation *ChangeItem
}

// Build selects optimizations, checks their applicability to the release,
// resolves power settings to the scheme that will be active, and applies the
// protection rules. Items that pass are pending until Evaluate compares them
// with the inspected state.
func Build(all []catalog.Optimization, opts Options, release facts.Release, f *facts.Facts) *Plan {
	p := &Plan{}
	for _, o := range all {
		selectedBy := selection(o, opts)
		if selectedBy == "" {
			continue
		}
		item := &Item{Optimization: o, SelectedBy: selectedBy}
		p.Items = append(p.Items, item)
		for _, c := range o.Changes {
			item.Changes = append(item.Changes, &ChangeItem{OptimizationID: o.ID, RebootRequired: o.RebootRequired, Change: c, Status: ChangePending})
		}
		if pattern, ok := matchAny(opts.Exclude, o.ID); ok {
			item.skip("excluded by configuration (" + pattern + ")")
			continue
		}
		if ok, why := o.Applies.Check(release); !ok {
			item.Status, item.Reason = StatusUnsupported, why
			item.setChanges(ChangeNotApplicable, why)
			continue
		}
		item.Status = StatusPending
	}
	p.resolveScheme(f)
	for _, item := range p.Items {
		if item.Status == StatusPending {
			item.resolve(p.scheme, f)
		}
	}
	return p
}

// selection decides whether opts select o.
func selection(o catalog.Optimization, opts Options) string {
	for _, pattern := range opts.Include {
		if Includes(pattern, o) {
			return "include " + pattern
		}
	}
	if !opts.Profile.Includes(o.Profile) {
		return ""
	}
	if len(opts.Categories) > 0 && !slices.Contains(opts.Categories, o.Category) {
		return ""
	}
	return "profile " + string(opts.Profile)
}

// Includes reports whether the include pattern selects o. A high-risk
// optimization is only selected by its exact ID, never by a wildcard.
func Includes(pattern string, o catalog.Optimization) bool {
	if o.Classification == catalog.ClassHighRisk {
		return strings.EqualFold(pattern, o.ID)
	}
	return MatchPattern(pattern, o.ID)
}

func (p *Plan) resolveScheme(f *facts.Facts) {
	if f == nil || f.Power == nil {
		return
	}
	p.scheme = f.Power.ActiveScheme
	for _, item := range p.Items {
		if item.Status != StatusPending {
			continue
		}
		for _, c := range item.Changes {
			if c.Change.Target.Kind == catalog.KindPowerScheme && f.Power.HasScheme(c.Change.Want.Data) {
				p.scheme, p.activation = strings.ToLower(c.Change.Want.Data), c
				return
			}
		}
	}
}

// SchemeActivation returns the pending change that activates another power
// scheme, or nil. It must be applied after every other change, and only when
// ActivationBlocked gives no reason against it.
func (p *Plan) SchemeActivation() *ChangeItem {
	if p.activation == nil || p.activation.Status != ChangePending {
		return nil
	}
	return p.activation
}

// ActivationBlocked returns why the scheme of SchemeActivation must stay
// inactive, or "": a selected sleep setting of that scheme is not in place, so
// the guest could suspend during the build. results and after are the outcome
// of the other changes.
func (p *Plan) ActivationBlocked(results ApplyResults, after States) string {
	for _, it := range p.Items {
		for _, c := range it.Changes {
			if !p.onTargetScheme(c) || c.Change.Target.Subgroup != catalog.SubgroupSleep {
				continue
			}
			outcome := *c
			if outcome.Status == ChangePending {
				verifyChange(&outcome, results, after, ChangeApplied)
			}
			if outcome.Status == ChangeFailed || outcome.Status == ChangeSkipped {
				return "not activated, because " + c.ID() + " could not be set and the guest could suspend"
			}
		}
	}
	return ""
}

func (p *Plan) onTargetScheme(c *ChangeItem) bool {
	return c.Change.Target.Kind == catalog.KindPowerSetting && c.Change.Target.Scheme == p.scheme
}

func (p *Plan) failSettingsOfInactiveScheme() {
	if p.activation == nil {
		return
	}
	switch p.activation.Status {
	case ChangePending, ChangeApplied, ChangeCompliant:
		return
	}
	why := "the power scheme " + p.scheme + " is not active, so the setting has no effect"
	for _, it := range p.Items {
		for _, c := range it.Changes {
			if !p.onTargetScheme(c) {
				continue
			}
			switch c.Status {
			case ChangePending, ChangeApplied, ChangeCompliant:
				c.Status, c.Reason = ChangeFailed, why
				it.Status, it.Reason = StatusFailed, why
			}
		}
	}
}

// resolve fills in the power scheme of power settings, marks power scheme
// changes whose scheme is not installed as not applicable, and skips the whole
// item when a protection rule objects to any of its changes. An optimization is
// applied completely or not at all.
func (it *Item) resolve(scheme string, f *facts.Facts) {
	for _, c := range it.Changes {
		t := &c.Change.Target
		switch t.Kind {
		case catalog.KindPowerSetting:
			if scheme == "" {
				it.skip("the power configuration could not be detected")
				return
			}
			t.Scheme = scheme
		case catalog.KindPowerScheme:
			if f == nil || f.Power == nil {
				it.skip("the power configuration could not be detected")
				return
			}
			if !f.Power.HasScheme(c.Change.Want.Data) {
				c.Status, c.Reason = ChangeNotApplicable, "the power scheme "+c.Change.Want.Data+" is not installed"
			}
		}
		if why := Protect(c.Change, f); why != "" {
			it.skip(why)
			c.Reason = why
			return
		}
	}
	if it.countChanges(ChangeNotApplicable) == len(it.Changes) {
		it.Status, it.Reason = StatusUnsupported, it.Changes[0].Reason
	}
}

// skip marks the item and every change in it as skipped.
func (it *Item) skip(why string) {
	it.Status, it.Reason = StatusSkipped, why
	it.setChanges(ChangeSkipped, "the optimization was skipped")
}

// skipPendingChanges marks the changes that will not be applied because
// another change of the optimization stopped it.
func (it *Item) skipPendingChanges() {
	for _, c := range it.Changes {
		if c.Status == ChangePending {
			c.Status, c.Reason = ChangeSkipped, "the optimization was skipped"
		}
	}
}

// setChanges sets the status and reason of every change in the item.
func (it *Item) setChanges(s ChangeStatus, why string) {
	for _, c := range it.Changes {
		c.Status, c.Reason = s, why
	}
}

// countChanges returns the number of changes in the item with status s.
func (it *Item) countChanges(s ChangeStatus) int {
	n := 0
	for _, c := range it.Changes {
		if c.Status == s {
			n++
		}
	}
	return n
}

// Evaluate compares every pending change with the inspected state and decides
// each pending item: failed when a target could not be inspected, skipped when
// a value to be changed could not be restored, unsupported when none of its
// targets exist, pending when something must change, and compliant otherwise.
func (p *Plan) Evaluate(states States) {
	for _, it := range p.Items {
		if it.Status != StatusPending {
			continue
		}
		for _, c := range it.Changes {
			if c.Status == ChangePending {
				evaluateChange(c, states)
			}
		}
		switch {
		case it.countChanges(ChangeFailed) > 0:
			it.skipPendingChanges()
			it.Status, it.Reason = StatusFailed, "a target could not be inspected"
		case it.countChanges(ChangeSkipped) > 0:
			why := firstReason(it.Changes, ChangeSkipped)
			it.skipPendingChanges()
			it.Status, it.Reason = StatusSkipped, why
		case it.countChanges(ChangeNotApplicable) == len(it.Changes):
			it.Status, it.Reason = StatusUnsupported, "none of its targets exist on this system"
		case it.countChanges(ChangePending) > 0:
			it.Status = StatusPending
		default:
			it.Status = StatusCompliant
		}
	}
	p.failSettingsOfInactiveScheme()
}

// evaluateChange compares one change with its inspected state.
func evaluateChange(c *ChangeItem, states States) {
	st, ok := states.Get(c.ID())
	if !ok {
		c.Status, c.Reason = ChangeFailed, "the guest returned no inspection result"
		return
	}
	c.Before = &st
	if st.Error != nil {
		c.Status, c.Reason = ChangeFailed, "inspection failed: "+*st.Error
		return
	}
	switch Compare(c.Change, st) {
	case Match:
		c.Status = ChangeCompliant
	case NotApplicable:
		c.Status, c.Reason = ChangeNotApplicable, "the target does not exist on this system"
	default:
		restore := st.Value()
		if err := checkRestorable(c.Change.Target.Kind, restore); err != nil {
			c.Status, c.Reason = ChangeSkipped, "not changed because the current value could not be restored: "+err.Error()
			return
		}
		c.Restore = &restore
	}
}

// firstReason returns the reason of the first change with status s.
func firstReason(changes []*ChangeItem, s ChangeStatus) string {
	for _, c := range changes {
		if c.Status == s {
			return c.Reason
		}
	}
	return ""
}

// Pending returns the pending changes of pending items: before Evaluate the
// targets to inspect, after Evaluate the changes to apply.
func (p *Plan) Pending() []*ChangeItem {
	var out []*ChangeItem
	for _, it := range p.Items {
		if it.Status != StatusPending {
			continue
		}
		for _, c := range it.Changes {
			if c.Status == ChangePending {
				out = append(out, c)
			}
		}
	}
	return out
}

// Verify sets the outcome of applied changes. A change is applied only when the
// guest reported success and the re-inspected value matches. An item is
// applied when every one of its pending changes is applied, and failed
// otherwise.
func (p *Plan) Verify(results ApplyResults, after States) {
	for _, it := range p.Items {
		if it.Status != StatusPending {
			continue
		}
		failed := 0
		for _, c := range it.Changes {
			if c.Status != ChangePending {
				continue
			}
			verifyChange(c, results, after, ChangeApplied)
			if c.Status == ChangeFailed {
				failed++
			}
		}
		if failed > 0 {
			it.Status, it.Reason = StatusFailed, fmt.Sprintf("%d changes failed to apply or verify", failed)
			continue
		}
		it.Status = StatusApplied
	}
	p.failSettingsOfInactiveScheme()
}

// verifyChange sets c to success when the guest applied it and the state after
// matches, and to failed otherwise.
func verifyChange(c *ChangeItem, results ApplyResults, after States, success ChangeStatus) {
	res, ok := results.Get(c.ID())
	st, inspected := after.Get(c.ID())
	if inspected {
		c.After = &st
	}
	switch {
	case !ok:
		c.Status, c.Reason = ChangeFailed, "the guest returned no apply result"
	case !res.OK:
		c.Status, c.Reason = ChangeFailed, "apply failed: "+deref(res.Error)
	case !inspected:
		c.Status, c.Reason = ChangeFailed, "applied but could not be re-inspected"
	case st.Error != nil:
		c.Status, c.Reason = ChangeFailed, "verification failed: "+*st.Error
	case Compare(c.Change, st) != Match:
		c.Status, c.Reason = ChangeFailed, "verification failed: the value after applying is "+st.String()
	default:
		c.Status = success
	}
}

// Verified returns the applied and compliant changes, which are re-checked
// after a restart.
func (p *Plan) Verified() []*ChangeItem {
	var out []*ChangeItem
	for _, it := range p.Items {
		if it.Status != StatusApplied && it.Status != StatusCompliant {
			continue
		}
		for _, c := range it.Changes {
			if c.Status == ChangeApplied || c.Status == ChangeCompliant {
				out = append(out, c)
			}
		}
	}
	return out
}

// Reverify re-checks applied and compliant items against current and marks
// those that no longer match as failed. when is appended to the reason, for
// example "after restart".
func (p *Plan) Reverify(current States, when string) {
	for _, it := range p.Items {
		if it.Status != StatusApplied && it.Status != StatusCompliant {
			continue
		}
		for _, c := range it.Changes {
			if c.Status != ChangeApplied && c.Status != ChangeCompliant {
				continue
			}
			reverifyChange(c, current, when)
			if c.Status == ChangeFailed {
				it.Status, it.Reason = StatusFailed, "a change did not survive the restart"
			}
		}
	}
	p.failSettingsOfInactiveScheme()
}

// reverifyChange marks c as failed when current no longer holds the value the
// change wants.
func reverifyChange(c *ChangeItem, current States, when string) {
	st, ok := current.Get(c.ID())
	switch {
	case !ok:
		c.Status, c.Reason = ChangeFailed, "could not be re-inspected "+when
	case st.Error != nil:
		c.Status, c.Reason = ChangeFailed, "re-inspection "+when+" failed: "+*st.Error
	case Compare(c.Change, st) != Match:
		c.After = &st
		c.Status, c.Reason = ChangeFailed, "no longer in the wanted state "+when+": the value is "+st.String()
	}
}

// Count returns the number of items with status s.
func (p *Plan) Count(s Status) int {
	n := 0
	for _, it := range p.Items {
		if it.Status == s {
			n++
		}
	}
	return n
}

// NeedsRestartHistory reports whether a compliant optimization needs a restart
// to take full effect. Only the journal tells whether that restart happened.
func (p *Plan) NeedsRestartHistory() bool {
	return slices.ContainsFunc(p.Items, func(it *Item) bool {
		return it.Status == StatusCompliant && it.Optimization.RebootRequired
	})
}

// MarkOutstandingRestarts finds the compliant optimizations that an earlier run
// applied since the guest last started. bootTime is the current boot time.
func (p *Plan) MarkOutstandingRestarts(j *Journal, bootTime string) {
	outstanding := map[string]bool{}
	for _, e := range j.Entries {
		if e.BootTime != "" && e.BootTime == bootTime {
			outstanding[strings.ToLower(e.ID)] = true
		}
	}
	for _, it := range p.Items {
		if it.Status == StatusCompliant && it.Optimization.RebootRequired {
			it.restartOutstanding = slices.ContainsFunc(it.Changes, func(c *ChangeItem) bool { return outstanding[strings.ToLower(c.ID())] })
		}
	}
}

// RebootRequired reports whether an optimization needs a restart to take full
// effect: one applied in this run, or one that MarkOutstandingRestarts found.
func (p *Plan) RebootRequired() bool {
	return slices.ContainsFunc(p.Items, func(it *Item) bool {
		return it.Optimization.RebootRequired && (it.Status == StatusApplied || it.restartOutstanding)
	})
}

// matchAny returns the first pattern that matches id.
func matchAny(patterns []string, id string) (string, bool) {
	for _, p := range patterns {
		if MatchPattern(p, id) {
			return p, true
		}
	}
	return "", false
}

// MatchPattern reports whether an optimization ID matches a pattern. The match
// is case-insensitive and covers the whole ID, and '*' matches any sequence.
func MatchPattern(pattern, id string) bool {
	pattern, id = strings.ToLower(pattern), strings.ToLower(id)
	parts := strings.Split(pattern, "*")
	if len(parts) == 1 {
		return pattern == id
	}
	if !strings.HasPrefix(id, parts[0]) {
		return false
	}
	id = id[len(parts[0]):]
	for _, mid := range parts[1 : len(parts)-1] {
		i := strings.Index(id, mid)
		if i < 0 {
			return false
		}
		id = id[i+len(mid):]
	}
	return strings.HasSuffix(id, parts[len(parts)-1])
}
