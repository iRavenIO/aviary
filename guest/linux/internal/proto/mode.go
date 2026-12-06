package proto

// PermissionMode is the agent's permission mode as one of its hooks reported
// it (first test fixes plan, point 8, task P2; guest protocol 8). It goes from
// the guest to the host on the control channel, unasked, and only when the
// value changed. The value comes from the agent's process, so the host treats
// it as a claim to show, never as a fact to act on beyond the panel.
type PermissionMode struct {
	// Mode is one of PermissionModes.
	Mode string
}

// PermissionModes are the values Mode may hold. Not verified in a VM: the
// values Claude Code writes in the hook input's permission_mode (spike S8 was
// not run). A value outside this list is never sent.
var PermissionModes = []string{"default", "acceptEdits", "plan", "bypassPermissions"}

// IsPermissionMode reports whether s is one of PermissionModes.
func IsPermissionMode(s string) bool {
	for _, m := range PermissionModes {
		if s == m {
			return true
		}
	}
	return false
}

func (PermissionMode) Type() string  { return "permissionMode" }
func (PermissionMode) guestControl() {}

func (m PermissionMode) members() map[string]value {
	return map[string]value{"mode": stringValue(m.Mode)}
}

// Validate refuses a mode outside PermissionModes.
func (m PermissionMode) Validate() error {
	if !IsPermissionMode(m.Mode) {
		return refuse(contextGuestControl, "unknown permission mode %s", quoted(m.Mode))
	}
	return nil
}
