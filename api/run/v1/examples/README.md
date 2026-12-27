# Examples of the run API

Two whole runs, call by call, in the order a client makes the calls.

| File | The run |
|---|---|
| [`command-run.json`](command-run.json) | A pipeline runs `make test` with nobody there. An upload in two parts, a caller's secret, an exec, a named file as result. Also four refusals |
| [`agent-run.json`](agent-run.json) | A person works with a coding agent. A clone, a prompt, a policy from the Mac, an access request, live changes, a shell, the patch, the export, the removal |

## Form

`exchanges` is a list. Each has `operation` (the `operationId`), `status`, and as needed `path`, `query`,
`headers`, `request` or `request_text`, `response` or `response_text`, `content_type` and `about`.

- `request` and `response` are JSON bodies. The two with `_text` are the bytes of a body as text.
- `{"$zero_bytes": 1665}` stands for that many zero bytes in base64. Sealed values, keys and signatures are
  long, and this shows that they are not real.
- The stand-in for an archive is a short text. Its size and digest are right for that text.
- The records of the events are canonical and their hashes and links are true. Heads, image digests and
  key ids that nothing in the example can prove are stand-ins.

## Rules here

- Both runs together have every call with a good answer.
- No secret, also no made-up one that looks real. A secret has a name and nothing else.

`python3 api/run/v1/check.py` checks all of it. It reads the files that
[`openapi.yaml`](../openapi.yaml) names under `x-aviary-examples`.
