# honcho

Portainer stack configuration for [Honcho](https://github.com/plastic-labs/honcho) — AI memory layer for stateful agents.

Upstream version: **v3.6.2**

## How it works

The image is built locally on the Docker host from the upstream repo, then referenced by name in the Portainer stack. No registry required.

## First-time setup (run on TrueNAS as root)

Copy the repo files to `/mnt/tank/docker/honcho` on TrueNAS (via SCP or SMB share), then:

**1. Build the image**

```bash
cd /mnt/tank/docker/honcho
bash build.sh
```

Clones `plastic-labs/honcho` at the pinned tag and builds `honcho:latest` locally.

**2. Create host directories and set ownership**

```bash
bash setup.sh
```

Creates `/mnt/tank/docker/honcho/{postgres,redis,logs}` with correct ownership:

| Directory | Owner | Who |
|---|---|---|
| `postgres` | 999:999 | postgres runtime user |
| `redis` | 999:999 | redis runtime user |
| `logs` | 100:101 | honcho app runtime user |

## Portainer stack setup

1. Add stack → Git repository → `https://github.com/mfarley2080/honcho`
2. Authentication: GitHub personal access token (repo is private)
3. Compose file: `honcho-portainer.yml`
4. Add these environment overrides in Portainer (do not commit to git):

| Variable | Description |
|---|---|
| `DB_PASSWORD` | Strong random password for postgres |
| `LLM_API_KEY` | LiteLLM key for LLM calls (deriver, dialectic, summary, dream) |
| `EMBEDDING_API_KEY` | LiteLLM key for embedding calls — can be the same as `LLM_API_KEY` or different |
| `AUTH_JWT_SECRET` | JWT secret — `python3 -c "import secrets; print(secrets.token_hex(32))"` |
| `AUTH_USE_AUTH` | `true` to require JWT auth on all API requests (recommended for production) |

The compose file contains the non-secret defaults because this Portainer stack does not consume `stack.env`. Override them in Portainer when needed. LLM and embedding endpoints are independent — `LLM_BASE_URL` / `LLM_MODEL` control all reasoning components; `EMBEDDING_BASE_URL` / `EMBEDDING_MODEL` / `EMBEDDING_DIMENSIONS` control the embedding pipeline.

6. Deploy

## Troubleshooting

### StartupValidationError: embedding dim mismatch

Alembic migrations hardcode `vector(1536)` regardless of `EMBEDDING_VECTOR_DIMENSIONS`. If you deploy with a non-default dimension (e.g. 1024 for mxbai-embed-large), the API will refuse to start until the schema is updated.

**Fix (fresh deploy — no real data).** Index names changed in v3.6 (e.g. `ix_message_embeddings_embedding_hnsw`), so the manual SQL below may not drop the current HNSW index; prefer `configure_embeddings.py` (next fix) when on v3.6+:

```bash
docker exec -it honcho-database-1 psql -U postgres postgres -c "
  DROP INDEX IF EXISTS ix_message_embeddings_embedding;
  ALTER TABLE message_embeddings ALTER COLUMN embedding TYPE vector(1024) USING NULL;
  DROP INDEX IF EXISTS ix_documents_embedding;
  ALTER TABLE documents ALTER COLUMN embedding TYPE vector(1024) USING NULL;
"
```

Replace `1024` with your `EMBEDDING_DIMENSIONS` value. Then restart the api service in Portainer.

**Fix (existing data):** Use the upstream migration script, which handles both tables and their HNSW indexes atomically. The API must be reachable to exec into:

```bash
docker exec -it honcho-api-1 uv run python scripts/configure_embeddings.py --yes
```

This script refuses to run if any non-null embeddings exist — re-embedding out-of-band into a fresh deployment is required in that case.

### Deriver not processing messages (queue stays pending)

The deriver batches work by default and only processes a session once it has accumulated ≥ 1024 tokens of messages. Short test conversations will sit pending indefinitely.

To bypass the threshold and process immediately, set `DERIVER_FLUSH_ENABLED=true` as a Portainer environment override and redeploy. This is appropriate for low-traffic deployments where loss of short sessions is a concern.

## Security patches

CVE-2026-48710 (starlette BadHost) was fixed upstream in v3.3.0 (starlette 1.6.0), so
it needs no patch.

`build.sh` pins minimum fixed versions of vulnerable Python dependencies in the
`SECURITY_PINS` list (audited 2026-12-11 with `pip-audit` against upstream's `uv.lock`).
A package is upgraded only when the locked version is older, so a newer upstream tag
is never downgraded, and the build fails if a pin does not take effect. Pinned:
json-repair, pypdf, pyjwt, urllib3, aiohttp, cryptography, pyasn1, multidict,
opentelemetry-api, pydantic-settings. Remove an entry once upstream ships a lock at or
above it.

The build also uses `docker build --pull --no-cache`, so each build picks up the
current `python:3.13-slim-bookworm` base (CPython and Debian security patches). A rebuild
can take up to an hour on gringotts.

Known and not fixable: `orjson` 3.11.9 (PYSEC-2026-4403/4405/4406) has no patched
release as of 2026-12-11. It is only pulled in by the optional chromadb and turbopuffer
backends, which this stack does not use (pgvector). Re-audit when upgrading.

## Updating upstream version

Edit the `TAG` variable in `build.sh`, re-run it on TrueNAS, then recreate the stack in Portainer.

`build.sh` reuses the `honcho:<TAG>` and `honcho:latest` tags, so before rebuilding keep a
rollback copy: `sudo docker tag honcho:latest honcho:prepatch`. To roll back:
`sudo docker tag honcho:prepatch honcho:latest`, then recreate the stack.

Running containers keep their old image after a rebuild. The compose file uses the local
`honcho:latest` image, so recreate the api and deriver services in Portainer (Update the
stack, or Recreate each container) to pick up the new image.

### Upgrade notes

**v3.2.0 -> v3.6.2 (2026-11-21).** Reviewed against the upstream 3.2.1-3.6.2 release
notes; no compose/env changes were required (all `LLM_OPENAI_*`, `*_MODEL_CONFIG__*`,
`EMBEDDING_*`, `DERIVER_FLUSH_ENABLED`, `LOCAL_METRICS_FILE`, `REASONING_TRACES_FILE`
names are unchanged, and `docker/entrypoint.sh` still runs migrations on api start).

Before upgrading:

1. **Back up Postgres** (ZFS snapshot of `/mnt/tank/docker/honcho/postgres` or `pg_dump`).
   Upstream says releases from 3.2.2 on run against the new schema, so 3.2.2+ is a
   rollback target, but 3.2.0/3.2.1 are not.
2. **Expect a slow first start.** 14 migrations run, mainly `e5fe7f8bcf62` (adds
   `tenant_id` and rebuilds primary/foreign keys). 3.6.1+ builds these without holding
   long read/write locks, but each statement is bounded by a 5-minute `statement_timeout`.
   Watch `docker logs honcho-api-1`; the deriver waits for the api healthcheck.
3. Rebuild with `bash build.sh`, then re-pull/redeploy the stack so api and deriver
   both move to the new image together.

Behavior changes worth knowing:

- Embeddings now auto-select `encoding_format=float` for non-OpenAI hosts, so the
  LiteLLM `drop_params` workaround should no longer be needed (leave it; harmless).
- Existing `vector(1024)` columns are untouched; the startup validator still checks
  `EMBEDDING_DIMENSIONS` against the schema.
- Peer chat answers as a single turn; streamed chat usually arrives as one chunk.
- Startup refuses to boot if `queue_item_batches` (new in 3.6.0) or its triggers are
  missing, which means a failed/partial migration shows up as an api crash loop.
- Langfuse: self-hosted must be >= v4.59.0 (not used here).
- Removed settings (`DIALECTIC_HISTORY_TOKEN_LIMIT`, `DREAM_HISTORY_TOKEN_LIMIT`,
  `LANGFUSE_EXPORTER_MODE`) are ignored if left set; none are used here.

## Services

| Service | Image | Role |
|---|---|---|
| api | honcho:latest | FastAPI server on port 8000 |
| deriver | honcho:latest | Background memory worker |
| database | pgvector/pgvector:pg15 | PostgreSQL + pgvector extension |
| redis | redis:8.2 | Cache and job queue |

`pgvector` is a PostgreSQL extension that adds a vector data type and similarity search — Honcho uses it to store AI embeddings for semantic memory retrieval.
