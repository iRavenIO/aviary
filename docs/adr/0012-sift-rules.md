# ADR 0012: the rules of Sift

Status: accepted.

## Context

Sift shortens the output of a command before a coding agent reads it. A wrong cut hides an error
and costs more than it saves. The formats of many programs change with their versions.

## Decision

- **A rule is data.** One JSON file per program, embedded in the guest binary. It names the
  program and subcommands it matches, the flags that switch it off, and a short list of
  operations: `dropLines`, `keepLines`, `keepBlocks`, `keepFirst`, `keepLast`, `always`. An unknown
  key or operation, or a pattern that does not compile, fails the build's tests.
- **Four more operations, added with the first rules.**
  - `group`: writes a repeated file or folder path once, or draws a tree with indentation; no text is lost.
  - `keepPerBlock`: keeps the first entries of each block and counts the rest, as for each folder of `ls -R`.
  - `need`: flags of which one must be there for the rule to apply.
  - `dropBlocks`: leaves out a whole test block that passed, or a box with a given title; a failed,
    skipped or crashed one stays.
- **Three guards hold for every rule.** A line that matches the error set of its family is never
  dropped. A flag that asks for output for programs switches the rule off. A rule's result is
  used only when it is at least 20% and 512 bytes smaller than the generic result, with the recall
  line counted in.
- **Our own rules.** No code, rule text, fixture or wording comes from another tool. Every rule is
  written from a real run of its program in a VM. The program's version stands beside the fixture.
- **Fail to the original.** Each pass is a pure function. A pass that fails gives its input back.
- **Nothing is lost without a way back.** When the full output cannot be kept, nothing is left out.
- **Only simple commands.** A command with a pipe, a list, a redirect to a file, a subshell, a
  here-document or a substitution matches no rule.

## Consequences

- A new version of a program can make a rule save less. The guards then return the longer text;
  they do not hide lines the rule does not know.
- Each rule needs fixtures from a VM, so the list grows slowly. That is wanted.
- A rule that does not earn its place in the measurements is removed.
