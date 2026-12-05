# AEC hardware benchmark pipeline — sequential device testing across all configurations

## Context
The app ships with test audio (`late call clip.wav`) and TFLite models (`aec_mask.tflite`, `aec_mask_fp16.tflite`, `dtln_aec_48k_final.tflite`, `aec_lstm_v1.tflite`) specifically for benchmarking AEC quality on real hardware. The existing `aec_test.dart` and `aec_sweep_test.dart` integration tests play audio through the speaker, record through the mic, and measure cancellation across VSS-NLMS parameter configurations.

Currently, integration tests run the same test on all devices in parallel (Android) or sequentially (iPad → iPhone). But the AEC benchmark needs to run the **full pipeline of all AEC mode configurations** on **each physical device**, sequentially — one device at a time to avoid audio interference between devices in the same room.

Connected devices:
- **Lenovo TB330FU** (Android, Chonk bare-metal via ADB, `HVA78E9L`)
- **iPad 10th gen** (iOS, Mac mini USB, `00008101-000D68611411A01E`)
- **iPhone 11 Pro** (iOS, Mac mini USB, `00008030-001E0D188802E`)

## Requirements
- [ ] Create a new CI workflow `aec-benchmark.yml` triggered on `pull_request` (branches: master, main), `push` (branches: master), and `workflow_dispatch` for manual runs
- [ ] The workflow runs devices **strictly sequentially** — one device finishes all configurations before the next starts (prevents acoustic cross-contamination between devices in the same room)
- [ ] For each device, run `aec_sweep_test.dart` which tests all VSS-NLMS parameter combinations (mu_max × alpha × leakage) across algorithmic AEC modes only: `bypass`, `algo`, `frozen` (neural modes disabled for now but the workflow should have a flag/variable to enable them later)
- [ ] Also run `aec_test.dart` (single full calibration + test sequence) on each device
- [ ] Collect results: CSV files from sweep test (`/tmp/aec_sweep_results.csv`), logs (`/tmp/aec_sweep_log.txt`), and native AEC debug logs
- [ ] Upload all results to DO Spaces at `s3://ci-artifacts-cloudloop/benchmarks/<run_number>/<device_name>/` (using `SPACES_ACCESS_KEY`, `SPACES_SECRET_KEY`, `SPACES_BUCKET` secrets) — upload happens in background/after tests, do NOT block the test loop on uploads
- [ ] Post a summary to Telegram when complete: best cancellation dB per device, best parameter config per device, pass/fail status
- [ ] Start test execution on a device as soon as its build is ready — do NOT wait for artifact uploads to finish. Build → test → upload results in parallel with next device build/test. Fast iteration cycle is critical
- [ ] The sweep test should test algorithmic modes only for now: `bypass`, `algo`, `frozen`. Add mode switching between sweep batches so each mode gets a full parameter sweep. Add a workflow input `enable_neural_modes` (boolean, default false) that when true also tests `neural`, `hybrid`, `frozenNeural`
- [ ] Build the app with `--dart-define=AEC_NEURAL_ENABLED=false` to exclude neural/LiteRT from the test binary (neural models stay in assets for future enablement but aren't loaded at runtime)
- [ ] Add `--dart-define=AEC_TEST=true` to all test invocations
- [ ] Per-test timeout of 600s (the sweep can take several minutes per device)
- [ ] Workflow-level timeout of 120 minutes (3 devices × ~30 min each)

## Files Likely Involved
- `.github/workflows/aec-benchmark.yml` — NEW workflow file
- `integration_test/aec_sweep_test.dart` — may need mode-switching additions
- `integration_test/aec_test.dart` — runs as-is per device

## Acceptance Criteria
- `aec-benchmark.yml` passes `actionlint`
- Manual trigger (`workflow_dispatch`) runs the full pipeline across all 3 devices sequentially
- Each device produces a CSV with results for all parameter × algorithmic mode combinations (bypass/algo/frozen)
- Results uploaded to DO Spaces under `benchmarks/<run_number>/<device>/`
- Telegram notification includes per-device summary table
- No test audio plays simultaneously on multiple devices
- `flutter analyze` passes with zero issues (if Dart files modified)

## Anti-Patterns (DO NOT)
- Do NOT run devices in parallel — sequential only (acoustic isolation)
- Do NOT delete or modify the test wav or model assets — they are required for benchmarking
- Do NOT skip existing tests or suppress warnings
- Do NOT hardcode device IDs in a way that breaks if devices change — use discovery (adb devices, flutter devices) with fallback to known IDs
- Do NOT merge this into `build-release.yml` or `integration-tests.yml` — keep as separate workflow
- Do NOT modify `build-release.yml` or `integration-tests.yml`

## References
- AEC sweep test: `integration_test/aec_sweep_test.dart` — runs parameter combinations, outputs CSV
- AEC test: `integration_test/aec_test.dart` — full calibration + single test sequence
- AEC modes enum: `plugins/flutter_recorder/lib/src/enums.dart` lines 237-270 (bypass=0, algo=1, neural=2, hybrid=3, frozen=4, frozenNeural=5)
- Existing integration test workflow: `.github/workflows/integration-tests.yml` — reference for device detection patterns
- DO Spaces upload pattern: see `integration-tests.yml` upload steps
- Telegram notification pattern: see `integration-tests.yml` notify steps
- Test audio asset: `assets/late call clip.wav` (19MB, used by AEC test playback)
- TFLite models: `assets/models/aec_mask.tflite`, `aec_mask_fp16.tflite`, `dtln_aec_48k_final.tflite`, `aec_lstm_v1.tflite`
- Trello card: https://trello.com/c/pjPfxdk8
