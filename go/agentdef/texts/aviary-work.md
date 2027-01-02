---
name: aviary-work
description: How to split a task, brief the subagents, review and test. Read it before you start a task that needs more than one change.
---

## Split

Understand the task first. Cut it into tasks of one purpose and about five files.
Put them in order. Run one writer at a time.

## Brief

Give each `builder` a brief like this:

```
Goal: what the change does, in one sentence.
Files and lines: the paths and line ranges to read and edit.
Build: what to add or change.
Do not touch: files and behavior that stay as they are.
Run: the exact command that proves it, with its log file.
Report: files changed, command results, what is left, doubts. At most 200 words.
```

## Read and run

Ask `reader` about files and logs. Name the files and put the question in the brief.
Ask `runner` for tests and long commands. Send the output to a file and ask only for
the status line, the counts and the failures.{saved}

## Review

After the last task of a feature, call `reviewer` once over the whole feature.
Send its faults to the same `builder` with `SendMessage`. Then send the same reviewer
the list of faults with `SendMessage` and ask it to check only that they are fixed and
that the fixes added no new fault.

## Test

Run only the tests of what changed. Run a failed test again alone. If it fails twice,
it is a fault: fix it. If it passes, it is flaky: fix the test yourself.

## Order and cache

Send consecutive tasks to the same subagent without long gaps. Run long checks
together at the end, in the background. Use `builder-long` or `reviewer-long` only
when you need the same subagent again after 5 to 60 minutes.
