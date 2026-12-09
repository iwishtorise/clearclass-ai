# Local Lesson AI

The lesson analysis provider is local-only and has no API key, network call, or
server dependency. The app keeps model assets outside its bundle in
`Application Support/ClearClass/Models` so a quantized GGUF model can be added or
removed independently of the app download.

The intended iPhone 13 Pro runtime is llama.cpp with Metal, using
`Qwen2.5-1.5B-Instruct-Q4_K_M.gguf` from the official Qwen repository. It is
Apache-2.0, about 1.07 GB on disk, and uses roughly 1.4–1.8 GB peak memory with
a 4,096-token context (weights plus KV cache and Metal buffers). This is the
best quality/RAM compromise for this device; Q3_K_M saves space but loses more
Portuguese quality.
The current provider includes a deterministic extractive Portuguese fallback for
devices where that optional model/runtime is not yet present. It never invents
content: summary, points, concepts, tasks and questions are selected only from
the saved transcript, and the result is validated before persistence.

Apple Foundation Models was not selected as the iPhone 13 Pro baseline: Apple
documents that it requires an Apple Intelligence-capable device. A future
The official llama.cpp Swift/iOS bridge is not part of the current project and
must be vendored or added as a pinned Swift package before the GGUF can execute.
The current build therefore deliberately does not download a 1.07 GB file that
cannot yet be loaded. The provider boundary and model directory are ready for
that bridge; until then the validated extractive fallback remains active.

Long transcripts should be chunked before the runtime call (roughly 1,000–1,500
words per chunk), followed by a short synthesis pass. Cancellation is propagated
through Swift concurrency and analysis always runs off the view update path.
