# Python `python3 -` argv audit

This audit covers every `python3 -` or `python3 -c` invocation under `bin/`.
The boundary is simple: message text, receipts, status documents, and other
unbounded output travel through stdin or a file. Short identifiers, flags, and
path-only arguments remain argv values.

| Script and function | Values passed to Python | Result |
| --- | --- | --- |
| `fm-ask.sh`: `who_fields` | JSON on stdin | Safe. |
| `fm-ask.sh`: `json_status_from_meta` | Metadata path, state flags, and reply-file path | Safe. Reply text is read from the file. |
| `fm-ask.sh`: leader receipt status | Receipts on stdin; note and request IDs in argv | Safe. |
| `fm-ask.sh`: `--wait` outcome, state, and reply extraction | Status JSON on stdin | Safe. |
| `fm-ask.sh`: `who_presence` | JSON on stdin | Safe. |
| `fm-ask.sh`: `refuse_closed_leader` | Who JSON on stdin; request ID, role, home, task ID, and mode flag in argv | Safe. |
| `fm-ask.sh`: target note and copy ID extraction | JSON on stdin | Safe. |
| `fm-doc-audience-check.sh` | Root and inventory option paths from its bounded CLI | Safe. Path-only arguments stay in argv. |
| `fm-ensure-agents-md.sh` | Two filesystem paths | Safe. |
| `fm-inbox.sh`: note and reply JSON emitters | IDs, booleans, outcomes, and paths | Safe. These fields are validated or path-only. |
| `fm-inbox.sh`: `receipts` | Inbox paths, flags, cursor, and timestamp | Safe. Receipt bodies are read from files and emitted on stdout. |
| `fm-inbox.sh`: readiness and WAV helpers | State/path values and WAV paths | Safe. Audio and message data stay in files. |
| `fm-inbox.sh`: `cmd_ask` | Question text in `Q` environment; temporary message-file path in argv | Safe. The question is not a Python argv value. |
| `fm-kimi-turnend-hook.sh` | Action and a home path | Safe. |
| `fm-live-lab.sh` | Brief path | Safe. |
| `fm-nm-run-lib.sh`: `fm_nm_select_run` | Previously passed the full AXI overview and all visible run IDs in argv | Fixed. A NUL-delimited temporary payload file carries both unbounded values; argv now carries only branch, payload path, and database path. |
| `fm-pipeline-spend.sh` | Previously passed the no-mistakes failure reason in argv | Fixed. The reason is staged in a temporary file; argv carries only its path. |
| `fm-remote-entrypoint.sh` | Source path | Safe. |
| `fm-send.sh` | Record path and short ring verdict | Safe. |
| `fm-session.sh`: `render_pending` | Session mode, inbox path, validated session name, and event name | Safe. Session names are limited to 64 path-safe characters. |
| `fm-session.sh`: `list --json` | Tabular rows on stdin | Safe. |
| `fm-test-isolation-proof.sh` | Timing scalar/path values | Safe. |
| `fm-test-run.sh`: clock, aggregate, and JSON artifact helpers | No data, or output/input paths and bounded numeric fields | Safe. Test selection values are path-only. |
| `fm-who.sh`: session and readiness emitters | Validated identity/path scalars; readiness and agent payloads use temporary files or stdin | Safe. |

The large-input regressions are in `tests/fm-who-ask.test.sh` for an 8 KiB
reply returned through `fm-ask status`, and in
`tests/fm-pipeline-spend.test.sh` for an 8 KiB unavailable-reason record.
