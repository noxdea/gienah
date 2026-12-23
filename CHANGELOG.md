# Changelog

## Unreleased

- Report the exit status and last error message of a plugin that exits unexpectedly.
- Keep the host responsive when a plugin stops reading its input.
- Collect crashed plugin processes and close their pipes.
- Retry a restart that times out, and let `Host#add` enable a disabled plugin again.
- Do not count a requested stop as a crash.
- Release requests that timed out.
- Read manifests that start with a byte order mark, keep commas inside manifest strings, and find manifests below directories with glob characters in their names.
- Reject manifest entries that leave the plugin directory through backslashes.
- Use one timer thread per plugin instead of one per request.
- Correct the type signature of `transport_factory`, which kept the signatures from loading.

## 0.1.0 - 2026-09-19

- Initial release.
