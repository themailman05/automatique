# Remove the resample banner; put "Done" in the header (static layout while selecting)

## Context
When the resampler enters selection mode (tapping the RESAMPLE button), the UI shifts in three jarring ways:

1. The phone header **shrinks** from 78 px to 48 px — it drops the Invite pill, the ⋯ menu button, and the 30 px stats/meta row, showing only the back button and the title.
2. A yellow **`ResampleBanner`** appears in the banner slot (below the header), adding its own height and pushing the loop grid and the record panel down.
3. Because the header and the banner both change height, the grid content and the dock controls move when entering/leaving selection mode.

The goal: make the layout **static** — entering/leaving selection mode must not move the header, the loop grid, or the record panel. Remove the banner entirely; put "Done" and "Cancel" controls in the header in place of the Invite and menu buttons while selecting.

The banner's Done/Cancel actions already map onto `ResamplerCubit.confirm()` / `cancel()`. The resampler's state machine (confirm/cancel/armed/selecting) must NOT change — only the presentation.

## Requirements
- [ ] Delete `lib/components/performance/resample_banner.dart` entirely.
- [ ] Remove the banner's instantiation in `lib/components/performance/looper_shell.dart` (the `if (widget.showSession) const ResampleBanner()` in the banner-slot `Column`); the slot should then contain only the status bar. If the `Column` now has a single child, collapse it to that child.
- [ ] The banner slot's measured height (`bannerH` in `looper_split_layout.dart`) must equal the header height in **both** selecting and non-selecting modes, so the grid/panel do not move. Do NOT change the grid/panel sizing logic — just make the slot height stable.
- [ ] Phone header (`status_bar.dart`, `_phone`): render the **same** structure in selecting and non-selecting modes — the 48 px nav row (back + title) **plus** the 30 px meta row (stats + `SessionTransportStatus`). The header height must be identical (78 px) in both modes.
- [ ] While `isSelecting`, replace the Invite pill and the ⋯ menu button with **Done** and **Cancel** buttons. Tapping Done calls `ResamplerCubit.confirm()`; tapping Cancel calls `ResamplerCubit.cancel()`.
- [ ] Done is the primary action (filled accent, like the banner's Done); Cancel is secondary (text/outline). Both must fit within the 48 px nav row (e.g. 34 px tall pills, like the existing Invite pill) so the header height does not change.
- [ ] No layout shift: the header, loop grid, and record panel occupy the same positions in selecting and non-selecting modes (no vertical or horizontal movement when entering/leaving selection mode).
- [ ] Update or delete the tests that assert on the banner: `test/components/resample_banner_test.dart` (delete or convert), and the banner references in `test/behaviours/session_behaviours_test.dart` (~745, ~796, ~798), `test/components/resample_record_dial_test.dart` (~111), and `test/components/dock_a_test.dart` (~508).
- [ ] Update the parity goldens `test/parity/goldens/Resample.png` and `test/parity/goldens/MacResample.png` to reflect the banner-less layout (via `flutter test --tags golden --update-goldens test/parity`).
- [ ] Update `docs/RESAMPLER.md` item 2 (selection mode) and item 4 (Done/Cancel) to reflect the new interaction: the banner is gone; "Done" is a header button; describe how selection is confirmed and cancelled.

## Files Likely Involved
- `lib/components/performance/resample_banner.dart` — delete
- `lib/components/performance/looper_shell.dart` — remove banner instantiation (~line 629)
- `lib/components/performance/status_bar.dart` — phone header: Done button while selecting, static height
- `lib/components/performance/looper_split_layout.dart` — verify banner-slot sizing stays stable (likely no change)
- `lib/blocs/resampler/resampler_cubit.dart` — confirm()/cancel() already exist (no change expected)
- `test/components/resample_banner_test.dart` — delete or convert
- `test/behaviours/session_behaviours_test.dart` — update banner assertions
- `test/components/resample_record_dial_test.dart` — update banner usage
- `test/components/dock_a_test.dart` — update banner assertion
- `test/parity/goldens/Resample.png`, `test/parity/goldens/MacResample.png` — regenerate
- `docs/RESAMPLER.md` — items 2 and 4

## Acceptance Criteria
- `flutter analyze` passes with zero issues
- `flutter build ios --no-codesign` succeeds
- Full `flutter test` passes with no regressions (banner tests removed/updated, no failures)
- `flutter test --tags golden test/parity` passes (goldens updated to the banner-less layout)
- Manually: entering and leaving selection mode does not move the header, grid, or panel (no visible shift)

## Anti-Patterns (DO NOT)
- Do NOT delete or skip existing tests (update them to match the new behavior; the resampler feature itself remains)
- Do NOT suppress warnings/errors or add `// ignore` comments to silence the analyzer
- Do NOT hardcode values to pass assertions
- Do NOT change the resampler's state machine (confirm/cancel/armed/selecting) — presentation only
- Do NOT make the header height differ between selecting and non-selecting modes
- Do NOT remove every way to cancel selection mode (keep the header Cancel and the Esc path in `resample_button.dart`)
- Do NOT redesign the take card or the dock — their `isSelecting`-driven changes are out of scope for this task

## References
- Screenshots: with/without resample mode (header shrinks, banner appears, take card compacts, dock repositions)
- Banner slot: `looper_shell.dart` ~line 629 (`if (widget.showSession) const ResampleBanner()`); the status bar is the slot's first child
- Phone header: `status_bar.dart` `_phone` (the `rs.isSelecting ? SizedBox(height: kSessionHeaderNavHeight, ...) : _phoneFull(...)` branch)
- Confirm/cancel: `resampler_cubit.dart` `confirm()` (~886), `cancel()` (~908); `onButtonTap()` while selecting → `confirm()` (~813)
- Esc-to-cancel: `resample_button.dart` ~555-556
- Docs: `docs/RESAMPLER.md` items 2 and 4
- Golden update: `nice flutter test --tags golden --update-goldens test/parity`

### Decision (resolved)
The banner's **Cancel** button is being removed; it is replaced by a **Cancel** button in the header, next to Done (option a). The keyboard Esc path (`resample_button.dart`) remains as well.
