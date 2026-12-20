# Databricks notebook source
# MAGIC %md
# MAGIC # Test the "new API" from Databricks (no GitHub involved)
# MAGIC
# MAGIC Reads the API URL and PAT from a Databricks secret scope and calls the API
# MAGIC with a Bearer token. Prints only the HTTP status code - never the token.
# MAGIC
# MAGIC Setup (local terminal, see README "Notebook test"):
# MAGIC ```
# MAGIC databricks secrets create-scope sandbox-api
# MAGIC databricks secrets put-secret sandbox-api newapi-url --string-value "https://api.github.com/user"
# MAGIC databricks secrets put-secret sandbox-api newapi-pat        # prompts, value not echoed
# MAGIC ```

# COMMAND ----------

dbutils.widgets.text("scope", "sandbox-api", "Secret scope")
dbutils.widgets.text("url_key", "newapi-url", "Secret key: API URL")
dbutils.widgets.text("pat_key", "newapi-pat", "Secret key: PAT")

scope = dbutils.widgets.get("scope")
api_url = dbutils.secrets.get(scope, dbutils.widgets.get("url_key"))
pat = dbutils.secrets.get(scope, dbutils.widgets.get("pat_key"))  # shown as [REDACTED] if printed

# COMMAND ----------

import requests

resp = requests.get(
    api_url,
    headers={"Authorization": f"Bearer {pat}", "Accept": "application/json"},
    timeout=20,
)
print(f"New API HTTP status: {resp.status_code}")

# Negative check: the same call without a token should be rejected (401 on httpbin).
no_auth = requests.get(api_url, timeout=20)
print(f"New API without token HTTP status: {no_auth.status_code}")

assert resp.status_code == 200, f"Expected 200 with Bearer token, got {resp.status_code}"

# Status codes only - readable via `databricks jobs get-run-output`.
import json

dbutils.notebook.exit(json.dumps({"with_token": resp.status_code, "without_token": no_auth.status_code}))
