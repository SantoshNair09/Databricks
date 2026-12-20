# Databricks notebook source
# MAGIC %md
# MAGIC # New API: connection, payload and schema validation
# MAGIC
# MAGIC Stand-in for the OneStream pattern. For each endpoint in `config/endpoints.json`:
# MAGIC 1. call it with the PAT from a **Databricks secret scope** (put there by GitHub Actions),
# MAGIC 2. validate the payload (status, JSON, record count, required fields),
# MAGIC 3. infer the schema and compare it with `schemas/<endpoint>.json`.
# MAGIC
# MAGIC **Modes:** `baseline` returns the inferred schema so it can be reviewed and committed;
# MAGIC `validate` compares against the committed schema and FAILs on breaking changes.
# MAGIC
# MAGIC **Output rules:** the exit JSON (read by CI, whose logs may be public) holds only
# MAGIC statuses, counts, field names/types and PASS/WARN/FAIL - never payload values or the token.
# MAGIC Full payloads are `display()`ed below only for interactive use inside the workspace.

# COMMAND ----------

import json
import os
from datetime import datetime, timezone

dbutils.widgets.text("endpoint", "all", "Endpoint name or 'all'")
dbutils.widgets.dropdown("mode", "validate", ["validate", "baseline"], "Mode")
dbutils.widgets.text("base_url", "https://api.github.com", "API base URL (not secret)")
dbutils.widgets.text("secret_scope", "sandbox-api", "Secret scope")
dbutils.widgets.text("secret_key", "newapi-pat", "Secret key holding the PAT")
dbutils.widgets.text("root_dir", "", "Folder with config/ and schemas/ (blank = this notebook's folder)")
dbutils.widgets.text("git_sha", "interactive", "Git SHA (traceability only)")
dbutils.widgets.text("bronze_table", "", "Optional Delta table for raw JSON (blank = off)")

W = {k: dbutils.widgets.get(k).strip() for k in
     ["endpoint", "mode", "base_url", "secret_scope", "secret_key", "root_dir", "git_sha", "bronze_table"]}

# Where config/ and schemas/ live: CI passes root_dir; interactively we use this notebook's folder.
root_dir = W["root_dir"] or os.path.dirname(
    dbutils.notebook.entry_point.getDbutils().notebook().getContext().notebookPath().get())
if not root_dir.startswith("/Workspace"):
    root_dir = "/Workspace" + root_dir

with open(f"{root_dir}/config/endpoints.json") as f:
    config = json.load(f)

selected = [e for e in config["endpoints"] if W["endpoint"] in ("all", e["name"])]
assert selected, f"No endpoint named {W['endpoint']!r} in config/endpoints.json"

# The PAT only ever comes from the secret scope; notebook output shows it as [REDACTED].
pat = dbutils.secrets.get(W["secret_scope"], W["secret_key"])
print(f"mode={W['mode']}  endpoints={[e['name'] for e in selected]}  root_dir={root_dir}")

# COMMAND ----------

# MAGIC %md ## Helpers

# COMMAND ----------

import requests
from requests.adapters import HTTPAdapter
from urllib3.util.retry import Retry
from pyspark.sql import functions as F
from pyspark.sql.types import ArrayType, StructType

auth = config.get("auth", {"header": "Authorization", "scheme": "Bearer"})
session = requests.Session()
session.mount("https://", HTTPAdapter(max_retries=Retry(
    total=3, backoff_factor=1, status_forcelist=[429, 500, 502, 503, 504],
    allowed_methods=["GET", "POST"], respect_retry_after_header=True, raise_on_status=False)))
session.headers.update({
    auth["header"]: f"{auth['scheme']} {pat}".strip(),
    "Accept": "application/json",
})

MISSING = object()


def extract_records(data, records_path):
    """'$' = the whole body; '$.data.items' = walk keys. Always returns a list (or None)."""
    node = data
    if records_path not in ("$", "", None):
        for part in records_path.removeprefix("$.").split("."):
            node = node.get(part) if isinstance(node, dict) else None
    if node is None:
        return None
    return node if isinstance(node, list) else [node]


def get_path(record, dotted):
    node = record
    for part in dotted.split("."):
        if not isinstance(node, dict) or part not in node:
            return MISSING
        node = node[part]
    return node


def observed_non_null(value, path="", seen=None):
    """Paths (same notation as flatten_schema) that had at least one non-null value."""
    seen = set() if seen is None else seen
    if value is None:
        return seen
    if path:
        seen.add(path)
    if isinstance(value, dict):
        for k, v in value.items():
            observed_non_null(v, f"{path}.{k}" if path else k, seen)
    elif isinstance(value, list):
        for item in value:
            observed_non_null(item, f"{path}[]", seen)
    return seen


def flatten_schema(dt, prefix=""):
    """StructType -> {'a': 'bigint', 'b': 'struct', 'b.c': 'string', 'l': 'array', 'l[]': 'string', ...}"""
    out = {}
    children = []
    if isinstance(dt, StructType):
        children = [(f"{prefix}.{f.name}" if prefix else f.name, f.dataType) for f in dt.fields]
    elif isinstance(dt, ArrayType):
        children = [(f"{prefix}[]", dt.elementType)]
    for path, child in children:
        if isinstance(child, StructType):
            out[path] = "struct"
        elif isinstance(child, ArrayType):
            out[path] = "array"
        else:
            out[path] = child.simpleString()
        if isinstance(child, (StructType, ArrayType)):
            out.update(flatten_schema(child, path))
    return out


import re


def ancestors(path):
    """'a.b[].c' -> ['a', 'a.b', 'a.b[]']"""
    out = []
    for m in re.finditer(r"\.|\[\]", path):
        out.append(path[:m.start()])
        if m.group() == "[]" and m.end() < len(path):
            out.append(path[:m.end()])
    return list(dict.fromkeys(p for p in out if p and p != path))  # de-duplicate, keep order


def compare_schema(expected, actual):
    """
    Schema = shape and types. null is compatible with every type (presence is enforced
    separately by required_fields), so:
      - field missing from the response                         -> FAIL  (unless a parent was null)
      - type changed, e.g. bigint -> string                      -> FAIL
      - field now null everywhere ('unknown') or under a null parent -> OK
      - field 'unknown' in the baseline but typed now           -> WARN  (update the schema file)
      - field not in the baseline                                -> WARN  (new_field)
    """
    diffs = []
    for path, exp_type in expected.items():
        act_type = actual.get(path)
        if act_type is None:
            if any(actual.get(a) == "unknown" for a in ancestors(path)):
                continue  # parent object/array was null in this response
            diffs.append({"path": path, "expected": exp_type, "actual": None, "change": "missing", "severity": "FAIL"})
        elif act_type == exp_type or act_type == "unknown":
            continue
        elif exp_type == "unknown":
            diffs.append({"path": path, "expected": exp_type, "actual": act_type,
                          "change": "type_now_known", "severity": "WARN"})
        else:
            diffs.append({"path": path, "expected": exp_type, "actual": act_type,
                          "change": "type_changed", "severity": "FAIL"})
    for path, act_type in actual.items():
        if path not in expected and not any(expected.get(a) == "unknown" for a in ancestors(path)):
            diffs.append({"path": path, "expected": None, "actual": act_type, "change": "new_field", "severity": "WARN"})
    return sorted(diffs, key=lambda d: (d["severity"] != "FAIL", d["path"]))


def worst(results):
    return "FAIL" if "FAIL" in results else ("WARN" if "WARN" in results else "PASS")

# COMMAND ----------

# MAGIC %md ## Run the checks

# COMMAND ----------

summaries, frames = [], {}

for ep in selected:
    s = {"name": ep["name"], "method": ep["method"], "path": ep["path"], "checks": [], "schema_diff": []}
    summaries.append(s)

    def check(name, ok, detail="", severity_if_bad="FAIL"):
        s["checks"].append({"check": name, "result": "PASS" if ok else severity_if_bad, "detail": detail})
        return ok

    # 1) Call the API
    try:
        r = session.request(ep["method"], W["base_url"].rstrip("/") + ep["path"],
                            params=ep.get("query") or None, json=ep.get("body"),
                            timeout=ep.get("timeout_seconds", 30))
        s["status"] = r.status_code
    except requests.RequestException as exc:
        s["status"] = None
        check("http_call", False, type(exc).__name__)
        continue
    if not check("http_2xx", 200 <= r.status_code < 300, f"status {r.status_code}"):
        continue

    # 2) Payload checks
    if not check("json_content_type", "json" in r.headers.get("content-type", ""), r.headers.get("content-type", "")):
        continue
    try:
        data = r.json()
    except ValueError:
        check("json_parses", False, "body is not valid JSON")
        continue
    records = extract_records(data, ep.get("records_path", "$"))
    if not check("records_found", records is not None, f"records_path {ep.get('records_path')}"):
        continue
    s["records"] = len(records)
    check("min_records", len(records) >= ep.get("min_records", 1), f"{len(records)} >= {ep.get('min_records', 1)}")
    if not check("records_are_objects", all(isinstance(x, dict) for x in records), "every record is a JSON object"):
        continue
    for field in ep.get("required_fields", []):
        bad = sum(1 for rec in records if get_path(rec, field) in (MISSING, None))
        check(f"required:{field}", bad == 0, f"{bad} record(s) missing or null")
    if not records:
        continue

    # 3) Schema: infer (merged across all records), mark all-null fields as 'unknown'
    raw = spark.createDataFrame([(ep["name"], json.dumps(x)) for x in records], "endpoint STRING, raw STRING")
    ddl = raw.selectExpr("schema_of_json_agg(raw) AS s").first()["s"]
    parsed = raw.select(F.from_json("raw", ddl).alias("p")).select("p.*")
    seen = set()
    for x in records:
        observed_non_null(x, "", seen)
    actual = {p: (t if p in seen else "unknown") for p, t in flatten_schema(parsed.schema).items()}
    s["field_count"] = len(actual)
    frames[ep["name"]] = (raw, parsed, records)

    schema_path = f"{root_dir}/{ep['schema_file']}"
    expected = None
    if os.path.exists(schema_path):
        with open(schema_path) as f:
            expected = json.load(f)["fields"]

    if W["mode"] == "baseline":
        s["inferred_schema"] = {
            "endpoint": ep["name"], "method": ep["method"], "path": ep["path"],
            "generated_at": datetime.now(timezone.utc).isoformat(timespec="seconds"),
            "git_sha": W["git_sha"], "records_sampled": len(records), "fields": actual,
        }
        if expected is not None:  # informational only in baseline mode
            s["schema_diff"] = compare_schema(expected, actual)
        check("schema_baseline", True, f"{len(actual)} fields inferred; review and commit {ep['schema_file']}")
    elif expected is None:
        check("schema_file_exists", False, f"{ep['schema_file']} not found - run mode=baseline first")
    else:
        s["schema_diff"] = compare_schema(expected, actual)
        sev = worst([d["severity"] for d in s["schema_diff"]])
        check("schema_matches", sev == "PASS",
              f"{sum(d['severity'] == 'FAIL' for d in s['schema_diff'])} breaking, "
              f"{sum(d['severity'] == 'WARN' for d in s['schema_diff'])} warning(s)",
              severity_if_bad=sev if sev != "PASS" else "FAIL")

for s in summaries:
    s["result"] = worst([c["result"] for c in s["checks"]])

display(spark.createDataFrame(
    [(s["name"], c["check"], c["result"], c["detail"]) for s in summaries for c in s["checks"]],
    "endpoint STRING, check STRING, result STRING, detail STRING"))

# COMMAND ----------

# MAGIC %md ## Look at the payload (interactive only - stays in the workspace)

# COMMAND ----------

import pandas as pd

for name, (raw, parsed, records) in frames.items():
    print(f"===== {name}: {len(records)} record(s)")
    print(parsed.schema.treeString())
    display(parsed)
    display(pd.json_normalize(records, sep="_"))

# COMMAND ----------

# MAGIC %md ## Optional: keep raw JSON in Delta (bronze)

# COMMAND ----------

if W["bronze_table"]:
    for name, (raw, _, _) in frames.items():
        (raw.withColumn("git_sha", F.lit(W["git_sha"]))
            .withColumn("ingested_at", F.current_timestamp())
            .write.mode("append").saveAsTable(W["bronze_table"]))
    print(f"Appended raw JSON to {W['bronze_table']}")

# COMMAND ----------

# Exit JSON for CI: statuses, counts, field names/types, PASS/WARN/FAIL. No payload values, no token.
dbutils.notebook.exit(json.dumps({
    "mode": W["mode"],
    "git_sha": W["git_sha"],
    "overall": worst([s["result"] for s in summaries]),
    "endpoints": summaries,
}))
