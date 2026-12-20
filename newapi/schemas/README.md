# Expected schemas

One file per endpoint (`<name>.json`), as referenced by `schema_file` in
`../config/endpoints.json`. Field names and types only, never values.

```json
{ "endpoint": "user_profile", "fields": { "login": "string", "id": "bigint", "plan": "struct", "plan.name": "string", "tags": "array", "tags[]": "string" } }
```

## Flow
1. **Baseline**: `gh workflow run newapi-check.yml --ref test -f endpoint=<name> -f mode=baseline`.
   The run uploads the inferred schema as the artifact `newapi-schemas`.
2. **Review**: download it (`gh run download <run-id> -n newapi-schemas -D newapi/schemas`), read the
   types, and fix anything inference got wrong (see `unknown` below).
3. **Commit** the file. From now on `mode=validate` (the default) compares every run against it.

## Diff categories (validate mode)
A schema describes shape and types. **`null` is compatible with every type**, so a field that
is null today (or sits under a null parent object) is fine. Whether a field must have a
value is enforced by `required_fields` in the endpoint config.

| change | severity | meaning |
|---|---|---|
| `missing` | FAIL | An expected field is gone from the response. Downstream code that reads it will break. |
| `type_changed` | FAIL | For example `bigint` → `string`. |
| `type_now_known` | WARN | The schema file says `unknown`, but the field now has real values. Put the real type in the file. |
| `new_field` | WARN | The API added a field. Usually harmless; add it to the schema when you start using it. |

`unknown` means every sampled value was `null` at baseline time (Spark would otherwise guess `string`).
Replace it with the real type from the API docs during review.
