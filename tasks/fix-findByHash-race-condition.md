# Fix race condition crash in Player::findByHash (EXC_BAD_ACCESS)

## Context
`Player::findByHash` iterates the `sounds` vector (`std::vector<std::unique_ptr<ActiveSound>>`) without any synchronization. The audio thread calls `findByHash` to look up active sounds while the main/UI thread can `push_back`, `erase`, or `clear` the same vector concurrently. This causes `EXC_BAD_ACCESS` — the iterator dereferences a moved/freed `unique_ptr` mid-iteration.

The crash was observed on iPad at line 1042 of `player.cpp`:
```
{ return f->soundHash == soundHash; }
```
where `f` is a dangling reference because another thread erased or reallocated `sounds`.

There is already a `std::mutex remove_handle_mutex` in `Player` but it only guards handle removal — `sounds` vector mutations and reads are completely unprotected.

## Requirements
- [ ] All access to `sounds` (read AND write) must be synchronized — add a mutex that guards every `sounds.push_back`, `sounds.erase`, `sounds.clear`, `sounds.size()`, `sounds.empty()`, `sounds.begin()/end()` iteration, and `sounds[i]` indexed access
- [ ] `findByHash` must hold the lock for its entire iteration (not per-element)
- [ ] `findByHandle` (the while loop ~line 1020) must also hold the lock
- [ ] Do NOT hold the mutex while calling SoLoud engine functions (e.g. `soloud.play()`, `soloud.stop()`) — these may callback into Player and deadlock
- [ ] No performance regression: use `std::lock_guard` or `std::unique_lock`, not `std::recursive_mutex` (no re-entrant locking as a crutch)
- [ ] The `disposeAll` / `removeSound` paths must also acquire the lock before modifying `sounds`
- [ ] Verify no other shared mutable state has the same problem (audit `handles` vector inside `ActiveSound` too)

## Files Likely Involved
- `plugins/flutter_soloud/src/player.h` — add mutex member
- `plugins/flutter_soloud/src/player.cpp` — add lock_guard to all sounds access sites (~30 call sites)
- `plugins/flutter_soloud/src/bindings.cpp` — callers of findByHash; ensure they don't hold returned pointer across unlocked regions

## Acceptance Criteria
- `flutter analyze` passes with zero issues
- `flutter build ios --release --no-codesign` succeeds
- `flutter build apk --release` succeeds
- No deadlocks under normal usage (play/stop/load/dispose rapid cycling)
- The `EXC_BAD_ACCESS` in `findByHash` is no longer possible by construction (mutex held)

## Anti-Patterns (DO NOT)
- Do NOT delete or skip existing tests
- Do NOT use `std::recursive_mutex` to paper over lock ordering issues
- Do NOT hold the sounds mutex while calling into SoLoud engine (deadlock risk)
- Do NOT change the `ActiveSound` or `Player` public API
- Do NOT add `// ignore` comments to silence analyzer
- Do NOT just add null checks without fixing the race — null check is a bandaid, the vector can reallocate mid-iteration

## References
- Crash log: `Player::findByHash` line 1042, `EXC_BAD_ACCESS` / SIGKILL
- Existing mutex: `remove_handle_mutex` (player.h:656) — only guards handle removal
- ~30 call sites of `findByHash` in player.cpp + bindings.cpp
- `sounds` mutations: push_back (~lines 317,366,411,452,552,816,827), erase (~775), clear (~186)
- Trello card: https://trello.com/c/5Jn9nIAH
