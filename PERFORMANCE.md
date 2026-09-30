# Local performance results

Measured on 2026-09-27 with macOS 27.0 (26A428), Apple Silicon, Swift 6.4, and Coflat 2.1.1 at `a8096a0`. The integration executable uses debug Swift and production JavaScript, with WebKit inspection disabled. These are local observations, not cross-device guarantees.

| Measurement | Result |
| --- | ---: |
| Ad-hoc signed release app on disk | About 3.8 MB |
| Fresh-process launch, ~100 KB mathematical paper, median of 10 | 565 ms |
| Same launch, p95 | 570 ms |
| Open a 750,043-byte mathematical paper in the running test app | 687 ms |
| Synchronous editor dispatch near the beginning, p95 | 177 ms |
| Synchronous editor dispatch near the end, p95 | 168 ms |
| Native change application, dirty state, and status update, p95 | 1.86 ms |
| JavaScript bridge callback, p95 | Below the timer's 1 ms resolution |
| Native process RSS at ~100 KB document readiness | About 104 MiB |
| Native + newly started WebKit helpers, physical footprint at readiness | 834–864 MiB |
| Same processes, physical footprint after five seconds | 512–528 MiB |

The bundle-size, launch-time, and native change-processing results are encouraging. **Large-document editing latency and total memory are not yet at the intended lightweight-app targets.** Keeping the browser engine out of the bundle reduces disk size; it does not eliminate WebKit's runtime memory cost. Memory falls after startup but remains high at five seconds. The test does not establish long-term idle memory, peak memory, or memory per additional tab. Release Swift can reduce native overhead, but these measurements do not establish a release-memory improvement.

The editing test alternates insertion/deletion in the existing Coflat editing surface, with 20 warmups and 50 measured transactions per position. It checks that editor, CST, and native source agree afterward. Native and JavaScript timings cover different execution intervals and should not be added as an end-to-end measurement. The native measurement excludes message decoding. Dispatch timing excludes painting and runs transactions without frame pacing. Animation-frame measurements stalled in this display session, so no input-to-paint result is claimed. Larger structural edits can take substantially longer.

The host does not modify the CST, add a second parser, or defer publication of source changes to conceal editor cost. Further editor/parser optimization needs a separate investigation in Coflat and its authoritative CST implementation. The native persistence bridge already sends incremental changes, retains UTF-16 newline offsets, compares exact source bytes using contiguous buffers, and writes immutable save snapshots off the main thread.

## Host review follow-up (2026-09-30)

The host now uses revision-only save barriers rather than returning the full source on every flush. Recovery encoding runs off the main actor with one coalesced pending checkpoint. Sidebar enumeration and sorting run off the main actor, preserve unchanged nodes, and refresh only affected directories.

A subsequent full debug-native/production-JavaScript integration run passed, measuring 868 ms readiness for the 750,043-byte fixture, 166/155 ms dispatch p95 near the beginning/end, and 2.74 ms native change p95. These single-run observations are not evidence of an editor-latency improvement; the upstream editor/parser remains the dominant cost. Launch and memory figures above have not been remeasured. In particular, memory per tab and the effects of separate nonpersistent WebKit data stores still need profiling before changing process-sharing behavior.

## Reproduce

```sh
bun run build
bun run test:integration
python3 scripts/measure-launch.py
```

Run measurements without concurrent builds or tests. Launch is measured from process creation until the mounted editor acknowledges initialization; this is not a cold filesystem-cache or first-paint benchmark. Launch samples and memory data are saved to `build/test-results/launch.json`. RSS includes shared pages. Physical footprint comes from `proc_pid_rusage`; helper attribution uses WebKit processes started during each isolated launch, rather than summing all browser processes on the machine.

Correctness checks cover lossless file encoding, ordered revisions, real WebKit editing and resources, save failure/conflicts, recovery, and release of closed controllers. IME, VoiceOver, system clipboard, and native Save/Cancel sheets still need hands-on acceptance testing before distribution.
