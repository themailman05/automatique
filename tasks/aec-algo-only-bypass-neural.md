# Bypass neural/LiteRT in AEC — make algo-only mode the default

## Context
The AEC pipeline has 6 modes: bypass, algo, neural, hybrid, frozen, frozenNeural. The `hybrid` mode (default) depends on a TFLite neural model being loaded at runtime, but the model is never auto-loaded — it requires manual selection in a settings dropdown. Result: AEC is effectively broken out of the box because the neural post-filter stage is a no-op with no model loaded.

Additionally, the LiteRT/TFLite dependency is fragile on iOS (required `tflite_stubs.cpp`, conditional `USE_TFLITE` defines, prebuilt static archive). We need basic AEC to work without any neural/LiteRT dependency so the app is functional on all platforms.

## Requirements
- [ ] Add a build-time config flag (`--dart-define=AEC_NEURAL_ENABLED=false`) that compiles out the neural model loading path entirely when false
- [ ] When `AEC_NEURAL_ENABLED=false`: default AEC mode should be `algo` (adaptive NLMS only), hide neural-related UI (model dropdown, neural/hybrid/frozenNeural mode options in settings)
- [ ] When `AEC_NEURAL_ENABLED=true` (or unset): behavior unchanged from current (hybrid default, model dropdown visible)
- [ ] The `algo` mode must work end-to-end without any TFLite/LiteRT symbols at runtime — verify the code path through `processAudio` never touches `mNeuralFilter` when mode is `algo`
- [ ] Auto-calibration already runs in slave mode — do NOT change calibration logic. Verify it still works in `algo` mode (no regressions)
- [ ] Settings drawer should show current AEC mode and allow switching between available modes (bypass/algo/frozen when neural disabled; all modes when neural enabled)
- [ ] Log AEC status on startup: mode, whether neural model is loaded, calibration state, reference buffer status, slave mode active (yes/no)

## Files Likely Involved
- `lib/blocs/audio_engine/audio_engine_bloc.dart` — default mode selection, auto-calibration trigger
- `lib/blocs/audio_engine/audio_engine_event.dart` — mode selection events
- `lib/components/performance/settings_drawer.dart` — conditional UI for neural options
- `plugins/flutter_recorder/lib/src/enums.dart` — AecMode enum
- `plugins/flutter_recorder/lib/src/flutter_recorder.dart` — recorder init
- `plugins/flutter_recorder/src/filters/aec/adaptive_echo_cancellation.cpp` — verify algo path doesn't touch neural

## Acceptance Criteria
- `flutter build ios --release --no-codesign` succeeds with `--dart-define=AEC_NEURAL_ENABLED=false`
- `flutter build apk --release` succeeds with `--dart-define=AEC_NEURAL_ENABLED=false`
- `flutter analyze` passes with zero issues
- App launches with AEC in `algo` mode by default (when neural disabled)
- AEC reference buffer receives audio from SoLoud slave bridge (log confirms)
- Existing auto-calibration in slave mode still works (log shows `ACTIVE` not `NO COEFFS`)
- Settings drawer hides neural-specific options when neural is disabled
- No LiteRT/TFLite symbols are referenced at runtime when neural is disabled

## Anti-Patterns (DO NOT)
- Do NOT delete or skip existing tests
- Do NOT remove the neural AEC code — just gate it behind the config flag
- Do NOT change the native C++ AEC pipeline behavior — only the Dart-side defaults and UI
- Do NOT hardcode values to pass assertions
- Do NOT add `// ignore` comments to silence analyzer
- Do NOT break the neural path — when `AEC_NEURAL_ENABLED=true` everything should work as before

## References
- AEC modes: `plugins/flutter_recorder/lib/src/enums.dart` lines 237-270
- Default mode: `lib/blocs/audio_engine/audio_engine_bloc.dart` line 66 (`AecMode.hybrid`)
- Neural model loading: `lib/blocs/audio_engine/audio_engine_bloc.dart` lines 2346-2420
- Settings UI: `lib/components/performance/settings_drawer.dart` line 284
- Slave bridge: `plugins/flutter_soloud/src/soloud/src/backend/miniaudio/soloud_miniaudio.cpp` lines 382-470
- Calibration: `plugins/flutter_recorder/src/filters/aec/calibration.cpp`
- AEC process loop: `plugins/flutter_recorder/src/filters/aec/adaptive_echo_cancellation.cpp` lines 185-500
