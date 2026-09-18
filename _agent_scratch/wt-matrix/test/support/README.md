# test/support

Shared test doubles reused across suites (kept out of individual test files so
they don't drift).

- **[in_memory_key_store.dart](in_memory_key_store.dart)** — an in-memory
  `SecureKeyStore` so `KeyManager` / crypto tests run without the platform
  Keychain/Keystore plugin.
- **[fake_web_socket_channel.dart](fake_web_socket_channel.dart)** — an
  in-memory `WebSocketChannel` (`FakeWebSocketChannel`) plus a factory
  (`FakeWebSocketTransport`) so the long-lived realtime clients — Supabase
  telemetry, Supabase presence, Rust presence — can be driven frame by frame
  under `fakeAsync` without a network socket.
