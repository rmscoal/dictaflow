# Local Chat

## First release

Add a native Local Chat page to Omdo with a conversation list, model picker, transcript, and composer. Users can start, reopen, or delete a conversation, stream a reply, and stop or retry it. Chat runs locally and starts as a text-only feature. Dedicated dictation into the composer is deferred. The existing dictation hotkey continues to target external apps.

Offer the configured refinement model first when it is installed, verified, and supported for Chat. Allow a different model per conversation and show when sending a message requires a model load. Benchmark Qwen3.5 2B Q4 as the first download candidate. Reuse the existing model catalog, hardware checks, and checksum-verified downloads.

## Inference architecture

```mermaid
flowchart TD
    Dictation --> Coordinator[App resource coordinator]
    Chat[Local Chat] --> Coordinator
    Voice[Agent Voice] --> Coordinator
    Coordinator --> Whisper[Whisper speech recognition]
    Coordinator --> Text[Shared text worker]
    Coordinator --> Liquid[Liquid synthesis and optional speech recognition]
    Text --> Model[One verified GGUF and one inference slot]
```

- Extract startup, readiness, transport, cancellation, and shutdown from the [refinement service](../Services/Refinement/TranscriptRefinementService.swift) into one app-owned Swift actor. Use the bundled, pinned `llama-server`, with explicit executable injection for tests. Keep prompts, chunking, and output validation in the refinement service.
- Identify a loaded model by its verified artifact and launch configuration. Chat and Refinement reuse the same worker on a match. A different model loads only for an actual Chat or dictation/refinement operation, after the old generation has ended and the worker has exited. Settings changes and standalone prewarm cannot displace another feature’s loaded model. On Macs that permit overlapping model residency, a recording may prepare the refinement model after Chat has released its request, while the microphone is still running. Disabling Refinement cancels its own work while any active Chat continues.
- Give each operation exclusive ownership of the single slot across asynchronous calls. Refinement holds it through tokenization and the entire chunked rewrite. Chat's claim is preemptible. Put arbitration in Omdo so it works when Agent Voice is disabled. Keep [Agent Voice authorization, queue expiry, and playback rules](AgentVoice.md).
- Bind the text worker to an ephemeral loopback port. Use a per-launch bearer key passed through `LLAMA_API_KEY`, an ephemeral HTTP session with redirects disabled, and authenticated readiness checks tied to the owned worker. Keep prompts, output, and credentials out of logs. This loopback setup assumes trust between processes running as the same macOS user.

## Resource priority

| Situation | Behavior |
| --- | --- |
| Dictation starts during Chat | Reserve dictation before the first asynchronous step. Start the microphone without waiting for cleanup. Cancel Chat in the background, save its partial reply, and block new Chat work through the dictation pipeline. History refinement retry also takes priority and reports failures in History. |
| Refinement needs the slot | Cancel the Chat transport and fence late updates. Reuse the slot after known completion, or when Chat has emitted response content and an authenticated `/slots` reply confirms the sole slot is idle. Ambiguous submission or a drain timeout requires bounded worker termination and confirmed exit. Give contention clearance up to two seconds. Once the slot and required memory are available, use the normal model readiness deadline. If contention does not clear in time, use the unrefined transcript with the usual tone and vocabulary handling and preserve insertion focus. |
| Voice synthesis is queued during Chat | Wait for active Chat to release the resource. Reserve synthesis before claiming a queued job and reacquire it for each preview regeneration. Release the reservation when no job is available. |
| Chat is sent during admitted synthesis | Show a cancellable wait of up to two seconds. If synthesis is still busy, leave the unsent text in the composer and let the user retry. Hold off new synthesis admissions during the wait and wake deferred voice work when it ends. Chat can run during playback once Liquid has released its inference resources. |
| macOS reports memory pressure | Release idle models. On critical pressure, interrupt Chat, save its partial reply, and defer new nonessential loads. Keep dictation capture, ASR, and playback running. Active refinement and admitted synthesis keep their existing deadlines. If a new refinement load is unsafe after ASR, use the unrefined transcript. |

On low-memory Macs, start by sequencing text and ASR model residency. Allow a small idle text model alongside Whisper only after measuring headroom. Confirm text-worker exit before starting Liquid ASR or synthesis, and confirm Liquid exit before starting conflicting foreground inference. If the text worker cannot retire safely before ASR, keep the recording and use the existing retry path.

Bulk cleanup excludes active, loading, downloading, and currently selected models. Explicit deletion requires clearing or replacing selections that reference the model. Both paths reserve the artifact against new use and confirm any idle worker holding it has exited before removing the file. Closed conversations keep their transcripts and can offer redownload or model reselection.

## Context, persistence, and performance

- **Store the full transcript as text in SQLite.** Use a separate app-identity GRDB database with the app's local storage protections. Index messages by conversation ID and sequence so the interface can page older messages. Opening a conversation requires no model load. Save the user message and assistant attempt together, checkpoint partial replies, and mark unfinished attempts interrupted on recovery. Retry replaces the latest assistant attempt for the same user message after prompt validation. A message that does not fit stays available to edit without creating a history turn. Deletion fences late writes. Quit flushes pending state and reaps the owned worker.
- **Build a bounded prompt on Send or Retry.** Start with one 4,096-token context, Metal offload, thinking disabled, and context shifting disabled. Fetch recent finished user and assistant pairs in bounded batches. Include replies that reached their output limit so a follow-up can continue them. Count the prompt with the selected model's tokenizer and chat template, including system instructions and the current user message. Reserve room for the reply, then drop the oldest pairs until the most recent complete pairs fit. Show when earlier turns are outside the active context. If the instructions and current message alone exceed the prompt budget, ask the user to shorten the message. Keep embeddings, automatic summaries, and persistent token caches out of the first release.
- **Reuse prompt state while the model stays loaded.** One shared worker reuses one model load. On reload, macOS may reuse cached GGUF file pages even when the worker maps them at a different address. Prompt state, including attention KV and any recurrent state, is computed separately. Refinement can displace Chat's cached prefix. Unloading the model discards the live prompt state, so the next request processes its selected history again. Keep prompt state off disk. Start with a 256 MiB host cache cap and a five-minute idle sleep followed by process exit after another minute. Benchmark the bounded cache against a disabled cache on the pinned build and compare the idle policy with full shutdown. Benchmark disabling spin-polling before adopting it. Keep one slot until measurements justify another.

OpenWhispr is a reference for [storing conversation text in SQLite](https://github.com/OpenWhispr/openwhispr/blob/7d79a411e5803a37da2b9c05162cbdeba182dc63/src/helpers/database.js#L1695-L1706), [sharing one text worker with busy-aware model switching](https://github.com/OpenWhispr/openwhispr/blob/7d79a411e5803a37da2b9c05162cbdeba182dc63/src/helpers/llamaServer.js#L304-L404), and [sizing context in steps from a memory budget](https://github.com/OpenWhispr/openwhispr/blob/7d79a411e5803a37da2b9c05162cbdeba182dc63/src/helpers/llamaContextPolicy.js#L95-L227). Omdo starts with a fixed context and gives dictation priority. Consider larger context profiles after measuring memory headroom and how often the initial window drops needed history.

## Implementation and release gates

1. **Extract the runtime and verify refinement parity.** Cover startup, wake, model identity, authenticated loopback, deletion races, process ownership, and bounded shutdown.
2. **Connect resource arbitration and the Chat interface.** Test cancellation before server acceptance, during long prompt processing, and during token generation with both controlled fixtures and the pinned server. Verify that stale output cannot update interrupted or deleted sessions and that Agent Voice still follows its existing playback and interruption rules.
3. **Benchmark the installed app on 8 GB and 16 GB Apple Silicon Macs.** Compare cold and warm time to first token, decode rate, peak physical footprint, system memory pressure and swap, idle CPU, dictation stop-to-insert latency, and refinement skip rate. Cover matching and different text models, Whisper and Liquid ASR, and Agent Voice synthesis. Set numeric latency tolerances before tuning. Require no ownership or priority violations, no added swap in controlled runs, and no material uncontended dictation regression.
   - Use the same long-chat fixture to compare resuming with its prompt prefix resident, resuming after Refinement used the same model, and resuming after a different-model swap. Record SQLite fetch, template and tokenization work, worker readiness, prompt processing and cache hits where available, and end-to-end time to first token.

Gemini 4 Neon and Muse Wonder 1.0 approved this design in round 4. The timing bounds are initial targets. Hardware performance remains to be verified during implementation.
