# ADR 0021: key tables of other products

Status: accepted.

## Context

`go/policy` reads and merges documents of the kind `Policy`. Its table of keys is made from the schemas of this repository and
compiled in. Another product wants the same form, the same strict reader and the same merge for documents of its own, with other keys.

## Decision

1. A program makes a `Table` with `NewTable(kind, rows...)` and reads its documents with `Table.Read`. A row has the key, what it holds
   (true or false, a number, a text, or a list of texts), the words or the range it takes, the list rule, and the order with its chains. The table of Aviary
   is built in, and `Read` uses it.
2. The form of the document is fixed: `schema`, `kind`, `id`, `version`, `force`, `defaults`, `allow`. So are the steps of the
   reading, the forms of a limit and the rules of ADR 0014 and 0020.
3. A document of a kind that the table does not have is refused. `NewTable` refuses the name `Policy`, so no other table ever
   reads one. Two policies of different tables are never merged (`ErrKinds`).
4. What is special to the keys of Aviary stays with its table: profiles, the ways around the agent, hosts without regard to case, the
   checks of a run. A key of another table gets none of it, also with the same name.
5. `Fold` and the gate know the levels of Aviary's settings. They refuse a policy of another kind. Another product asks `Force`,
   `Defaults`, `Limits` and `Lock`.
6. A table is checked when it is made: paths, twice-written keys, built-in values, chains that contradict each other. A wrong one is an error of
   the program.

## Consequences

- A table is Go code of the other product. No document can bring one, so nobody changes an order from outside.
- A program makes its table once. Two tables of the same rows are two tables.
- Only Go has this. The Mac reads documents of the kind `Policy` alone.
