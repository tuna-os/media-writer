package main

import "strings"

// recoveryTaskIdentity is the Task Scheduler metadata that makes a recovery
// task ours. Names alone are not sufficient: replacing a same-name task would
// either hijack another product's task or leave recovery pointed at the wrong
// executable.
type recoveryTaskIdentity struct {
	Name       string `json:"name"`
	Executable string `json:"executable"`
	Arguments  string `json:"arguments"`
	Principal  string `json:"principal"`
	// PrincipalSID is the account or group the principal resolves to. Task
	// Scheduler stores a group as its SID and reports it by a local name that
	// need not be the BUILTIN\Users form wootc registered (it is localized on
	// non-English Windows), so the name alone cannot prove ownership.
	PrincipalSID string `json:"principalSid"`
	RunLevel     string `json:"runLevel"`
	Trigger      string `json:"trigger"`
	ActionCount  int    `json:"actionCount"`
	TriggerCount int    `json:"triggerCount"`
}

func recoveryTaskIdentityMatches(actual, expected recoveryTaskIdentity) bool {
	return strings.EqualFold(strings.TrimSpace(actual.Name), strings.TrimSpace(expected.Name)) &&
		strings.EqualFold(strings.Trim(strings.TrimSpace(actual.Executable), `"`), strings.Trim(strings.TrimSpace(expected.Executable), `"`)) &&
		strings.TrimSpace(actual.Arguments) == strings.TrimSpace(expected.Arguments) &&
		recoveryTaskPrincipalMatches(actual, expected) &&
		strings.EqualFold(strings.TrimSpace(actual.RunLevel), strings.TrimSpace(expected.RunLevel)) &&
		strings.EqualFold(strings.TrimSpace(actual.Trigger), strings.TrimSpace(expected.Trigger)) &&
		actual.ActionCount == 1 &&
		actual.TriggerCount == 1
}

// recoveryTaskRepair is the reconciliation decision for one recovery task:
// what a launch-time check may do with the task the scheduler holds under
// one of the recovery names.
type recoveryTaskRepair int

const (
	// recoveryTaskRepairNone: the task matches the identity this install
	// registered. Leave it alone.
	recoveryTaskRepairNone recoveryTaskRepair = iota
	// recoveryTaskRepairRegister: no task holds the name. Register it.
	recoveryTaskRepairRegister
	// recoveryTaskRepairReregister: the task is this install's own task
	// except for the executable it points at. Every field that proves
	// ownership matches, but the action names a file that is no longer
	// the staged recovery executable — the shape a changed install
	// location leaves behind. Replace it with the expected task.
	recoveryTaskRepairReregister
	// recoveryTaskRepairRefuse: the task differs in a field that proves
	// ownership. It is not this install's task to touch, however it got
	// the name. Leave it in place and report it.
	recoveryTaskRepairRefuse
)

// recoveryTaskRepairFor decides what reconciliation may do with the task
// the scheduler reports (nil when no task holds the name) against the
// identity this install expects.
func recoveryTaskRepairFor(actual *recoveryTaskIdentity, expected recoveryTaskIdentity) recoveryTaskRepair {
	if actual == nil {
		return recoveryTaskRepairRegister
	}
	if recoveryTaskIdentityMatches(*actual, expected) {
		return recoveryTaskRepairNone
	}
	if recoveryTaskPathOnlyDrift(*actual, expected) {
		return recoveryTaskRepairReregister
	}
	return recoveryTaskRepairRefuse
}

// recoveryTaskPathOnlyDrift reports whether actual is the expected task in
// every field except the executable it points at. The check substitutes
// the expected executable and asks for the full identity match, so a drift
// in any ownership field (arguments, principal, run level, trigger,
// action or trigger counts) makes the task foreign, not drifted.
func recoveryTaskPathOnlyDrift(actual, expected recoveryTaskIdentity) bool {
	drifted := actual
	drifted.Executable = expected.Executable
	return recoveryTaskIdentityMatches(drifted, expected)
}

// recoveryTaskPrincipalMatches accepts the same principal name, or the same
// SID when the scheduler reported one.
func recoveryTaskPrincipalMatches(actual, expected recoveryTaskIdentity) bool {
	if strings.EqualFold(strings.TrimSpace(actual.Principal), strings.TrimSpace(expected.Principal)) {
		return true
	}
	sid := strings.TrimSpace(actual.PrincipalSID)
	return sid != "" && strings.EqualFold(sid, strings.TrimSpace(expected.PrincipalSID))
}
