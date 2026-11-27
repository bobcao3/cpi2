# Minimal startup, large-journal resume, and first paint

## Result

On a Ryzen 7 255 with Zig 0.17.1 (`ReleaseSafe`), Minimal reached the first complete terminal refresh in **73 ms fresh** and **550 ms on resume**. The resumed session was a real Zstandard journal: 71,544,181 file bytes (68.2 MiB), 189,751,500 replayed JSONL bytes (181.0 MiB), 4,105 transactions, 6,827 frames. The original journal was not modified.

Five launches per cell, median with min–max. `--timings` was enabled in both groups; the first two rows did not use Chrome tracing.

| Case | Launch → Zig `main` | `main` → first flush | Launch → complete frame read from PTY |
|---|---:|---:|---:|
| Fresh, in memory | 2.17 ms | 70.39 ms | 72.83 ms (71.35–74.55) |
| Resume | 2.27 ms | 546.60 ms | 549.72 ms (536.76–554.20) |
| Fresh, traced | 2.38 ms | 71.38 ms | 74.04 ms (73.29–84.21) |
| Resume, traced | 2.31 ms | 547.05 ms | 549.33 ms (540.94–557.58) |

Launch is the parent timestamp immediately before creating the child and its controlling PTY. First flush is the app's timestamp after `draw` returns. The external measurement checks the first synchronized-output terminator with the workspace footer present. This measures a complete terminal update, not when a terminal emulator or compositor presents pixels. Trace export, exit rendering, and shutdown are excluded.

## Resume timeline

Approximate median endpoints, relative to launch, from the five traced resume runs. Independently computed medians need not add up exactly.

| Main startup phase | Start → end | Median span |
|---|---:|---:|
| Journal recovery, including its concurrent pipeline | 5 → 270 ms | 265 ms |
| Model registry load | 270 → 300 ms | 29 ms |
| Controller creation/refresh | 300 → 424 ms | 122 ms |
| Build the UI transcript | 431 → 498 ms | 68 ms |
| First draw: formatting, layout, and terminal flush | 498 → 549 ms | 53 ms |

Worker bootstrap was **105 ms inside controller creation** (including 73 ms worker initialization and 12 ms bootstrap commit). This is not all JSON. Kit's initial terminal row encoder measured about **0.02 ms** inside first draw; the rest of first draw was not isolated further.

## JSON-related work

| Work before first paint | Median | Scope |
|---|---:|---|
| Journal member input + Zstandard decode | **248.5 ms** | Active reader/decoder-stage time, not JSON. |
| Journal transaction parsing | **204.6 ms** | Active parser-stage time; frame splitting, JSON decoding, allocation, and semantic frame/transaction checks. |
| ↳ JSON frame decode during recovery | **193.8 ms** (188.8–199.4) | `cpi.json.journal.frame_decode`: envelope and payload decode, grammar/domain checks, and tree construction for dynamic payloads. Includes recovery-time frame re-reads (7,154 spans for 6,827 primary frames). Not tokenizer-only; do not add to the parser-stage time. |
| Replay state preparation | **115.2 ms** | Active state application. Includes 41.2 ms in extension reducers and 31.8 ms projection; 9.9 ms canonical JSON hashing is part of projection. |
| ↳ Embedded JSON text validation | **7.7 ms** | Validation of interned extension values; included in extension/replay preparation. |
| Embedded history entry JSON reads | **9.0 ms** | 593 parses before paint, of which 297 and **5.0 ms** are inside `cpi.ui.history`. UI history also does lookups, event construction, copying, and sometimes frame re-reads. |
| Runtime field restore | **0.13 ms** | Embedded runtime JSON parsing plus assignment to restored state. |
| UI presentation conversion | **0.03 ms** | `std.json.parseFromValueLeaky` on an existing tree, not JSON text parsing. |
| Settings JSON | Not exercised | The isolated home contained no settings file. An opt-in trace span records parsing when one exists. |

The replay phases **overlap**: 248.5 ms of reader/decode and 204.6 ms of parser work run in parallel with state preparation inside roughly 265 ms of recovery wall time. The 194 ms JSON span sum is real work, not 194 ms of removable startup latency. For this fixture, the reader/decompressor had the longest active pipeline stage. An optimization targeting resume wall time should compare decompression, parser, and history work together rather than infer a gain from a tokenizer microbenchmark. This is a profile of the current checkout, not an A/B test of the cursor migration.

### What the 248 ms reader/decode stage actually contains

The original **248.5 ms** measures active wall time inside `Reader.next`, not time blocked on storage or time spent solely in Zstandard. To split it, I ran the same journal and ReleaseSafe reader/decoder code in a standalone harness, using the same linked Zstandard build, advisory SMP-backed allocator, and 4 KiB read buffer. The nine warm-cache, unpinned runs measured a **242.3 ms median** (232.2–284.0 ms). The parser and state-preparation threads were absent and each output was freed before reading the next member, so these are attribution estimates rather than exact subtimings of the concurrent 248.5 ms stage.

| Reader operation | Median | Range |
|---|---:|---:|
| `ZSTD_decompressDCtx`: inflate, checksum, write the output | 149.73 ms | 144.08–174.68 |
| Allocate uncompressed output | 51.71 ms | 48.97–59.94 |
| Allocate/free compressed input | 26.79 ms | 24.69–31.91 |
| Read/copy compressed payload | 12.71 ms | 11.80–14.26 |
| Read/check journal member header | 0.24 ms | 0.21–0.33 |
| Zstandard frame header and compressed-size checks | 0.27 ms | 0.24–0.37 |
| Unattributed (including reader bookkeeping and measurement) | 2.24 ms | 2.16–2.47 |

All 4,105 members used the one-shot decoder, not the large-frame streaming fallback. A separate `strace -c` run counted 1,271 `preadv` calls; the buffered reader can serve several members per call. The payload-read number includes userspace copying, so it is not SSD latency. The decoder call also includes touching/writing the newly allocated output pages. Raw timings and the local harness are in `/tmp/cpi-resume-profile/reader/`.

## Follow-up: bounded replay workspaces

Pipelined recovery now shares five 1 MiB decoded workspaces across the producer, parser, queues, and replay consumer. A workspace is recycled only after the last transaction using its bytes is released. The Zstandard reader also reuses a 1 MiB compressed-input buffer and uses a 64 KiB file-read buffer. Oversized members fall back to ordinary allocations; the journal format and validation are unchanged.

Seven interleaved traced launches per build against the same journal (medians):

| Metric | Earlier build | Workspace build |
|---|---:|---:|
| Launch → first complete PTY frame | 559.3 ms | 502.1 ms |
| Recovery wall time | 262.9 ms | 218.9 ms |
| Active reader/decode time | 246.7 ms | 186.9 ms |
| Minor faults at first paint (whole process) | 89,677 | 46,904 |
| Major faults at first paint (whole process) | 0 | 0 |

The fixed decoded workspaces served 4,027 of 4,105 members and 116,572,062 of 189,751,500 decoded bytes. This comparison uses the earlier profiled binary rather than a same-checkout feature toggle; the elapsed-time deltas are build-to-build observations. The fault sample is read from `/proc/<pid>/stat` after observing the complete PTY frame. Local per-run samples are under `/tmp/cpi-resume-profile/pool-{before,after}-*/`.

### Grow and retain capacity

Each decoded workspace now starts at 1 MiB on first use and retains capacity between chunks. Growth never moves a slab with live slices: a second retained slab handles overflow, and the larger slab is used first on the next checkout. Slabs and the decoder's private compressed-input workspace grow geometrically up to 8 MiB each; larger allocations remain temporary. On this journal the growable workspaces covered **all 4,105 members and all 189,751,500 decoded bytes**, versus 4,027 members and 116,572,062 bytes in the fixed-pool build.

Seven interleaved runs per build, median (same fixture and protocol as above):

| Metric | Fixed pool | Growable pool |
|---|---:|---:|
| Launch → first complete PTY frame | 523.2 ms | 504.7 ms |
| Recovery wall time | 225.7 ms | 223.7 ms |
| Active reader/decode time | 188.0 ms | 174.9 ms |
| Minor faults by first paint (whole process) | 49,872 | 32,981 |

The clearest improvements were fewer faults and less reader work. Recovery wall time changed little because the stages overlap. These are build-to-build observations, not a same-build feature toggle. Local samples: `/tmp/cpi-resume-profile/grow-{fixed,grow}-*/`.

### Fixed-schema journal decoding

In-place journal decode uses `json_tree/fixed.zig` for the envelope, transaction metadata, and actor. Only `data` enters the general JSON reader, at the current position in the same tokenizer window. This change does not target Zstandard decompression or replace the dynamic payload tree.

Seven interleaved ReleaseSafe launches per build, same 6,827-frame journal; medians:

| Metric | Cursor envelope | Fixed envelope |
|---|---:|---:|
| JSON frame decode during recovery | 185.7 ms | 180.3 ms |
| Active transaction parsing | 194.0 ms | 188.4 ms |
| Active reader/decompression | 169.0 ms | 168.9 ms |
| Recovery wall time | 213.8 ms | 209.1 ms |
| Launch → first complete PTY frame | 486.0 ms | 471.1 ms |

The PTY times overlapped (475–492 ms versus 468–495 ms); this is a build-to-build comparison, not a same-binary toggle. A standalone ReleaseFast frame benchmark showed a larger benefit on small frames: 1.95 → 1.36 µs at 307 B and 2.36 → 1.75 µs at 4.4 KB. Local resume samples: `/tmp/cpi-resume-profile/frame-{cursor,fixed}-*/`.

### Defer subtrees that replay does not use

Cold resume retains raw spans for effect arguments, effect results, and display-only message content in the writer's standard field order. It still checks JSON grammar and action metadata. It builds and validates the deferred values only when a full frame or transaction callback needs them. Digests and duplicate-transaction comparison still use complete values. See [commit and replay rules](../packages/agent/docs/session-frames.md#commit-and-replay-rules).

On the same journal, the parser deferred 650 subtrees covering 117,682,671 bytes (62% of the JSONL input). The fixture had no display-only messages; these counters are for effect payloads. They measure deferral during initial parsing, not a guarantee that no later reader materialized a payload.

| Median of seven interleaved launches per build | Eager | Deferred |
|---|---:|---:|
| Active transaction parsing | 188.9 ms | 149.9 ms |
| Recovery wall time | 208.0 ms | 184.2 ms |
| Launch → first complete PTY frame | 475.2 ms | 448.5 ms |

Local run artifacts: `/tmp/cpi-resume-profile/payload-{eager,lazy}-*/`.

## Follow-up: typed journal reads, writes, and retry comparison

The same decoder now handles normal document reads and cold replay. An envelope with `data` before `op` captures just `data` and decodes it once the action is known. Typed actions and edits no longer need wrapper objects when writing or comparing journal transactions. Deferred spans remain limited to leaves not needed by cold replay.

Seven interleaved ReleaseSafe launches per build against the original 68 MiB compressed fixture, using the same 120×30 PTY and tracing protocol:

| Metric | Prior deferred build | Typed cleanup build |
|---|---:|---:|
| Active transaction parsing, median | 148.9 ms | 132.3 ms |
| Active reader/decompression, median | 159.3 ms | 158.0 ms |
| Recovery wall time, median | 176.3 ms | 176.1 ms |
| First complete PTY frame, median (range) | 468.9 ms (460.6–567.4) | 476.7 ms (459.5–518.2) |

Median parser-stage elapsed time fell about 11%. Recovery wall time was essentially unchanged, and this comparison does not show a first-paint speedup. Parser, decompression and state preparation overlap; the result is build-to-build, not an isolated toggle, and a complete PTY refresh is not compositor paint. The cleanup build still deferred 650 payloads totaling 117,682,671 bytes. Local samples: `.zig-cache/dom-tmp/final-resume/`.

## Large-session follow-up: paging and growable replay storage

A larger supplied journal exposed two scaling cliffs the original fixture did not hit: the extension replay pool abandoned its fast reducers when full, and historical projection validation repeatedly inflated transactions after the message cache filled. The UI also rebuilt the complete transcript on every key.

The changes keep replay storage growable, load 48 history records initially, and publish finished cards once to native scrollback in regular mode. Fullscreen lays out only the current page. Buffered printable keys are applied together before presenting. Journal recovery still validates the complete log and the saved model-input hashes; paging is only a display choice.

Measured on a disposable copy of the **563 MiB compressed / 1.50 GiB decoded** journal (19,221 transactions, 31,774 frames), at 120×30 with tracing, no provider traffic, and terminal image output disabled:

| Metric | Before | After |
|---|---:|---:|
| First complete PTY update | 21.83 s | 1.92 s |
| Journal recovery | 20.88 s | 1.51 s |
| Extension preparation | 9.91 s | 495 ms |
| Historical model projection and verification | 9.59 s | 341 ms |
| Transaction reloads during recovery | 88,237 | 668 |
| 14-character unsubmitted draft, median | 864 ms | 0.43 ms |

The new draft burst produced one terminal update, down from 14–15. Two explicit older-page requests took 50 and 27 ms in the after run. A separate tmux check confirmed that typing left committed scrollback unchanged and that two older pages were different while the draft stayed intact. These are local build-to-build samples, not compositor paint or a prediction for every journal. Raw observations are under `.zig-cache/large-resume-diag/`.

### Reuse the replay indexes for historical reads

Committed cuts and frame-existence checks now use the validated transaction ranges. Historical model and tool lookups use their change records, context cuts visit only document changes for the selected context, and historical extension reconstruction skips transactions without extension actions. Single-frame reads materialize only the requested frame's deferred payload. None of these paths skips a recorded model-input hash check.

Three warm-cache launches per build on the same large journal: historical reloads fell from **668 to 17** (median reload time **28.7 to 8.1 ms**). Median recovery moved from **1.441 to 1.426 s**; the first complete PTY update remained **1.80 s**. Sequential decompression was still the longest active stage at about **1.26 s**. The change removed reads but did not measurably improve first paint in this sample. Local traces: `.zig-cache/large-resume-diag/index-{base-valid,final}-*/`.

### What takes the space

The 563 MiB compressed snapshot expands to 1.50 GiB of JSONL. By compressed transaction size, the 653 transactions containing a `model.request` effect intent account for **447 MiB (79.5%)**. Extension-only transactions account for **88 MiB (15.7%)**; all remaining transactions account for **27 MiB (4.8%)**. The model request group includes other actions in those same transactions, not just the request bytes.

The durable intents store the rendered provider request bodies, repeating conversation context from one request to the next. In those bodies, the accumulated `input` arrays total about **943 MiB** before journal escaping: approximately 403 MiB of tool outputs, 390 MiB of reasoning items, and 134 MiB of tool calls. The journal's `document.message.append` records themselves total only about **10 MiB** uncompressed. Luau runtime state assignments account for another **384 MiB** uncompressed. These are byte counts, not token counts. Independent transaction frames cannot share compression history, so changing the window within a frame does not remove repetition between requests.

### Store the model request once

New model effects refer to the existing `control.model.request`. Their durable
arguments name the request and retain only field presence and values that the
pinned request does not represent. The full body is still sent to the provider.
For recovery or inspection, the worker reconstructs the body from the original
journal cut, renderer, and model/tool selection. Replay still checks the
projection hashes; old embedded bodies remain readable.

On a disposable copy of the 19,221-transaction snapshot, replacing the 653
embedded bodies with references reduced **563 MiB to 116 MiB (79%)**. The
references themselves were 147–162 bytes each. Three warm-cache, same-binary
launches per file gave median recovery **1.52 → 1.16 s** and first complete PTY
update **1.88 → 1.45 s**. This measured the storage change on a copy, not a
migration tool. Existing journals are not rewritten.

### Remaining journal size amplification

The 116 MiB copy with model-input references still contains repeated runtime
snapshots. When a run slot is cleared, its persisted fields are removed, so
starting the next run writes its source, capability definitions, and environment
again even when they match earlier runs. Counting only non-null values on this
snapshot, there are **2** distinct sources, **1** distinct capability snapshot,
and **6** distinct environments. Together the three fields occupy roughly
**363 MiB** of decoded journal text. Recompressing each affected transaction
with model-input references in place and substituting short IDs for repeated
values saved **71 MiB** on disk, leaving about **45 MiB**. This is a size
estimate, not an implemented format. A durable reference would need to resolve
to its historical value, not the current app source or capability registry.

Model-result receipts are another source of mixed useful data and bulk metadata.
`usage.attribution` alone takes about **59 MiB** before journal escaping.
Removing just that field in a compression-only comparison saved **7 MiB**;
removing it along with `input_transformations`, `prompt_cache_diagnostics`, and
returned `instructions` and `tools` saved **11 MiB**. This was not a replay test:
receipt readers can expose the raw reply, and some fields are provider-returned
rather than exact copies of the request. Keep the output and recovery receipt;
separate optional diagnostics only with an explicit retention and reader contract.

Minimal's application context assignments also rewrite whole top-level values.
`__capture.observations` takes about **21 MiB** decoded, and `session.config`
accounts for **13 MiB** inside `session` assignments (2,588 occurrences of four
values). Those are candidates for receipt references and pinned configuration,
respectively; compressed savings were not measured. Local aggregate data:
`.zig-cache/large-resume-diag/remaining-space-*.{txt,log}`.

The runtime snapshots, context deltas, and compact Minimal receipts described
above are now used for new writes. Applying their encodings transaction by
transaction for a **size estimate** took the 116 MiB sample to **26.5 MiB**.
The estimate includes 3,937 snapshot references to nine values, around 3,000
context deltas, and 646 compact results. It does not rewrite or retarget old
frame references and is not a candidate journal for replay. Existing records
are not rewritten.

### Zstandard parameter sweep

The current level-1 encoder already writes independent frames with windows no larger than **512 KiB** on this fixture. In **18,647 of 19,221** members the window equals the uncompressed member size. Recompressing the same transactions with a shorter window usually creates more blocks or eliminates useful matches; it does not make the file cheaper to decode.

Warm-cache results on the 563 MiB fixture, using the same vendored Zstandard 1.6.0. The standalone column is the median of five one-shot decode passes with checksum verification, excluding file reads. The reader and PTY columns use full Minimal launches and include buffering and pipeline effects. The level −1 launches ran as a separate three-run A/B, so their numbers are shown relative to their own level-1 control.

| Encoder settings | File size vs. level 1 | Standalone decode | Active reader/decode | First complete PTY update |
|---|---:|---:|---:|---:|
| Level 1 (current) | 563 MiB | 1.116 s | 1.250 s | 1.789 s |
| Level 1, 256 KiB window | +0.6% | 1.117 s | — | — |
| Level 1, 128 KiB window | +4.2% | 1.145 s | — | — |
| Level 1, 64 KiB window | +8.0% | 1.203 s | — | — |
| Level 1, 32 KiB window | +12.6% | 1.301 s | — | — |
| Level −1 | +25.1% | 0.802 s | 1.333 → 1.047 s | 1.991 → 2.013 s |
| Level 1, uncompressed literals | +24.8% | 0.751 s | 0.908 s | 1.789 s |
| Level 3, uncompressed literals | +14.1% | 0.891 s | 0.991 s | 1.797 s |

The repacked copies used for full launches decoded to the same JSONL bytes (verified by SHA-256) and replayed with the same member boundaries and checksums enabled. Faster presets lowered decoder work, but parsing and replay preparation kept first output near the same time. Increasing the file read buffer from 64 KiB to between 128 KiB and 1 MiB also showed no clear gain in a standalone reader test. Keep level 1 and the existing framing and validation. Writer tuning does not speed up existing frames without repacking. For this journal, work on parsing or replay preparation before trading more storage for a faster decoder. Local sweep and traces: `.zig-cache/large-resume-diag/zstd-presets.log` and `zstd-{ab,final}-*/` in that directory.

## Capture and extraction

Build with `anyzig 0.17.1 build --fork "$HOME/Kit.zig" build-minimal -Doptimize=ReleaseSafe`. Run against a disposable copy of a journal in a 120×30 PTY with `--interactive --session "$COPY" --workspace "$WORKSPACE" --session-dir "$SCRATCH" --no-config --no-env --no-skills --no-mcp --provider deepseek --model deepseek-chat --timings`. For profiling add `--trace-file "$SCRATCH/trace.json"`. Use `--no-session` in place of `--session` for the fresh case. No prompts or provider requests were sent. File copying was outside the timing interval; this was not a cold-filesystem-cache experiment.

Read `cpi_first_paint` on stderr for monotonic `main_ns` and `paint_ns` and compare against the PTY driver's launch time. In the Chrome trace, keep spans up to the end of `cpi.ui.first_draw`; `cpi.startup.total` may include time spent waiting for input and exiting. Group `cpi.json.*` by enclosing phase and use the `journal replay:`, `journal prepare:` and `journal extension strings:` stderr counters for active work within the pipeline. Do not add nested spans or overlapping threads as wall time. Local trace files and extracted per-run JSON are in `/tmp/cpi-resume-profile/safe-{fresh,resume,fresh-trace,resume-trace}/` on the measurement host; transcript content is not included in this report.
