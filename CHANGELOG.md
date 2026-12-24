# Changelog

## 0.1.1 - 2026-12-24

- Add `Host#on_stderr` to receive what plugins print.
- Enforce the `max_concurrent_requests` limit, and apply `max_message_bytes` to messages from the plugin.
- Report the exit status and last error message of a plugin that exits unexpectedly.
- Keep the host responsive when a plugin stops reading its input.
- Let sandboxed plugins read the Gienah library, so they start when it is installed outside Ruby's own directories.
- Collect crashed plugin processes and close their pipes.
- Retry a restart that times out, and let `Host#add` enable a disabled plugin again.
- Do not count a requested stop as a crash.
- Release requests that timed out.
- Answer requests whose result cannot be sent as JSON instead of ending the plugin or leaving it waiting.
- Keep plugins running when they print to standard output or a listener raises.
- Read manifests that start with a byte order mark, keep commas inside manifest strings, and find manifests below directories with glob characters in their names.
- Reject manifest entries that leave the plugin directory through backslashes.
- Use one timer thread per plugin instead of one per request.
- Correct the type signature of `transport_factory`, which kept the signatures from loading.

## 0.1.0 - 2026-09-19

- Initial release.
