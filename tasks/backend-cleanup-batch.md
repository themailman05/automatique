# Backend Cleanup: Remove Dead Dependencies + Fix Bugs

## Context
CloudLoop Flask backend (`app/`) has accumulated dead code and bugs. This is a cleanup pass.

## Tasks (do ALL of these in a single pass)

### 1. Remove Airtable dependency
- Remove all `airtable` imports and usage from `app/uploader/uploader.py` and `app/downloader/downloader.py`
- Remove `AIRTABLE_ENABLED`, `AIRTABLE_ID`, `AIRTABLE_KEY` from config files (`app/config/`)
- Remove `airtable-python-wrapper` from `requirements.txt`
- The loopstore (Redis) is the source of truth, Airtable was legacy tracking

### 2. Remove Skynet references
- Remove `PORTAL_LIST` with skynet/skyportal/siasky URLs from `app/downloader/downloader.py`
- Simplify `download_with_retry` to just use S3 directly (no portal fallback loop)
- Remove `deploy_skynet.js` and `vue-skynet_config.json` from `cloudloop-browser/` (if present in this repo)
- Remove `SkyIDPublisher.vue` references if in this repo

### 3. Fix broken /feed endpoint
- `app/api/api.py` around line 500 — the `/feed` endpoint has bugs:
  - `feed_sessions` is a `dict` (`{}`) but compared with `<` to `int` (`take`) — TypeError
  - `feed_sessions.add()` — dict has no `.add()` method
  - No return on success path
  - Potential infinite loop
- Either fix it properly or remove it entirely (it's probably unused)

### 4. Replace print() with logging
- Replace all `print()` calls in `app/api/api.py`, `app/sessionstore.py`, `app/userstore.py`, `app/downloader/downloader.py` with appropriate `_log.debug/info/warning/error()` calls
- Do NOT change `app/uploader/uploader.py` — it was already refactored with proper logging

### 5. Deduplicate S3 client
- Create `app/services/__init__.py` (empty) and `app/services/storage.py` with a shared S3 client class
- Both `app/uploader/uploader.py` and `app/downloader/downloader.py` should import from it
- The S3 config (access key, secret, endpoint, bucket) should be passed in once

### 6. Fix bare except blocks
- Replace bare `except:` (no exception type) with specific exception types throughout `app/`
- At minimum use `except Exception as e:` — never swallow silently

## Anti-Patterns
- Do NOT delete test files (test_*.py)
- Do NOT change the API contract (request/response formats)
- Do NOT modify requirements.txt beyond removing airtable-python-wrapper
- Do NOT touch `app/uploader/uploader.py` logging (already clean)
- Do NOT add new dependencies

## Acceptance
- All Python files compile: `find app/ -name "*.py" -exec python3 -c "import py_compile; py_compile.compile('{}', doraise=True)" \;`
- No references to `airtable` remain (except possibly in docker-compose or test files)
- No references to `skynet`, `skyportal`, `siasky` remain
- No bare `except:` blocks remain
- Zero `print()` calls in `app/api/api.py`, `app/sessionstore.py`, `app/userstore.py` (logging only)
