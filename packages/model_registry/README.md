# Shared model catalog and provider selection

The catalog describes what each provider offers. A harness still picks the
route, keys, and user interface. Do not guess support from a model name. See
[catalog types](model.zig), [selection](selection.zig), and
[live discovery](discovery.zig) for the shared APIs.

## Version 2

The on-disk catalog is a version 2 JSON document:

```json
{
  "version": 2,
  "override_scope": "provider",
  "providers": [{
    "id": "example", "name": "Example",
    "base_url": "https://example.test/v1", "api_key_env": "EXAMPLE_API_KEY",
    "models": [{
      "id": "example-model", "name": "Example model",
      "transports": ["openai-responses", "openai-chat"],
      "context_window": 131072, "max_output_tokens": 8192,
      "reasoning_efforts": ["none", "low", "high"],
      "pricing": {"input": 0.5, "output": 0}
    }]
  }]
}
```

| Object       | Required                                                | Optional/default                                                                                                                 |
| ------------ | ------------------------------------------------------- | -------------------------------------------------------------------------------------------------------------------------------- |
| Root         | `version = 2`, `providers` array                        | `override_scope = "model"` (`"model"` or `"provider"`)                                                                          |
| Provider     | `id`, `name`, `base_url`, `api_key_env`, `models` array | `source_url`, `retrieved_at`                                                                                                     |
| Model        | `id`, `name`                                            | `transports = []`, `reasoning_efforts = []`, `context_window`, `max_output_tokens`, `source_url`, `pricing = {}`, `image_resize` |
| Pricing      | —                                                       | `input`, `output`, `cache_read`, `cache_write`                                                                                   |
| Image resize | —                                                       | `max_width`, `max_height`, `max_bytes`, `jpeg_quality`                                                                           |

An image resize profile can specify any subset of its fields. Width and height
are positive pixel limits, `max_bytes` is an exclusive limit on the base64
payload length, and `jpeg_quality` is an integer from 1 to 100. Consumers supply
their defaults for omitted fields.

`override_scope` applies when a higher-priority document is merged over a
lower-priority one. `"model"` replaces matching models by ID and preserves
unmentioned lower models; `"provider"` replaces each matching provider record
and its complete model list. Per-provider files under `data/providers/` use
`"provider"`, so a higher-priority `openai-codex.json` replaces the lower Codex
provider entirely.

Each model lists its transports. Providers have no transport default. An empty
list means unknown, not OpenAI support. A catalog entry does not give an account
access or add a transport to a harness.

Efforts come from the source. `none` is sent on the wire; `off` means leave the
reasoning field out. Prices use USD per million tokens. Missing means unknown;
zero means free. Tiered rates do not fit these fields.

**Migration:** custom Lua catalogs must be converted, not just renamed. With the
previous installation, run `cpi-model-registry /path/to/models.lua > models.json`
and point `--model-registry` at the result (or install it as the user `models.json`).
Other configuration files such as `mcp.lua` are unaffected.

## Memory model

`Registry` is a plain single-threaded value owned by the host loop. It holds
exactly one catalog, materialized into a single exact-size allocation containing
the provider records, model records, token name slices, and string bytes — so
persistent memory is linear in the current catalog's size with no retained
history, no slab/power-of-two rounding, and no reference counts or mutexes.

```text
Builder (std.heap.ArenaAllocator: source bytes, tokenizer window, temporary
         records, and merge scratch)
        -> materialize: one exact-size allocation holding providers, models,
           token slices, and text bytes
Registry.catalog -> single Catalog block
        -> replace: free the previous block immediately after materializing
```

`std.heap.ArenaAllocator` holds only transient data for one ingest or mutation
and is freed before returning. Plain borrowed accessors (`providers()`, `find()`,
`findModel()`, `endpoint()`, `matchEndpoint()`) are host-thread only and valid
until the next mutation; host code stores IDs or owned copies across mutations,
and worker threads receive owned copies instead of reading the registry.

### Origins and refresh

There is no stored history of the documents that produced the current state.
Each provider and model carries an `Origin`:

| Origin     | Written by                                 | Public refresh         |
| ---------- | ------------------------------------------ | ---------------------- |
| `base`     | the bundled document and `data/providers/` | replaced by fresh data |
| `user`     | a user document or `override_scope` layer  | retained               |
| `injected` | `Registry.putProvider`                     | retained               |

A public refresh replaces a `base` provider's route fields (`name`, `base_url`,
`api_key_env`, `source_url`, `retrieved_at`) and base model listing, keeps
`user`/`injected` models, and drops `base` models the listing no longer offers.
A `user` or `injected` provider is left untouched. Route and metadata updates
take effect at the next host selection point rather than mid-turn. That is why
the load APIs take an explicit origin per source: `Registry.loadSources` states
which documents are public catalog data and which are user overrides.

## Per-provider data and online refresh

Built-in catalog data is stored as one version 2 JSON document per provider in
[`data/providers/`](data/providers/). `data/models.json` is the combined
bundled fallback. The provider layer in [`providers.zig`](providers.zig) fetches
a provider catalog into the same in-memory `Provider`/`Model` types and can
serialize it back to version 2 JSON (`providers.fetch`, `providers.fetchDocument`,
`Registry.serialize`, `Registry.serializeProvider`). Providers without a listing
endpoint, or whose listing lacks metadata (for example OpenAI docs/limits and
DeepSeek transports/pricing), are maintained from their dedicated source or the
models.dev snapshot; listing refreshes retain reference metadata for matching
models.

Refresh provider files and rebuild the combined fallback:

```sh
cpi-model-registry --refresh --output packages/model_registry/data/providers
cpi-model-registry --combine --input packages/model_registry/data/providers \
  --output packages/model_registry/data/models.json
```

Without credentials the native listing providers that require keys are skipped
with a warning; explicit `--provider ID` fails instead. Models.dev providers are
refreshed in one snapshot fetch. The Fireworks built-in provider uses the public
model library for its committed serverless catalog and the account-scoped
`/v1/accounts/{account_id}/models` endpoint for credentialed live discovery.
Fireworks API keys belong to a user or service account and are subject to the
account role, permission preset, and account-wide model access policy. Set
`FIREWORKS_ACCOUNT_ID` (default `fireworks` for the public serverless account)
when discovering models in another account; the key itself does not select the
account ID in the API path. Service-account keys should use the narrowest role
or custom permissions needed for inference.

## First-party ground truth

[`data/first_party_sources.json`](data/first_party_sources.json) retains:

- OpenAI's complete model documentation index and linked model pages, including
  explicit model IDs, snapshots/aliases, supported endpoint tables, limits,
  effort declarations, and pricing;
- DeepSeek's model-list/Responses/pricing documentation and authenticated
  `/models` metadata;
- a metadata-only capture of the authenticated OpenAI subscription/Codex model
  list. Hidden offers are excluded from picker data.

A paid subscription and a public API offer are separate, even for the same model
ID. Do not fill gaps from the other offer. Direct sources win over aggregators;
OpenRouter data describes OpenRouter offers only.

The saved subscription list shows one account's view. Client version can filter
it. Use the [pinned version](data/codex_client_version.txt), not a placeholder.
A missing entry does not prove lack of access. The
[saved data](data/first_party_sources.json) holds the evidence and exact values.

### Capture and refresh

Replay the retained input without network access:

```sh
python3 -B packages/model_registry/scripts/first_party.py
```

Explicitly acquire public docs, optionally including authenticated model lists:

```sh
python3 -B packages/model_registry/scripts/first_party.py --acquire
python3 -B packages/model_registry/scripts/first_party.py --acquire \
  --auth "$HOME/.pi/agent/auth.json"
```

`--auth` explicitly authorizes GETs to the fixed first-party model-list
endpoints. Only a metadata whitelist is retained: no tokens, refresh tokens,
account IDs, instructions, or other account fields. It makes no inference
requests, follows no authenticated redirects, and does not refresh OAuth tokens.
Absent credentials skip that API; HTTP/authentication failures are reported.
Public documentation redirects must stay on their original HTTPS host.

Then rebuild the complete catalog. The canonical maintenance workflow writes
retained first-party providers to per-provider documents, refreshes public
providers with `cpi-model-registry`, and validates/combines every provider file:

```sh
python3 -B packages/model_registry/scripts/first_party.py \
  --providers-dir packages/model_registry/data/providers >/dev/null
cpi-model-registry --refresh --output packages/model_registry/data/providers
cpi-model-registry --combine --input packages/model_registry/data/providers \
  --output packages/model_registry/data/models.json
```

`--refresh` skips credential-required providers (OpenAI, Codex, DeepSeek) and
refreshes public providers: Fireworks public serverless catalog, OpenRouter,
and models.dev providers. `--combine` requires one provider document per file,
matching filename/id, provider scope, non-empty models, and a `retrieved_at`
timestamp; it rejects credential-scoped Fireworks account listings. The legacy
Python `model_registry.py refresh` remains available for offline aggregator
conversion tests but is not the canonical provider-directory rebuild.

`--first-party-input PATH` selects another retained bundle. For fully offline,
byte-reproducible refresh also supply `--models-dev-input PATH`,
`--models-dev-retrieved-at TIMESTAMP`, `--openrouter-input PATH`, and
`--openrouter-retrieved-at TIMESTAMP`. Preserve original raw source inputs and
timestamps; normalized catalog files are not raw snapshots.

`--output PATH` chooses a destination. Writes use a complete validated temporary
file, flush/fsync, and atomic replacement. Acquisition/conversion failure leaves
the existing destination untouched. Acquisition warns above the source-size
threshold; it does not cap download size. Network socket timeouts are not
whole-operation deadlines. Catalog refresh rejects empty source catalogs.

The optional `data/api_overrides.json` overlay is for exact, separately reviewed
fallback-provider claims, not a first-party model allowlist. Its entries contain
`provider_id`, `model_id`, `api`, `reference_url`, and `reviewed_at`.
Contradictions with source transports and duplicate claims fail; stale IDs warn
without adding offers. An annotation never removes other source-established
transports.

## Shared Zig APIs

```zig
var catalog = registry.Registry.init(allocator, io);
defer catalog.deinit();
try catalog.loadSources(&.{.{ .path = path, .origin = .user }}, true);
const provider = catalog.find("deepseek").?;
const model = provider.find("deepseek-flash").?;
if (model.supports("openai-responses")) {
    const limits = registry.selection.limits(model, .{}, .{});
    _ = limits;
    const thinking = try model.thinkingProfile();
    _ = thinking;
}
```

`Registry.loadSources` accepts in-memory bytes or file paths with an explicit
`Origin` per source, ordered lowest priority first, applying each document's
`override_scope`; `load`, `parse`, `parseUser`, and `bundled` are convenience
wrappers. `Registry.serialize` and `Registry.serializeScoped` serialize the
merged in-memory catalog. `CatalogRefresh` owns async online fetch, and applies
completed public provider updates (route fields and models for `base`-origin
providers, retaining `user`/`injected` overrides) on the host thread;
`providers.fetch`/`fetchDocument` perform provider-specific HTTP fetch and
conversion.

Match on endpoint and model ID, not name alone. See [selection](selection.zig)
for limit overrides and provider defaults.

[Discovery](discovery.zig) lists models for an authorized route; [Refresh](Refresh.zig)
keeps a listing current. A successful list determines membership, even when empty.
Reference metadata fills gaps. On failure, `fallback_reason` distinguishes the
reference list from a live result. The host chooses credentials and refresh policy.

## cpi-minimal integration

See [Minimal's registry setup](../cpi_minimal/README.md#shared-model-registry).
A context window guides local compaction; it is not a setting agreed with the
provider.

## CLI and verification

```sh
python3 -B packages/model_registry/scripts/model_registry.py validate
python3 -B packages/model_registry/scripts/model_registry.py list --provider deepseek
python3 -B packages/model_registry/scripts/model_registry.py show openai gpt-5.6-sol
anyzig 0.17.1 build --fork "$HOME/Kit.zig" test-model-registry
```

 strict UTF-8 JSON directly and validates the catalog before writing.

The tests verify the complete first-party projection, source transport tables,
novel IDs, direct DeepSeek defaults, live discovery limits/efforts, injection
ownership across teardown and growth. The same projection check rejects the
[SHA-pinned catalog fixture](scripts/fixtures/aggregator-models.json.gz) from
historical commit `a381e0c`, which left GPT-5.6 transport-unclassified and used
aggregator metadata for direct providers. Root `test` and `test-model-registry`
run the package checks.
