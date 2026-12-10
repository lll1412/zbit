# zbit Versioned Golden Traces & Compaction Probe Eval

- `v1/`: Versioned Basalt OpenAI-compatible SSE traces & WAL recovery fixtures:
  - `basalt_multiturn_tool_turn1.sse` & `basalt_multiturn_tool_turn2.sse`: Multi-turn fragmented tool call + `reasoning_content` + trailing usage/`timings.cache_n`.
  - `basalt_reasoning_keep_strip.sse`: Mixed `delta.reasoning`, `delta.reasoning_content`, and `delta.content: null`.
  - `basalt_length_truncation.sse`: Out-of-order closed slot 1 with incomplete slot 0 terminated by `finish_reason: "length"`.
  - `basalt_crlf_multiline.sse`: CRLF (`\r\n`) framing, keepalive comments, and multiline `data:` fields.
  - `torn_tail.wal` & `mid_corrupt.wal`: Real CRC32 WAL files testing torn-tail truncation recovery vs fail-closed mid-log corruption halt.
- `compaction_probes/`: Deterministic 1 / 3 / 5-round consecutive compaction probe suite (`round1..5_compaction_response.txt`, `probe_assertions.json`) validating all 5 memory-fidelity probes plus negative controls (`neg_length_truncation.sse`, `neg_tool_call_in_compaction.sse`, `neg_missing_section.txt`).
