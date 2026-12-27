// Package intake is the wire between a run's keeper and the core: who may speak, what is sent, and what an
// acknowledgement means. The text of it is ../SPEC.md. A keeper uses [Client]; the core serves [Handler] over
// its own [Backend]. The package keeps nothing and knows no database.
package intake
