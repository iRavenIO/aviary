#!/usr/bin/env python3
"""Checks openapi.yaml, its examples and the numbers in streams.md. Changes nothing, needs no network.

    check.py                          the checks
    check.py --self-test              damages copies in memory and sees that each fault is found
    check.py --openapi-schema FILE    also holds the file against the OpenAPI 3.1 schema in FILE

Needs PyYAML and jsonschema (4 or later). README.md says what is not covered.
"""
import argparse
import base64
import copy
import hashlib
import json
import os
import re
import sys

try:
    import jsonschema
    import yaml
except ImportError as error:
    sys.exit(f"check.py needs PyYAML and jsonschema in this Python: {error}")

HERE = os.path.dirname(os.path.abspath(__file__))
METHODS = {"get", "put", "post", "patch", "delete", "head", "options", "trace"}
SERVED_BY = {"front", "keeper", "core"}
ROLES = {"create", "view", "control", "answer", "delete"}
WANTED = ("operationId", "summary", "tags", "x-aviary-served-by", "x-aviary-role",
          "x-aviary-errors", "x-aviary-records", "x-aviary-limits")
SECRET = re.compile(r"sk-[A-Za-z0-9]{8}|gh[pousr]_[A-Za-z0-9]{8}|github_pat_|xox[abp]-|AKIA[0-9A-Z]{12}"
                    r"|eyJ[A-Za-z0-9_-]{10}|PRIVATE KEY|hvs\.")


class Loader(yaml.SafeLoader):
    """Refuses a key that stands twice in one map."""


def _map(loader, node, deep=False):
    seen = set()
    for key, _ in node.value:
        name = loader.construct_object(key, deep=True)
        if not isinstance(name, str):  # `on` is true to a YAML 1.1 reader and a text to others
            raise yaml.YAMLError(f"the key {name!r} is no text, line {key.start_mark.line + 1}")
        if name in seen:
            raise yaml.YAMLError(f"the key {name!r} stands twice, line {key.start_mark.line + 1}")
        seen.add(name)
    return yaml.SafeLoader.construct_mapping(loader, node, deep)


Loader.add_constructor(yaml.resolver.BaseResolver.DEFAULT_MAPPING_TAG, _map)


def load():
    with open(os.path.join(HERE, "openapi.yaml"), encoding="utf-8") as handle:
        spec = yaml.load(handle, Loader)
    examples = {}
    for name in spec.get("x-aviary-examples", []):
        with open(os.path.join(HERE, name), encoding="utf-8") as handle:
            examples[name] = json.load(handle)
    with open(os.path.join(HERE, "streams.md"), encoding="utf-8") as handle:
        return spec, examples, handle.read()


def digest(data):
    return "sha384:" + hashlib.sha384(data).hexdigest()


def fill(value):
    """Writes out {"$zero_bytes": n}, which stands for long base64 in an example."""
    if isinstance(value, dict):
        if set(value) == {"$zero_bytes"}:
            return base64.b64encode(bytes(value["$zero_bytes"])).decode()
        return {name: fill(item) for name, item in value.items()}
    if isinstance(value, list):
        return [fill(item) for item in value]
    return value


class Check:
    def __init__(self, spec, examples, streams):
        self.spec, self.examples, self.streams = spec, examples, streams
        self.faults, self.operations = [], {}

    def fault(self, where, text):
        self.faults.append(f"{where}: {text}")

    def follow(self, node):
        """The object behind a $ref that stands outside a schema."""
        while isinstance(node, dict) and "$ref" in node:
            node = self.target(node["$ref"])
        return node

    def target(self, ref):
        node = self.spec
        for step in ref.removeprefix("#/").split("/"):
            node = node[step.replace("~1", "/").replace("~0", "~")]
        return node

    def errors_of(self, schema, value):
        root = dict(schema) if isinstance(schema, dict) else {"allOf": [schema]}
        root["components"] = self.spec["components"]
        validator = jsonschema.Draft202012Validator(root)
        found = sorted(validator.iter_errors(value), key=lambda e: list(map(str, e.path)))
        return [f"{'/'.join(map(str, e.path)) or '(whole)'}: {e.message[:160]}" for e in found[:5]]

    def run(self):
        self.refs(self.spec, "")
        if self.faults:
            return self.faults
        self.schemas()
        self.collect()
        self.codes()
        self.states()
        self.frames()
        for name, example in self.examples.items():
            self.example(name, example)
        for operation in self.operations:
            used = [e for x in self.examples.values() for e in x["exchanges"] if e["operation"] == operation]
            if not any(e["status"] < 300 for e in used):
                self.fault(operation, "no example with a good answer")
        return self.faults

    def refs(self, node, where):
        if isinstance(node, dict):
            ref = node.get("$ref")
            if isinstance(ref, str):
                try:
                    if not ref.startswith("#/"):
                        raise KeyError(ref)
                    self.target(ref)
                except (KeyError, TypeError):
                    self.fault(where, f"$ref {ref} leads nowhere")
            for name, item in node.items():
                self.refs(item, f"{where}/{name}")
        elif isinstance(node, list):
            for number, item in enumerate(node):
                self.refs(item, f"{where}/{number}")

    def schemas(self):
        text = json.dumps(self.spec)
        for name, schema in self.spec["components"]["schemas"].items():
            try:
                jsonschema.Draft202012Validator.check_schema(schema)
            except jsonschema.SchemaError as error:
                self.fault(f"schemas/{name}", error.message)
            if f'"#/components/schemas/{name}"' not in text and f"`{name}`" not in self.streams + text:
                self.fault(f"schemas/{name}", "nothing uses it")

    def collect(self):
        for path, item in self.spec["paths"].items():
            shared = item.get("parameters", [])
            for method, operation in item.items():
                if method not in METHODS:
                    continue
                name = operation.get("operationId", f"{method} {path}")
                if name in self.operations:
                    self.fault(name, "the operationId stands twice")
                for member in WANTED:
                    if member not in operation or operation[member] in (None, ""):
                        self.fault(name, f"has no {member}")
                if not operation.get("x-aviary-records") or not operation.get("x-aviary-limits"):
                    self.fault(name, "does not say its records or its limits")
                if operation.get("x-aviary-served-by") not in SERVED_BY:
                    self.fault(name, "x-aviary-served-by is not known")
                if operation.get("x-aviary-role") not in ROLES:
                    self.fault(name, "x-aviary-role is not known")
                parameters = [self.follow(p) for p in shared + operation.get("parameters", [])]
                in_path = {p["name"] for p in parameters if p["in"] == "path"}
                if in_path != set(re.findall(r"{(\w+)}", path)):
                    self.fault(name, "the parameters of the path do not match the path")
                if "{run_id}" in path and "run_not_found" not in operation.get("x-aviary-errors", []):
                    self.fault(name, "takes a run id and does not name run_not_found")
                for group in ("4XX", "5XX"):
                    if group not in operation.get("responses", {}):
                        self.fault(name, f"has no answer {group}")
                self.operations[name] = (path, method, operation, parameters)

    def codes(self):
        table = self.spec["x-aviary-error-codes"]
        listed = self.spec["components"]["schemas"]["ErrorCode"]["enum"]
        if set(table) != set(listed) or len(listed) != len(set(listed)):
            self.fault("ErrorCode", f"differs from x-aviary-error-codes: {sorted(set(table) ^ set(listed))}")
        failure = self.spec["components"]["schemas"]["Failure"]["properties"]["code"]["enum"]
        used = set(self.spec["x-aviary-common-errors"]) | set(failure)
        for name, (_, _, operation, _) in self.operations.items():
            for code in operation.get("x-aviary-errors", []):
                used.add(code)
                if code not in table:
                    self.fault(name, f"names the unknown error {code}")
        for code in set(self.spec["x-aviary-common-errors"]) - set(table):
            self.fault("x-aviary-common-errors", f"names the unknown error {code}")
        for code in set(table) - used:
            self.fault(code, "no call names this error")

    def states(self):
        states = self.spec["x-aviary-run-states"]
        listed = self.spec["components"]["schemas"]["RunState"]["enum"]
        if list(states) != listed:
            self.fault("RunState", "differs from x-aviary-run-states")
        moves = self.spec["x-aviary-run-moves"]
        pairs = [(m["from"], m["to"]) for m in moves]
        if len(pairs) != len(set(pairs)):
            self.fault("x-aviary-run-moves", "a move stands twice")
        for start, end in pairs:
            if start not in states or end not in states:
                self.fault("x-aviary-run-moves", f"{start} to {end} names an unknown state")
                return
            if states[start]["ended"]:
                self.fault("x-aviary-run-moves", f"{start} is an end state and moves on")
        reached, todo = set(), [listed[0]]
        while todo:
            state = todo.pop()
            if state not in reached:
                reached.add(state)
                todo += [end for start, end in pairs if start == state]
        for state in set(states) - reached:
            self.fault("x-aviary-run-moves", f"{state} is never reached")
        for state in states:
            if not states[state]["ended"] and state not in {start for start, _ in pairs}:
                self.fault("x-aviary-run-moves", f"{state} is never left")

    def frames(self):
        """The bytes of the example in streams.md against its two tables of frames."""
        types = {int(n, 16): name for n, name in re.findall(r"^\| `0x(\w\w)` \| `(\w+)` \|", self.streams, re.M)}
        rows = re.findall(r"^\| (server|client) \| `([0-9a-f ]+)`(?: and `(\{.*?\})`)? \|", self.streams, re.M)
        if len(types) != 12 or len(rows) < 8:
            self.fault("streams.md", "the tables of the frames or the example cannot be read")
        schemas = {"attached": "AttachedFrame", "exit": "ExecEnd"}
        sent = {}
        for side, text, body in rows:
            data = bytes.fromhex(text)
            name = types.get(data[0])
            if name is None or (data[0] >= 0x80) != (side == "server"):
                self.fault("streams.md", f"the frame {text} has a type its side does not have")
            elif name in schemas:
                ref = {"$ref": f"#/components/schemas/{schemas[name]}"}
                for error in self.errors_of(ref, json.loads(body)):
                    self.fault(f"streams.md, {name}", error)
                if name == "exit" and json.loads(body)["stdout"]["digest"] != digest(sent.get("output", b"")):
                    self.fault("streams.md, exit", "the digest is not of the output in the example")
            elif name in ("input", "output"):
                if int.from_bytes(data[1:9], "big") != len(sent.get(name, b"")):
                    self.fault(f"streams.md, {name}", "the position does not follow")
                sent[name] = sent.get(name, b"") + data[9:]
            elif name == "input_end" and int.from_bytes(data[1:9], "big") != len(sent.get("input", b"")):
                self.fault("streams.md, input_end", "the position is not the size of the input")

    def example(self, name, example):
        declared, received, parts, blobs = {}, {}, {}, {}
        if SECRET.search(json.dumps(example)):
            self.fault(name, "holds something that looks like a real secret")
        for number, exchange in enumerate(example["exchanges"], 1):
            where = f"{name} {number} {exchange['operation']}"
            if exchange["operation"] not in self.operations:
                self.fault(where, "there is no such call")
                continue
            _, _, operation, parameters = self.operations[exchange["operation"]]
            status, body = exchange["status"], fill(exchange.get("response"))
            self.parameters(where, exchange, parameters)
            self.request(where, exchange, operation)
            self.response(where, exchange, operation, status, body)
            if status >= 300:
                continue
            run = exchange.get("path", {}).get("run_id")
            text = exchange.get("request_text", "").encode()
            answer = exchange.get("response_text", "").encode()
            if exchange["operation"] == "createRun":
                asked = exchange["request"]
                declared[body["id"]] = asked.get("inputs", {})
                if "policy" in asked and asked["policy"]["sha384"] != digest(asked["policy"]["document"].encode()):
                    self.fault(where, "the digest is not of the policy document")
            elif exchange["operation"] == "putInput":
                self.upload(where, exchange, body, declared, received, text)
            elif exchange["operation"] == "putFile":
                if not exchange["headers"]["aviary-content-digest"] == digest(text) == body["digest"]:
                    self.fault(where, "the digest is not of the body")
            elif exchange["operation"] == "getBlob":
                if "sha384:" + exchange["path"]["sha384"] != digest(answer):
                    self.fault(where, "the digest is not of the body")
            elif exchange["operation"] == "getResult":
                parts = {p["part"]: p for p in body["parts"]}
            elif exchange["operation"] == "getResultPart":
                part = parts.get(exchange["path"]["part"], {})
                if (part.get("digest"), part.get("bytes")) != (digest(answer), len(answer)):
                    self.fault(where, "is not the part that getResult names")
            elif exchange["operation"] == "listEvents":
                self.records(where, run, [(e["record"], e["hash"], e["seq"]) for e in body["events"]])
            elif exchange["operation"] == "followEvents":
                self.follow_text(where, run, exchange["response_text"])

    def parameters(self, where, exchange, parameters):
        given = {(place, name): value for place in ("path", "query") for name, value in exchange.get(place, {}).items()}
        given |= {("header", name): value for name, value in exchange.get("headers", {}).items()}
        for parameter in parameters:
            key = (parameter["in"], parameter["name"])
            if key in given:
                for error in self.errors_of(parameter["schema"], given.pop(key)):
                    self.fault(where, f"{key[1]}: {error}")
            elif parameter.get("required"):
                self.fault(where, f"lacks {key[1]}")
        for _, name in given:
            self.fault(where, f"has the unknown parameter {name}")

    def request(self, where, exchange, operation):
        wanted = "requestBody" in operation
        if wanted != ("request" in exchange or "request_text" in exchange):
            self.fault(where, "has a body and should not, or lacks it")
        elif "request" in exchange:
            content = operation["requestBody"]["content"]
            if "application/json" not in content:
                return self.fault(where, "has a JSON body and the call takes bytes")
            for error in self.errors_of(content["application/json"]["schema"], fill(exchange["request"])):
                self.fault(where, f"request: {error}")

    def response(self, where, exchange, operation, status, body):
        table = self.spec["x-aviary-error-codes"]
        if status >= 400:
            for error in self.errors_of({"$ref": "#/components/schemas/Error"}, body):
                self.fault(where, f"response: {error}")
            code = (body or {}).get("error", {}).get("code")
            if code not in operation["x-aviary-errors"] + self.spec["x-aviary-common-errors"]:
                self.fault(where, f"answers {code}, which the call does not name")
            elif table[code]["status"] != status:
                self.fault(where, f"{code} has the status {table[code]['status']}, not {status}")
            return
        answer = self.follow(operation["responses"].get(str(status)))
        if answer is None:
            return self.fault(where, f"the call has no answer {status}")
        kind = exchange.get("content_type", "application/json")
        content = answer.get("content")
        if content is None:
            if body is not None or "response_text" in exchange:
                self.fault(where, "has a body and the answer has none")
        elif kind not in content:
            self.fault(where, f"the call does not answer with {kind}")
        elif kind == "application/json":
            for error in self.errors_of(content[kind]["schema"], body):
                self.fault(where, f"response: {error}")
        elif "response_text" not in exchange:
            self.fault(where, "lacks response_text")

    def upload(self, where, exchange, body, declared, received, text):
        key = (exchange["path"]["run_id"], exchange["path"]["input"])
        wanted = declared.get(key[0], {}).get(key[1])
        if not wanted or "digest" not in wanted:
            return self.fault(where, "sends an input that the run did not declare")
        before = received.get(key, b"")
        if exchange.get("query", {}).get("position", 0) != len(before):
            self.fault(where, "the position does not follow")
        received[key] = whole = before + text
        if (body["received_bytes"], body["bytes"]) != (len(whole), wanted["bytes"]):
            self.fault(where, "the sizes are not those of the bytes")
        if (body["state"] == "complete") != (len(whole) == wanted["bytes"]):
            self.fault(where, "the state does not fit the size")
        if body["state"] == "complete":
            if digest(whole) != wanted["digest"]:
                self.fault(where, "the digest is not the declared one")
            schema = {"prompt": "PromptInput", "environment": "EnvironmentInput"}.get(key[1])
            if schema:
                for error in self.errors_of({"$ref": f"#/components/schemas/{schema}"}, json.loads(whole)):
                    self.fault(where, f"{schema}: {error}")

    def records(self, where, run, records):
        before = None
        for text, claimed, seq in records:
            record = json.loads(text)
            if text != json.dumps(record, sort_keys=True, separators=(",", ":"), ensure_ascii=False):
                self.fault(where, f"record {seq} is not canonical")
            if claimed is not None and claimed != digest(text.encode()):
                self.fault(where, f"the hash of record {seq} is wrong")
            if (record["seq"], record["run_id"]) != (seq, run):
                self.fault(where, f"record {seq} names another run or number")
            if before is not None and record.get("prev_hash") != before:
                self.fault(where, f"record {seq} does not follow the one before")
            if "actor" in record:
                for error in self.errors_of({"$ref": "#/components/schemas/Actor"}, record["actor"]):
                    self.fault(where, f"actor: {error}")
            before = digest(text.encode())

    def follow_text(self, where, run, text):
        records = []
        for block in text.split("\n\n")[:-1]:
            lines = dict(line.split(": ", 1) for line in block.split("\n"))
            if lines["event"] == "state":
                for error in self.errors_of({"$ref": "#/components/schemas/StateEvent"}, json.loads(lines["data"])):
                    self.fault(where, error)
            elif lines["event"] == "record":
                records.append((lines["data"], None, int(lines["id"])))
        self.records(where, run, records)


def self_test(spec, examples, streams):
    """Each entry damages one thing and names words of the fault that must come."""
    command, agent = "examples/command-run.json", "examples/agent-run.json"

    def call(name, operation, at=0):
        return [e for e in examples_copy[name]["exchanges"] if e["operation"] == operation][at]

    def request(**members):
        call(command, "createRun")["request"].update(members)

    def agent_request(**members):
        call(agent, "createRun")["request"].update(members)

    schemas = lambda: spec_copy["components"]["schemas"]
    damage = [
        ("leads nowhere", lambda: schemas()["Run"]["properties"].update(x={"$ref": "#/components/schemas/None"})),
        ("differs from x-aviary-error-codes", lambda: schemas()["ErrorCode"]["enum"].pop()),
        ("names the unknown error", lambda: spec_copy["paths"]["/runs"]["post"]["x-aviary-errors"].append("odd")),
        ("does not say its records", lambda: spec_copy["paths"]["/runs"]["post"].update({"x-aviary-records": []})),
        ("is an end state and moves on", lambda: spec_copy["x-aviary-run-moves"].append({"from": "failed", "to": "running"})),
        ("is never reached", lambda: spec_copy["x-aviary-run-moves"].pop(0)),
        ("does not name run_not_found", lambda: spec_copy["paths"]["/runs/{run_id}"]["get"]["x-aviary-errors"].remove("run_not_found")),
        ("no example with a good answer", lambda: call(agent, "setControl").update(status=503)),
        ("has the status 409, not 422", lambda: call(command, "createRun", 1).update(status=422)),
        ("lacks idempotency-key", lambda: call(command, "createRun").pop("headers")),
        ("looks like a real secret", lambda: request(title="sk-abcdefgh12345678")),
        ("request:", lambda: request(secret_value="open")),
        ("request:", lambda: request(idle_minutes=5)),
        ("request:", lambda: request(results={"outputs": ["/../etc/shadow"]})),
        ("request:", lambda: request(secrets=[{"name": "a", "value": "open", "use": {"slot": "a", "choice": "b"}}])),
        ("request:", lambda: request(secrets=[{"name": "a", "use": {"hosts": ["*.example.com"], "header": "x"}}])),
        ("request:", lambda: agent_request(interaction="none")),
        ("request:", lambda: agent_request(inputs={"files": {"kind": "git", "url": "https://me:pass@git.example.com/a"}})),
        ("request:", lambda: call(agent, "createExec")["request"].update(user="root")),
        ("response:", lambda: call(agent, "getRun")["response"].update(state="waiting")),
        ("response:", lambda: call(command, "putSecret")["response"].update(value="open")),
        ("is not the declared one", lambda: call(command, "putInput", 1).update(request_text="ARCHIVE")),
        ("the position does not follow", lambda: call(command, "putInput", 1)["query"].update(position=7)),
        ("the hash of record 1 is wrong", lambda: call(agent, "listEvents")["response"]["events"][0].update(hash=digest(b""))),
        ("is not the part that getResult names", lambda: call(agent, "getResultPart").update(response_text="other")),
    ]
    if Check(spec, examples, streams).run():
        print("self-test: the files have faults of their own; run the check first")
        return 1
    missed = 0
    for words, act in damage:
        spec_copy, examples_copy = copy.deepcopy(spec), copy.deepcopy(examples)
        act()
        if not any(words in fault for fault in Check(spec_copy, examples_copy, streams).run()):
            missed += 1
            print(f"not found: {words}")
    cut = streams.replace("`82 00 00 00 00 00 00 00 00 6f", "`82 00 00 00 00 00 00 00 00 6e")
    if not any("not of the output" in fault for fault in Check(spec, examples, cut).run()):
        missed += 1
        print("not found: a changed byte in streams.md")
    print(f"self-test: {len(damage) + 1 - missed} of {len(damage) + 1} faults found")
    return missed


def main():
    parser = argparse.ArgumentParser(description="Checks the run API's file and its examples.")
    parser.add_argument("--self-test", action="store_true")
    parser.add_argument("--openapi-schema", metavar="FILE")
    options = parser.parse_args()
    try:
        spec, examples, streams = load()
    except (OSError, ValueError, yaml.YAMLError) as error:
        sys.exit(f"cannot read: {error}")
    if options.self_test:
        sys.exit(1 if self_test(spec, examples, streams) else 0)
    check = Check(spec, examples, streams)
    faults = check.run()
    if options.openapi_schema:
        with open(options.openapi_schema, encoding="utf-8") as handle:
            schema = json.load(handle)
        for error in jsonschema.Draft202012Validator(schema).iter_errors(spec):
            faults.append(f"OpenAPI: {'/'.join(map(str, error.path))}: {error.message[:160]}")
    for fault in faults:
        print(fault)
    count = sum(len(e["exchanges"]) for e in examples.values())
    print(f"{len(check.operations)} calls, {len(spec['x-aviary-run-states'])} states, "
          f"{len(spec['x-aviary-error-codes'])} errors, {count} examples, {len(faults)} faults")
    sys.exit(1 if faults else 0)


if __name__ == "__main__":
    main()
