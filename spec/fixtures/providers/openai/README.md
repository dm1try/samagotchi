# OpenAI-compatible provider fixtures

Recorded from llama.cpp b10819 (`/v1`, Ornith-1.5) by `script/record_provider_fixtures.rb`;
re-run it to refresh them. `*.sse` are streamed bodies byte for byte, `*.json` plain bodies
with the HTTP status in the sibling `*.status`.

Files named `*.hand-written.*` are not recorded (a local server can't produce them):
401/429/500 bodies in the usual OpenAI shape, a stream whose second `data:` line is
broken JSON, and llama.cpp's mid-stream `error:` event.

llama.cpp's mid-stream `error:` event stays hand-written: on 2026-09-23, b10819 could not be made to send one.
A streamed prompt longer than the window is refused before the stream starts (HTTP 400, the shape of
`error_400.json`, on both `/completion` and `/v1/chat/completions`). A prompt that fits but runs out of
room while generating (127,961 prompt tokens, `n_predict: 200`) ends normally, with
`"truncated":true,"stop_type":"limit"` in the last `data:` event, not an error. While the prompt is
processed, the server sends bare `:` keep-alive comment lines.

`openrouter_*` files come from OpenRouter (https://openrouter.ai/api/v1), not llama.cpp.
`openrouter_error_429.json` was recorded with curl on 2026-09-23 (`z-ai/glm-5.2:free`, which
answered with a `Retry-After: 5` header); only `user_id` is redacted.
`openrouter_error_404_no_tools.json` was recorded with curl on 2026-09-23: `z-ai/glm-5.2:free` with one
tool in the request, when none of the model's endpoints takes tools (nothing redacted).
`openrouter_stream_error_503.hand-written.sse` has the shape OpenRouter uses for an upstream
failure after it has answered 200: a `: OPENROUTER PROCESSING` comment, then a `data:` event
with empty `choices` and an `error` object. It was seen in a smoke run on 2026-09-23 but not
saved, and it couldn't be triggered on demand, so the error text is made up.

Vision (2026-09-23, hand-written, not recorded): `llamacpp_error_500_no_mmproj.hand-written.json` is
llama.cpp's answer to an image part when it runs without `--mmproj` (the message is from its source;
no local server without an mmproj was at hand). `openrouter_error_404_no_image.hand-written.json` has the
text OpenRouter users report for an image sent to a text-only model; it was not recorded, to keep test
images off a remote provider until the V12 smoke.

Splash (the owner's local server, 2026-11-29, read-only probes by the coordinator for the `served` model value):
`splash_not_served.json` (+ `.status`, 404) is `/v1/chat/completions`' answer for a model it doesn't serve now, as
the probe gave it, with the unloaded id filled in. `splash_models.hand-written.json` has the one id `/v1/models`
listed then; the body around it is hand-written (only the id was recorded). Splash's System 1 (`/v1/systemone`)
answers 422 `model <id> is not served by this endpoint` instead (spec/system_one/http_backend_spec.rb).

A too long prompt in other hosts' words (2026-12-22, hand-written, the messages as published, not recorded):
`gemini_error_400_too_long` is from a Google AI developer forum post
(https://discuss.ai.google.dev/t/gemma-3n-input-token-count-limit/116202), `copilot_error_400_too_long` from an editor's log
in https://github.com/zed-industries/zed/issues/44909, and `llamacpp_error_500_too_long`'s message from llama.cpp's
`tools/server/server-context.cpp` (the cells ran out while it decoded; its status and type are assumed).
