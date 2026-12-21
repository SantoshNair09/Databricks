# Databricks notebook source
# MAGIC %md
# MAGIC # OneStream PAT test (temporary, interactive cluster)
# MAGIC Reads the PAT from AWS Secrets Manager with boto3, calls the API with a Bearer
# MAGIC header and infers the payload schema. Prints **only** key names, status codes,
# MAGIC field names and types: never the PAT or response values.
# MAGIC
# MAGIC * `credential` empty -> boto3 default chain (client: cluster instance profile)
# MAGIC * `credential` set   -> Unity Catalog service credential (sandbox)

# COMMAND ----------

dbutils.widgets.text("secret_name", "sandbox-onestream/api")
dbutils.widgets.text("region", "eu-west-1")
dbutils.widgets.text("credential", "sandbox-onestream-reader")
dbutils.widgets.text("url", "")  # empty -> use api_url stored in the secret

secret_name = dbutils.widgets.get("secret_name").strip()
region = dbutils.widgets.get("region").strip()
credential = dbutils.widgets.get("credential").strip()
url_override = dbutils.widgets.get("url").strip()

# COMMAND ----------

# Cell 1: read the secret
import json

import boto3

if credential:
    provider = dbutils.credentials.getServiceCredentialsProvider(credential)
    session = boto3.Session(botocore_session=provider, region_name=region)
else:
    session = boto3.Session(region_name=region)

raw = session.client("secretsmanager").get_secret_value(SecretId=secret_name)["SecretString"]

try:
    secret = json.loads(raw)
    secret_format = "json"
except json.JSONDecodeError:
    secret, secret_format = None, "string"
if not isinstance(secret, dict):  # plain string secret = the PAT itself
    secret = {"pat": raw}
del raw

key_names = sorted(secret) if secret_format == "json" else []
pat = secret.get("pat") or secret.get("token")
url = url_override or secret.get("api_url")
del secret

print({"secret_format": secret_format, "key_names": key_names,
       "pat_found": bool(pat), "pat_is_placeholder": pat == "CHANGE_ME", "url_set": bool(url)})

# COMMAND ----------

# Cell 2: call the API (status + content type only)
import requests

resp = requests.get(url, headers={"Authorization": f"Bearer {pat}", "Accept": "application/json"}, timeout=30)
del pat
http_status = resp.status_code
content_type = resp.headers.get("Content-Type", "")
print({"http_status": http_status, "content_type": content_type})

# COMMAND ----------

# Cell 3: schema only (field names + types, no values)
top_level_fields, schema_ddl = [], None
if http_status == 200 and "json" in content_type:
    body = resp.json()
    records = body if isinstance(body, list) else [body]
    top_level_fields = sorted({k for r in records if isinstance(r, dict) for k in r})
    df = spark.createDataFrame([(json.dumps(r),) for r in records], "j string")
    schema_ddl = df.selectExpr("schema_of_json_agg(j) AS s").first()["s"]
    print(f"{len(records)} record(s), {len(top_level_fields)} top-level fields")
    print(schema_ddl)
del resp

# COMMAND ----------

dbutils.notebook.exit(json.dumps({
    "secret_format": secret_format, "key_names": key_names, "http_status": http_status,
    "content_type": content_type, "top_level_fields": top_level_fields, "schema_ddl": schema_ddl,
}))
