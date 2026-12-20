# Databricks notebook source
# MAGIC %md
# MAGIC # Explore an API payload's schema
# MAGIC
# MAGIC Calls one or more API endpoints with a Bearer token from a Databricks secret
# MAGIC scope, then shows **what comes back**: status, the inferred schema (tree + DDL),
# MAGIC the data as a table, and a flattened view of nested fields.
# MAGIC
# MAGIC * Workspace output is private, so showing the full payload here is fine.
# MAGIC   (Never do this in public GitHub Actions logs.)
# MAGIC * The token comes from `dbutils.secrets` and is shown as `[REDACTED]` if ever printed.
# MAGIC * Works on **serverless**: uses `schema_of_json_agg` / `from_json` (no RDDs).
# MAGIC
# MAGIC Setup: the `sandbox-api` scope from README "Notebook test".

# COMMAND ----------

dbutils.widgets.text("scope", "sandbox-api", "Secret scope")
dbutils.widgets.text("url_key", "newapi-url", "Secret key: API URL")
dbutils.widgets.text("pat_key", "newapi-pat", "Secret key: PAT")
dbutils.widgets.text("extra_urls", "", "Extra URLs, comma-separated (same token)")
dbutils.widgets.text("save_table", "", "Optional: Delta table for raw JSON, e.g. workspace.default.api_raw")

scope = dbutils.widgets.get("scope")
base_url = dbutils.secrets.get(scope, dbutils.widgets.get("url_key"))
pat = dbutils.secrets.get(scope, dbutils.widgets.get("pat_key"))

# (label, url) pairs. The secret URL gets a label because printing it would show [REDACTED].
targets = [("secret:" + dbutils.widgets.get("url_key"), base_url)]
targets += [(u.strip(), u.strip()) for u in dbutils.widgets.get("extra_urls").split(",") if u.strip()]

# COMMAND ----------

# MAGIC %md ## 1. Call the API(s)

# COMMAND ----------

import json
import requests

session = requests.Session()
session.headers.update({"Authorization": f"Bearer {pat}", "Accept": "application/json"})

calls, records = [], []  # records: (source, one JSON document per row)
for label, url in targets:
    r = session.get(url, timeout=20)
    is_json = "json" in r.headers.get("content-type", "")
    data = r.json() if (r.ok and is_json) else None
    items = data if isinstance(data, list) else ([data] if data is not None else [])
    records += [(label, json.dumps(item)) for item in items]
    calls.append({
        "source": label,
        "status": r.status_code,
        "content_type": r.headers.get("content-type"),
        "shape": type(data).__name__ if data is not None else "n/a",
        "rows": len(items),
        "rate_limit_remaining": r.headers.get("x-ratelimit-remaining"),
    })

display(spark.createDataFrame(calls))

# COMMAND ----------

# MAGIC %md ## 2. Infer the schema (per endpoint)
# MAGIC `schema_of_json_agg` merges the schema across **all rows**, so optional fields
# MAGIC that appear in only some rows are still captured.

# COMMAND ----------

from pyspark.sql import functions as F

assert records, "No JSON rows returned - check the status table above."

raw = spark.createDataFrame(records, "source STRING, raw STRING")

schemas = {}
for row in raw.groupBy("source").agg(F.expr("schema_of_json_agg(raw)").alias("ddl"), F.count("*").alias("n")).collect():
    parsed = raw.where(F.col("source") == row["source"]).select(F.from_json("raw", row["ddl"]).alias("p")).select("p.*")
    schemas[row["source"]] = {"rows": row["n"], "ddl": row["ddl"], "df": parsed}
    print(f"===== {row['source']}  ({row['n']} row(s), {len(parsed.columns)} top-level fields)")
    print(parsed.schema.treeString())

# COMMAND ----------

# MAGIC %md ## 3. Look at the data

# COMMAND ----------

for source, s in schemas.items():
    print(f"===== {source}")
    display(s["df"])

# COMMAND ----------

# MAGIC %md ## 4. Flatten nested fields (pandas `json_normalize`)
# MAGIC Nested objects become columns like `commit_author_name`; handy for picking the fields you need.

# COMMAND ----------

import pandas as pd

for source in schemas:
    docs = [json.loads(r) for s, r in records if s == source]
    flat = pd.json_normalize(docs, sep="_")
    print(f"===== {source}: {flat.shape[1]} flattened columns")
    display(flat)

# COMMAND ----------

# MAGIC %md ## 5. (Optional) Keep the raw JSON in Delta
# MAGIC Set the `save_table` widget to append raw responses with a timestamp - the usual
# MAGIC "bronze" pattern, so you can re-parse later or spot schema drift over time.

# COMMAND ----------

save_table = dbutils.widgets.get("save_table").strip()
if save_table:
    raw.withColumn("ingested_at", F.current_timestamp()).write.mode("append").saveAsTable(save_table)
    print(f"Appended {raw.count()} row(s) to {save_table}")
else:
    print("save_table not set - nothing written.")

# COMMAND ----------

# Summary for `databricks jobs get-run-output` (status + schema only, no payload values).
dbutils.notebook.exit(json.dumps({
    "calls": [{k: c[k] for k in ("source", "status", "shape", "rows")} for c in calls],
    "schemas": {
        src: {"rows": s["rows"], "top_level_fields": len(s["df"].columns), "tree": s["df"].schema.treeString(), "ddl": s["ddl"]}
        for src, s in schemas.items()
    },
    "saved_to": save_table or None,
}))
