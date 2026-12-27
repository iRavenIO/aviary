package run

import "fmt"

// Code is a code of an error. One code has one status and one meaning, in the contract.
type Code string

// The codes of errors.
const (
	InvalidRequest      Code = "invalid_request"
	InvalidAccess       Code = "invalid_access"
	Forbidden           Code = "forbidden"
	PolicyRefused       Code = "policy_refused"
	RunNotFound         Code = "run_not_found"
	NotFound            Code = "not_found"
	IdempotencyConflict Code = "idempotency_conflict"
	WrongState          Code = "wrong_state"
	WrongPosition       Code = "wrong_position"
	LimitNotLonger      Code = "limit_not_longer"
	AlreadyAnswered     Code = "already_answered"
	LogFaulty           Code = "log_faulty"
	RunRemoved          Code = "run_removed"
	ContentExpired      Code = "content_expired"
	TooLarge            Code = "too_large"
	PositionOutOfRange  Code = "position_out_of_range"
	NotOffered          Code = "not_offered"
	PolicyConflict      Code = "policy_conflict"
	DigestMismatch      Code = "digest_mismatch"
	SecretUnreadable    Code = "secret_unreadable"
	RateLimited         Code = "rate_limited"
	LimitReached        Code = "limit_reached"
	InternalError       Code = "internal_error"
	Unavailable         Code = "unavailable"
	LogUnavailable      Code = "log_unavailable"
)

// Status returns the HTTP status of the code, 500 for a code the contract does not have.
func (c Code) Status() int {
	if e, ok := api().API.Errors[string(c)]; ok {
		return e.Status
	}
	return 500
}

// Error is an answer that refuses a call. Message is in the words of Aviary and never holds text of
// the program or of the caller; values are in Details.
type Error struct {
	Code    Code
	Message string
	Details map[string]any
}

func (e *Error) Error() string { return "run: " + string(e.Code) + ": " + e.Message }

// Is makes errors.Is compare the codes alone.
func (e *Error) Is(target error) bool {
	t, ok := target.(*Error)
	return ok && t.Code == e.Code
}

func refuse(c Code, details map[string]any, format string, args ...any) *Error {
	return &Error{Code: c, Message: fmt.Sprintf(format, args...), Details: details}
}

func badMember(member, why string) *Error {
	return refuse(InvalidRequest, map[string]any{"member": member}, "The request breaks the contract: %s.", why)
}

func notOffered(member, reason string) *Error {
	return refuse(NotOffered, map[string]any{"member": member, "reason": reason}, "This is not offered here.")
}
