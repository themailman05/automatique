# Task: Fix Home search results truncated on phones — keyboard-open overlay squeeze

## Bug report (Liam, screenshot from iPhone)

On the Sessions home screen, tap the search field and type a query. The results appear in a
short strip at the top (about the first row, visibly cut mid-row), and a large BLACK region
(the session list showing through beneath) covers the rest of the screen down to the keyboard.
Scope chips (All / Sessions / People / Sounds / Packs) render, sections render, but the results
list is squeezed into ~120px and most results are hidden.

## Where

`lib/screens/main_menu.dart` (~lines 1920–1933), inside the LayoutBuilder under
`KeyboardOverlapPadding`:

```dart
if (_searchFocused && _dest.isSessions)
  Positioned(
    top: 0,
    left: 0,
    right: 0,
    bottom: math.min(
      LooperPanelOverlap.bottomOf(context),
      math.max(0.0, c.maxHeight - 120),
    ),
    child: _buildSearchResults(),
  ),
```

The overlay content is `HomeSearchResults`
(`lib/components/home/home_search_results.dart`) — that widget itself is fine
(Column + Expanded + ListView); the bug is the host's `Positioned` geometry.

## Root-cause hypothesis (verify, then fix)

- `LooperPanelOverlap.bottomOf(context)`
  (`lib/components/performance/looper_split_layout.dart:306`) reports how much of the slot's
  bottom the record panel lies over — it can report a large value even when the record panel is
  not actually shown above the content on a phone.
- When the keyboard opens, `KeyboardOverlapPadding`
  (`lib/components/performance/looper_shell.dart:990`) shrinks the slot, so
  `c.maxHeight - 120` becomes small; `math.min(...)` then picks that small value and the
  overlay box collapses to roughly 120px tall.
- Net effect: results strip at top, black session list visible below — exactly the screenshot.

Reproduce/verify with a widget test that simulates: (a) a small available height (keyboard
insets) and/or (b) a nonzero `LooperPanelOverlap` ancestor, then pumps the search overlay and
measures its rect.

## Requirements

1. The search results overlay must use ALL available vertical space above the keyboard. The
   record-panel inset must apply ONLY when the panel is actually visible over the slot's bottom
   (side-by-side layout on wide windows, or the phone panel when shown) — not a blanket value.
2. The overlay must never be squeezed below a usable minimum: at least min(320, availableHeight)
   — if the space above the keyboard is smaller than that, the overlay may take the whole slot
   (results scroll; HomeSearchResults already scrolls internally via ListView).
3. Preserve desktop/wide behavior: when the record panel genuinely lies over the slot bottom,
   results must still end above it (the original C6 intent, commit c3121b16).
4. Keep `HomeSearchResults`' internal structure; prefer extracting the placement geometry into a
   small testable widget (e.g. `SearchResultsOverlay` in `lib/components/home/`) if that makes
   the fix clean — but do not restructure the home screen.
5. No search-API changes, no debounce/focus-timer changes, no visual redesign.

## Tests (widget tests, offline)

Add `test/components/home/home_search_truncation_test.dart`:
- Simulated keyboard-open (small slot height): search overlay height >= min(320, slot height)
  and at least one result row is visible and hittable (tester.getRect / hitTestable).
- Simulated record-panel overlap (wrap in a `LooperPanelOverlap` ancestor with a large bottom):
  overlay ends above the panel top when the panel is shown.
- Regression guard: with a normal full-height slot, overlay fills it (bottom inset ~0).
Reuse the harness conventions from `test/components/home/home_search_results_test.dart` and
`test/screens/home_search_density_test.dart` (pump helpers, bloc/API fakes). If pumping the
whole `MainMenu` is impractical, test the extracted overlay widget directly.

## Acceptance Criteria

- `~/development/flutter/bin/flutter analyze --no-pub lib/ test/` — 0 errors
- New truncation tests pass; existing home/search tests still pass
- `git diff` stays surgical: main_menu.dart placement block + new/extracted overlay widget + tests

## Do NOT

- No new dependencies; no redesign; no changes to search API calls, RecentSearches, or scope
  chip behavior; no weakening/skipping existing tests; no `// ignore` to silence analyze.
