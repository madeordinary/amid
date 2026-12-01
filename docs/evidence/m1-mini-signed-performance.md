# Signed build and performance on the M1 Mac mini

Amid 0.1.0 build 1 from source `2fcd50e` ran on a 16 GB M1 Mac mini with macOS 27.2.1. Apple accepted the Developer ID signed, hardened-runtime build for notarization. Staple validation and Gatekeeper assessment passed on a fresh extraction of the final ZIP on the build Mac. Both benchmarks used the same executable with SHA-256 `c8753e07f6c5fd068ce19a75dd0a52a47e4f58f18cc0eb7a1a5d39f3690b53de`. The binary remains local. A clean-Mac first launch is still open. In an earlier local cold-launch check, sampling began after the exact bundle was reopened.

## Two completed 30-minute runs

The window was hidden with normal presentation. Each run loaded synthetic seven-day encrypted history, warmed up for 30 seconds, then sampled at a requested five-second interval. CPU is the app's CPU time as a percentage of one core during the measured interval. Peak RSS includes startup and history import.

| Run | Loaded aggregates | Elapsed | Accepted / unavailable | CPU | Peak RSS |
| --- | ---: | ---: | ---: | ---: | ---: |
| First run | 120,308 | 1,800.59 s | 345 / 0 | 1.1940% | 123.11 MiB |
| With minute checkpoints | 120,384 | 1,800.39 s | 343 / 0 | 1.7466% | 110.09 MiB |

Both runs exceeded the 0.50% CPU target and stayed under 150 MiB peak RSS. On the second run, the independent process observer measured 1.7443% CPU. Every minute exceeded 0.50%. CPU averaged 1.656% in the first half and 1.833% in the second. It was already over budget well before the 15-minute raw history ring filled. The observed process count ranged from 1,129 to 1,204 at minute checkpoints. The largest sampling gap was 5.67 seconds. Screen-lock interruptions invalidated three other attempts. These measurements cover this Mac mini and workload. Reference M1 Air (8 GB), matched baseline and wakeup acceptance remain open.

## Where the CPU time went

Claude and Gemini Neon reviewed the diagnostic plan. Both recommended using the same Mac, controlling run order and isolating profiler overhead. Two unprofiled three-minute launches measured 1.45% and 1.06% CPU. Two profiled launches measured 1.98% and 1.61%. On the profiled runs, sampling took 41–50 ms of sampler-thread CPU per call. In a separate release experiment, incremental collection averaged 26.20 ms per scan against 52.71 ms for full collection over 24 paired rounds. History ingestion averaged 2.88 ms on ordinary samples and 58.91 ms at minute boundaries in its isolated probe.

A trial that changed metadata lookup and refresh saved 0.92 ms on average over 48 paired scans. The apparent benefit reversed with run order. In four isolated runs the baseline averaged 30.09 ms and the trial 30.48 ms. The production sampler keeps its existing behavior. Reusing existing groups saved 1.96 ms per snapshot in a separate component probe with matching membership on eight snapshots and no configured exclusions. The full-app effect and behavior with privacy exclusions are unverified.

The next CPU experiment should time the expensive pieces of one release sampler scan on this mini, then compare one proposed change against the uninstrumented baseline with the same cadence, alternating order and separate process launches. Preserve process identity, coverage, exclusions and stop checks. Repeat the 30-minute measurement after a candidate shows a repeatable gain.

## Memory-pressure display

Source `2aa9129` explains the wait for the first public Dispatch pressure event in the menu and Overview. It displays “Awaiting macOS” during available monitoring and shows measured compressed memory and swap when available. An unavailable sample displays “Unavailable.” History and alerts continue to use the pressure level reported by macOS. Separate system checks during the signed run returned Warning 28 times and Normal three times. The preview still needs a visual check on the mini.

The release suite for the display change recorded 213 passes, 24 skips and zero failures. All six focused menu tests passed on the final source, and the local ad-hoc preview passed strict code-signature verification.
