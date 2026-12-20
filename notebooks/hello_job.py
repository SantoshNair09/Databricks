# Databricks notebook source
# Sandbox CI smoke test, run by the job "<prefix>ci-hello" as the CI service principal.
import json

current_user = spark.sql("SELECT current_user() AS u").first()["u"]

print("hello")
print(f"current user: {current_user}")

# Returned to `databricks jobs get-run-output` so the GitHub workflow can show it.
dbutils.notebook.exit(json.dumps({"message": "hello", "current_user": current_user}))
