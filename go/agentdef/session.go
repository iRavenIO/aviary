package agentdef

import (
	"regexp"
	"strconv"
	"strings"
)

// An id becomes an argument of the agent, so it never looks like an option.
var sessionID = regexp.MustCompile(`^` + sessionForm + `$`)

const (
	sessionForm = `[A-Za-z0-9][A-Za-z0-9_-]{0,127}`
	// stampForm is the time in the name of a session file, as in 2027-01-02T03-04-05.
	stampForm = `[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}-[0-9]{2}-[0-9]{2}`
)

var patternPart = regexp.MustCompile(`\{(session|folder|stamp|digits:([1-9]))\}`)

// Resumes says whether the agent can go on with a session of an earlier run: the definition says where its sessions are, how
// it starts with one, and what has to be kept for it.
func (d *Definition) Resumes() bool {
	return d.Sessions != nil && d.Launch != nil && len(d.Launch.ResumeArgs) > 0 && len(d.Persist) > 0
}

// SessionOf gives the id of the session that a file belongs to. path starts with ~/, as those of the definition do.
func (d *Definition) SessionOf(path string) (id string, is bool) {
	if d.Sessions == nil {
		return "", false
	}
	below, is := strings.CutPrefix(path, strings.TrimSuffix(d.Sessions.Root, "/")+"/")
	if !is {
		return "", false
	}
	form, at := "^", 0
	for _, m := range patternPart.FindAllStringSubmatchIndex(d.Sessions.Pattern, -1) {
		form += regexp.QuoteMeta(d.Sessions.Pattern[at:m[0]])
		at = m[1]
		switch d.Sessions.Pattern[m[2]:m[3]] {
		case "session":
			form += "(" + sessionForm + ")"
		case "folder":
			form += "[^/]+"
		case "stamp":
			form += stampForm
		default:
			n, _ := strconv.Atoi(d.Sessions.Pattern[m[4]:m[5]])
			form += "[0-9]{" + strconv.Itoa(n) + "}"
		}
	}
	full, err := regexp.Compile(form + regexp.QuoteMeta(d.Sessions.Pattern[at:]) + "$")
	if err != nil {
		return "", false
	}
	found := full.FindStringSubmatch(below)
	if len(found) != 2 {
		return "", false
	}
	return found[1], true
}
