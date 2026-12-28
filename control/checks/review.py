#!/usr/bin/env python3
"""Fixed code around the independent check. It builds the two requests and checks the two replies.

The checker is a fresh model call with no tools, no memory and no power to write anything.
This file never talks to the network: review.sh sends the request this file writes and hands
back the reply for this file to check.

  request1   objective and example only (no file, no tests): twelve fixed questions
  check1     the reply to request1, compared with the answers the fixed tests assume
  request2   objective, file rules, the exact file, the fixed tests and their results
  check2     the reply to request2: PASS, FAIL or TEST_DISPUTE
  outputs    hand the result to the next jobs

Exit codes: 0 = a usable reply was recorded, 75 = try sending again, anything else = stop.
The verdict is tied to the file by this software, not by the checker's say-so: the request is
built from the exact bytes of the file and the fingerprint of those bytes is recorded with the reply.
"""
import argparse
import base64
import hashlib
import json
import os
import pathlib
import re
import sys

RETRY = 75
VERDICTS = ["PASS", "FAIL", "TEST_DISPUTE"]


def sha256_hex(data):
    return hashlib.sha256(data).hexdigest()


def read_json(path):
    return json.loads(pathlib.Path(path).read_text(encoding="utf-8"))


def read_text(path):
    return pathlib.Path(path).read_text(encoding="utf-8")


def write_json(path, obj):
    pathlib.Path(path).write_text(json.dumps(obj, indent=1, sort_keys=True) + "\n", encoding="utf-8", newline="\n")


def no_duplicate_keys(pairs):
    keys = [k for k, _ in pairs]
    if len(keys) != len(set(keys)):
        raise ValueError("duplicate key")
    return dict(pairs)


def stop(message):
    print("STOP review: " + message)
    sys.exit(2)


def again(message):
    print("review: will send again (" + message + ")")
    sys.exit(RETRY)


def body(control, system_file, user_text, schema):
    settings = read_json(control / "limits.json")["review"]
    return {
        "model": settings["model"],
        "max_tokens": settings["max_tokens"],
        "thinking": {"type": "adaptive"},
        "output_config": {"effort": settings["effort"], "format": {"type": "json_schema", "schema": schema}},
        "system": read_text(control / "prompts" / system_file).strip(),
        "messages": [{"role": "user", "content": user_text}],
    }


def save_request(path, request):
    data = json.dumps(request, sort_keys=True).encode("utf-8")
    pathlib.Path(path).write_bytes(data)
    print("request written: %d bytes, fingerprint %s" % (len(data), sha256_hex(data)))


def reply_object(response_path, http_status, model):
    """Return (the JSON object the checker wrote, facts about the reply), or stop."""
    if not re.fullmatch(r"[0-9]{3}", http_status or ""):
        again("no answer from the service")
    code = int(http_status)
    if code in (408, 409, 429) or code >= 500 or code == 0:
        again("service status %d" % code)
    if code != 200:
        stop("the service refused the request (status %d)" % code)
    try:
        resp = json.loads(pathlib.Path(response_path).read_text(encoding="utf-8"), object_pairs_hook=no_duplicate_keys)
    except (OSError, ValueError):
        again("the reply was not readable")
    if not isinstance(resp, dict) or resp.get("type") != "message":
        stop("the reply was not a message")
    if resp.get("model") != model:
        stop("the reply came from a different model than the one named in limits.json")
    reason = resp.get("stop_reason")
    if reason == "schema_enforcement_failed":
        again("the reply did not fit the required form")
    if reason != "end_turn":
        stop("the checker did not finish normally (%s)" % (reason if isinstance(reason, str) and reason.isidentifier() else "unknown"))
    texts = [b.get("text") for b in resp.get("content", []) if isinstance(b, dict) and b.get("type") == "text"]
    if not texts or not isinstance(texts[-1], str):
        stop("the reply held no text")
    try:
        obj = json.loads(texts[-1], object_pairs_hook=no_duplicate_keys)
    except ValueError:
        stop("the reply text was not one JSON object")
    if not isinstance(obj, dict):
        stop("the reply text was not one JSON object")
    usage = resp.get("usage") if isinstance(resp.get("usage"), dict) else {}
    facts = {
        "model": resp.get("model"),
        "message_id": resp.get("id") if isinstance(resp.get("id"), str) else "",
        "input_tokens": usage.get("input_tokens"),
        "output_tokens": usage.get("output_tokens"),
        "response_sha256": sha256_hex(pathlib.Path(response_path).read_bytes()),
    }
    return obj, facts


# ---------------------------------------------------------------- call 1

def questions(control):
    return read_json(control / "job" / "expectations.json")["review_call1"]


def cmd_request1(a):
    control = pathlib.Path(a.control)
    qs = questions(control)
    scenario = read_json(control / "job" / "scenario.json")
    example = {"book": scenario["book"], "operation": scenario["operation"]}   # never the expected result
    lines = ["OBJECTIVE", read_text(control / "job" / "objective.md").strip(), "",
             "EXAMPLE (invented data)", json.dumps(example, indent=1), "",
             "The operation in the example is carried out once on the book in the example. "
             "The result is called the new book.", "", "QUESTIONS"]
    for q in sorted(qs):
        lines.append("%s  %s  Answer with one of: %s" % (q, qs[q]["text"], ", ".join(qs[q]["answers"])))
    schema = {
        "type": "object",
        "properties": {q: {"type": "string", "enum": qs[q]["answers"]} for q in sorted(qs)},
        "required": sorted(qs),
        "additionalProperties": False,
    }
    save_request(a.out, body(control, "review_call1.md", "\n".join(lines), schema))


def cmd_check1(a):
    control = pathlib.Path(a.control)
    qs = questions(control)
    model = read_json(control / "limits.json")["review"]["model"]
    obj, facts = reply_object(a.response, a.http_status, model)
    if sorted(obj) != sorted(qs) or any(obj[q] not in qs[q]["answers"] for q in qs):
        stop("call 1 did not answer every question from the listed answers")
    mismatches = sorted(q for q in qs if obj[q] != qs[q]["expected"])
    facts.update({
        "request_sha256": sha256_hex(pathlib.Path(a.request).read_bytes()),
        "answers": {q: obj[q] for q in sorted(qs)},
        "expected": {q: qs[q]["expected"] for q in sorted(qs)},
        "mismatches": mismatches,
        "unclear": [q for q in mismatches if obj[q] == "OBJECTIVE_DOES_NOT_SAY"],
        "disputed_tests": sorted({t for q in mismatches for t in qs[q]["tests"]}),
        "agree": not mismatches,
    })
    write_json(a.out, facts)
    print("call 1: " + ("the checker reads the objective the same way as the fixed tests"
                        if not mismatches else "DISAGREEMENT on " + ", ".join(mismatches)))


# ---------------------------------------------------------------- call 2

def ids(control):
    exp = read_json(control / "job" / "expectations.json")
    return exp["clauses"], sorted(exp["tests"])


def cmd_request2(a):
    control = pathlib.Path(a.control)
    candidate = pathlib.Path(a.candidate).read_bytes()
    check = read_json(a.check_evidence)
    tests = check.get("tests", {})
    if (check.get("validate", {}).get("canonical_sha256") != sha256_hex(candidate)
            or tests.get("candidate_sha256") != sha256_hex(candidate) or tests.get("passed") is not True):
        stop("the file handed to the checker is not the file that passed the fixed tests")
    allowed = read_json(control / "job" / "allowed.json")
    clauses, test_ids = ids(control)
    lines = ["OBJECTIVE", read_text(control / "job" / "objective.md").strip(), "",
             "FILE RULES ALREADY ENFORCED BY SOFTWARE",
             "Three top-level functions only. No imports, classes, lambdas, nested functions, try, with or attribute assignment.",
             "Built-in names allowed: " + ", ".join(allowed["builtins"]),
             "Method names allowed: " + ", ".join(allowed["methods"]), "",
             "THE FILE UNDER CHECK (untrusted text between the two marker lines)",
             "=====BEGIN FILE=====", candidate.decode("ascii").rstrip("\n"), "=====END FILE=====", "",
             "THE FIXED TESTS (written before the file existed)",
             "=====BEGIN TESTS=====", read_text(control / "job" / "test_promises.py").rstrip("\n"), "=====END TESTS=====", "",
             "RESULTS OF THE FIXED TESTS ON THIS FILE",
             json.dumps(tests.get("results", {}), sort_keys=True), "",
             "Give your verdict on the file under check."]
    schema = {
        "type": "object",
        "properties": {
            "verdict": {"type": "string", "enum": VERDICTS},
            "failed_clauses": {"type": "array", "items": {"type": "string", "enum": clauses}},
            "disputed_tests": {"type": "array", "items": {"type": "string", "enum": test_ids}},
            "notes": {"type": "string"},
        },
        "required": ["verdict", "failed_clauses", "disputed_tests", "notes"],
        "additionalProperties": False,
    }
    save_request(a.out, body(control, "review_call2.md", "\n".join(lines), schema))


def cmd_check2(a):
    control = pathlib.Path(a.control)
    clauses, test_ids = ids(control)
    model = read_json(control / "limits.json")["review"]["model"]
    obj, facts = reply_object(a.response, a.http_status, model)
    if sorted(obj) != ["disputed_tests", "failed_clauses", "notes", "verdict"]:
        stop("call 2 did not use the required form")
    verdict, failed, disputed, notes = obj["verdict"], obj["failed_clauses"], obj["disputed_tests"], obj["notes"]
    if (verdict not in VERDICTS or not isinstance(failed, list) or not isinstance(disputed, list)
            or not isinstance(notes, str) or any(c not in clauses for c in failed)
            or any(t not in test_ids for t in disputed)):
        stop("call 2 did not use the required form")
    consistent = {
        "PASS": not failed and not disputed,
        "FAIL": bool(failed) and not disputed,
        "TEST_DISPUTE": bool(disputed),
    }[verdict]
    if not consistent:
        stop("call 2 gave a verdict that does not match its own lists")
    facts.update({
        "request_sha256": sha256_hex(pathlib.Path(a.request).read_bytes()),
        "verdict": verdict,
        "failed_clauses": sorted(set(failed)),
        "disputed_tests": sorted(set(disputed)),
        "notes": notes[:2000],
        "candidate_sha256": sha256_hex(pathlib.Path(a.candidate).read_bytes()),
        "nonce": a.nonce,
        "manifest_sha256": a.manifest,
    })
    write_json(a.out, facts)
    print("call 2: " + verdict + (" " + ",".join(facts["failed_clauses"] + facts["disputed_tests"]) if verdict != "PASS" else ""))


def cmd_outputs(a):
    call1 = read_json(a.call1)
    call2 = read_json(a.call2) if a.call2 and pathlib.Path(a.call2).exists() else None
    if call1.get("agree") is not True:
        verdict, disputed = "TEST_DISPUTE", call1.get("disputed_tests", [])
    elif call2 is None:
        stop("call 2 has no recorded reply")
    else:
        verdict, disputed = call2["verdict"], call2.get("disputed_tests", [])
    evidence = {"call1": call1, "call2": call2, "verdict": verdict, "disputed_tests": disputed}
    target = os.environ.get("GITHUB_OUTPUT")
    lines = ["verdict=" + verdict,
             "evidence_b64=" + base64.b64encode(json.dumps(evidence, sort_keys=True).encode("utf-8")).decode("ascii")]
    if target:
        with open(target, "a", encoding="utf-8", newline="\n") as f:
            f.write("\n".join(lines) + "\n")
    else:
        print("\n".join("OUTPUT " + line for line in lines))
    print("review: " + verdict)


def main():
    if sys.version_info[:2] != (3, 12):
        sys.exit("STOP review: this check needs Python 3.12")
    p = argparse.ArgumentParser()
    sub = p.add_subparsers(dest="cmd", required=True)

    def add(name, fn, *args):
        sp = sub.add_parser(name)
        for arg in args:
            sp.add_argument("--" + arg, required=True)
        sp.set_defaults(fn=fn)

    add("request1", cmd_request1, "control", "out")
    add("check1", cmd_check1, "control", "request", "response", "http-status", "out")
    add("request2", cmd_request2, "control", "candidate", "check-evidence", "out")
    add("check2", cmd_check2, "control", "request", "response", "http-status", "candidate", "nonce", "manifest", "out")
    add("outputs", cmd_outputs, "call1", "call2")
    a = p.parse_args()
    a.fn(a)


if __name__ == "__main__":
    main()
