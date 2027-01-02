package run

// State is a state of a run.
type State string

// The states of a run. The last three are ends.
const (
	Preparing   State = "preparing"
	Waiting     State = "waiting"
	Starting    State = "starting"
	Running     State = "running"
	StateCutOff State = "cut_off"
	Ending      State = "ending"
	Completed   State = "completed"
	Failed      State = "failed"
	Interrupted State = "interrupted"
)

// Ended says whether a run in s is over.
func (s State) Ended() bool { return s == Completed || s == Failed || s == Interrupted }

// EndReason says why a run ended.
type EndReason string

// The reasons.
const (
	EndExited       EndReason = "exited"
	EndPaused       EndReason = "paused"
	EndStopped      EndReason = "stopped"
	EndTimeLimit    EndReason = "time_limit"
	EndModelCalls   EndReason = "model_call_limit"
	EndModelCeiling EndReason = "model_gateway_ceiling"
	EndIdle         EndReason = "idle"
	EndKeeperLost   EndReason = "keeper_lost"
	EndNotSupplied  EndReason = "not_supplied"
	EndNotStarted   EndReason = "not_started"
	EndMachineLost  EndReason = "machine_lost"
)

// CutReason says why a run is cut off.
type CutReason string

// The reasons.
const (
	CutLogUnavailable CutReason = "log_unavailable"
	CutBodyQuota      CutReason = "body_quota"
)

// Cause is what moves a run from one state to another.
type Cause string

// The causes.
const (
	Ready        Cause = "ready"          // the keeper takes calls and nothing is missing
	ReadyLacking Cause = "ready_lacking"  // the keeper takes calls and a piece is missing
	Supplied     Cause = "supplied"       // the last piece arrived
	NotSupplied  Cause = "not_supplied"   // the time for the pieces is over
	StartFailed  Cause = "start_failed"   // no machine, a policy that refuses, a program that does not start
	Started      Cause = "started"        // the program runs
	LogLost      Cause = "log_lost"       // nothing can be recorded any more
	LogBack      Cause = "log_back"       // records are written again
	Exited       Cause = "exited"         // the program ended by itself
	Stopped      Cause = "stopped"        // somebody called stopRun
	TimeLimit    Cause = "time_limit"     // run.maxMinutes
	ModelCalls   Cause = "model_calls"    // run.maxModelCalls
	ModelCeiling Cause = "model_ceiling"  // the model gateway refuses more cost
	Idle         Cause = "idle"           // nobody used the session
	KeeperLost   Cause = "keeper_lost"    // a part of the keeper pod is gone, so nothing guards the program
	MachineLost  Cause = "machine_lost"   // the machine is gone and nothing can be collected
	Collected    Cause = "collected"      // the program had ended by itself and the result is there
	CollectedCut Cause = "collected_stop" // the run was ended and the result is there
)

// Move is one allowed change of the state of a run.
type Move struct {
	From State
	On   Cause
	To   State
}

// Moves is every allowed change. What is not here cannot happen. A test compares the pairs of states
// with x-aviary-run-moves of the contract.
//
// A helper of the gateway that dies counts as KeeperLost, because the helpers are parts of the keeper
// pod: the contract has no reason of its own for it.
var Moves = []Move{
	{Preparing, ReadyLacking, Waiting},
	{Preparing, Ready, Starting},
	{Preparing, StartFailed, Failed},
	{Preparing, Stopped, Interrupted},
	{Preparing, KeeperLost, Failed},
	{Preparing, MachineLost, Failed},

	{Waiting, Supplied, Starting},
	{Waiting, NotSupplied, Failed},
	{Waiting, Stopped, Interrupted},
	{Waiting, KeeperLost, Interrupted},
	{Waiting, MachineLost, Failed},

	{Starting, Started, Running},
	{Starting, StartFailed, Failed},
	{Starting, Stopped, Interrupted},
	{Starting, KeeperLost, Interrupted},
	{Starting, MachineLost, Failed},

	{Running, LogLost, StateCutOff},
	{Running, Exited, Ending},
	{Running, Stopped, Ending},
	{Running, TimeLimit, Ending},
	{Running, ModelCalls, Ending},
	{Running, ModelCeiling, Ending},
	{Running, Idle, Ending},
	{Running, KeeperLost, Ending},
	{Running, MachineLost, Failed},

	{StateCutOff, LogBack, Running},
	{StateCutOff, Exited, Ending},
	{StateCutOff, Stopped, Ending},
	{StateCutOff, TimeLimit, Ending},
	{StateCutOff, ModelCalls, Ending},
	{StateCutOff, ModelCeiling, Ending},
	{StateCutOff, Idle, Ending},
	{StateCutOff, KeeperLost, Ending},
	{StateCutOff, MachineLost, Failed},

	{Ending, Collected, Completed},
	{Ending, CollectedCut, Interrupted},
	{Ending, MachineLost, Failed},
}

// Next returns the state after cause in from, and false when there is no such move.
func Next(from State, on Cause) (State, bool) {
	for _, m := range Moves {
		if m.From == from && m.On == on {
			return m.To, true
		}
	}
	return from, false
}
