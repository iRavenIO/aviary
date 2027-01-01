package wire

// Answers to a key question.
const (
	// KeyOnce lets the requests that wait for this question use the key.
	KeyOnce = "once"
	// KeyRun lets this run use the key on this host from now on.
	KeyRun = "run"
	// KeyRefuse refuses the key on this host for the rest of the run. An
	// answer that did not come in time is one too.
	KeyRefuse = "refuse"
)

// MaxKeyQuestionPath bounds the path of a key question, in bytes. It is for
// a person to read and is cut there.
const MaxKeyQuestionPath = 256

// KeyQuestion asks the person whether the key of Slot may go into a request
// to Host. Method and Path are those of the first request that waits; Path
// has no query, since a query can hold a value nobody should see.
type KeyQuestion struct {
	Ts     int64  `json:"ts"`
	ID     uint64 `json:"id"`
	Slot   string `json:"slot"`
	Host   string `json:"host"`
	Method string `json:"method"`
	Path   string `json:"path"`
}

// Type returns TypeKeyQuestion.
func (KeyQuestion) Type() Type { return TypeKeyQuestion }

// Validate checks the record.
func (m KeyQuestion) Validate() error {
	if err := checkTime("ts", m.Ts, true); err != nil {
		return err
	}
	if m.ID == 0 {
		return invalid("id", "must not be 0")
	}
	if err := checkIdentifier("slot", m.Slot, true); err != nil {
		return err
	}
	if err := checkHost("host", m.Host, true); err != nil {
		return err
	}
	if err := checkVisible("method", m.Method, 1, 32); err != nil {
		return err
	}
	return checkVisible("path", m.Path, 1, MaxKeyQuestionPath)
}

func (m KeyQuestion) wireBody() any { return m }

// checkVisible accepts min to max bytes of printable ASCII without a space.
func checkVisible(name, v string, least, most int) error {
	if len(v) < least || len(v) > most {
		return invalid(name, "has a wrong length")
	}
	for i := range len(v) {
		if v[i] <= ' ' || v[i] > '~' {
			return invalid(name, "holds a character that is not visible")
		}
	}
	return nil
}

// KeyAnswer answers the question ID of this run.
type KeyAnswer struct {
	ID     uint64 `json:"id"`
	Answer string `json:"answer"`
}

// Type returns TypeKeyAnswer.
func (KeyAnswer) Type() Type { return TypeKeyAnswer }

// Validate checks the message.
func (m KeyAnswer) Validate() error {
	if m.ID == 0 {
		return invalid("id", "must not be 0")
	}
	return oneOf("answer", m.Answer, KeyOnce, KeyRun, KeyRefuse)
}

func (m KeyAnswer) wireBody() any { return m }

// KeyUse says that the key of Slot went into a request to Host for the first
// time in this run. The requests themselves are in the exchange records.
type KeyUse struct {
	Ts   int64  `json:"ts"`
	Slot string `json:"slot"`
	Host string `json:"host"`
}

// Type returns TypeKeyUse.
func (KeyUse) Type() Type { return TypeKeyUse }

// Validate checks the record.
func (m KeyUse) Validate() error {
	if err := checkTime("ts", m.Ts, true); err != nil {
		return err
	}
	if err := checkIdentifier("slot", m.Slot, true); err != nil {
		return err
	}
	return checkHost("host", m.Host, true)
}

func (m KeyUse) wireBody() any { return m }
