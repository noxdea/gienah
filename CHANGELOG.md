# Changelog

## Unreleased

- Keep the answer to `Gienah::Plugin.call` when it arrives while the plugin serves a request that calls the host too. The first call waited forever.
- Pass notifications from the host to `Testing::FakePlugin#on_notification`. They were answered as unknown requests.

## 0.1.2 - 2026-12-28

- Security: Pass plugins only the common environment variables, such as `PATH`, `HOME`, and `LANG`. They received all of the host's, including its access tokens. A plugin that needs another one declares it with the new `env:<name>` capability.
- Security: Grant `fs.write:out/**` and other relative patterns only the directory they name. They allowed a plugin to write its whole directory, including the manifest with its capabilities. Refuse a link in the plugin directory that leads out of it.
- Create the directory of an `fs.write` pattern, and ignore an `fs.read` path that does not exist. Either kept the plugin from starting.
- Start sandboxed plugins when the host runs under `bundle exec`, whose `RUBYOPT` made them read a `Gemfile` they may not.
- Enforce `memory_mb` on Linux and macOS, and accept `limits: {memory_mb: 512}` in `Host.new` for all plugins.
- Load the remaining plugins when `Host#discover` finds an unusable manifest and `Host#on_error` is set, and name the file in the error.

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
