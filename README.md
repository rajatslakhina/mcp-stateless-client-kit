# MCPStatelessClient

**A native Swift client for the MCP `2026-07-28` stateless specification — the revision that deleted the handshake.**

On 28 July 2026 the Model Context Protocol [stopped being a stateful, bidirectional protocol](https://blog.modelcontextprotocol.io/posts/2026-07-28/). `initialize`/`initialized` are gone. `Mcp-Session-Id` is gone. Every request is now self-describing plain HTTP, so any request can land on any instance behind a round-robin load balancer.

The Tier 1 SDKs (TypeScript, Python, Go, C#) shipped support the same day. Rust is in beta. **Swift is not on either list** — the official `modelcontextprotocol/swift-sdk` is still pinned to `2025-11-25`, a revision that speaks a lifecycle this one deleted.

So this is not a wrapper. It is the protocol layer itself, written against the new spec.

> Demo app: **(added after the companion repo is pushed — see below)**

---

## Why this matters

"Stateless" reads like a simplification. It is not. It is a transfer of responsibility: every guarantee the session used to provide now has to be re-established by the client, per request, or it simply does not exist.

| The session used to provide | Under the stateless core |
|---|---|
| Identity, negotiated once at `initialize` | Re-sent in `_meta` on **every** request |
| A connection whose death meant "client is gone" | Nothing. An abandoned task runs until it ages out unless the client explicitly cancels it |
| Ordered delivery on one stream | Two polls can be answered by two instances **out of order** |
| Server-initiated prompts over a held-open stream | Inverted into MRTR — the client re-issues its own call with answers attached |
| A body-parsing gateway | Header-based routing, where the header and the body can now disagree |

Each row is a bug class. This library is the argument that they belong in one reviewed layer rather than scattered across every feature that calls a tool.

---

## The five decisions worth defending

### 1 · The routing header is a security boundary, not metadata

The spec requires `Mcp-Method` and `Mcp-Name` so that "your gateway, rate limiter, or WAF can route and authorize on those headers instead of parsing JSON bodies."

Read that as a threat model. If the gateway authorizes on the header and the server executes the body, a request carrying `Mcp-Name: search` alongside `"name": "delete_everything"` walks an unauthorized call straight through the policy layer. The gateway is not being careless — it is doing exactly what the spec invites, and the mismatch is invisible to it by construction.

The client is the only component that holds both at once. So `MCPRoutingHeaders` **derives** the headers from the body and then **re-validates** the agreement at the transport boundary. A desync cannot be constructed.

```swift
var headers = MCPRoutingHeaders.headers(for: call, protocolVersion: .v2026_07_28)
headers[MCPRoutingHeaders.name] = "search"          // body says delete_everything
try MCPRoutingHeaders.validate(headers: headers, against: call)
// throws .routingHeaderDisagreesWithBody(header: "Mcp-Name", ...)
```

*Rejected alternative:* trust the call site to pass matching values. That works until one decorator rewrites one of them, and the failure is silent and security-relevant.

### 2 · MRTR is a liveness problem wearing a retry loop

A held-open stream had a connection whose death ended the exchange. A retry loop has nothing that ends it. `MRTRResolver` is built around four invariants instead of a `while true`:

1. **Bounded rounds** — a hard ceiling, surfaced as its own error.
2. **Server progress** — a round that asks only for already-answered keys is a livelock, caught on the *first* repeat rather than after the whole budget.
3. **Responder progress** — "the user dismissed the prompt" must terminate, not spin.
4. **Monotone accumulation** — answers accumulate and are never dropped.

Invariant 4 is the one that bites. The natural implementation sends only the newest round's answers. Under the old protocol the session remembered the rest; under this one nothing does, so the server keeps re-asking and the exchange **can never terminate at all**. The test asserts on the actual request payloads, round by round, not on the final outcome.

### 3 · Out-of-order polls are the expected case, not an edge case

`MCPTaskLifecycle` is a value type: a total transition table plus a monotonic high-water sequence. Observations below the high-water mark are discarded; terminal states absorb everything after them; a newer-but-illegal transition is refused *and still advances the high-water mark*, so the client cannot get stuck re-rejecting the same snapshot forever.

This is not defensive programming. Consecutive polls are answered by different instances — reordering is what round-robin load balancing *does*. Without a sequence to order them, a completed task visibly reverts to `working`.

### 4 · Cancellation has to escape its own cancellation

When the surrounding structured task is cancelled, the server has no idea: there is no connection whose teardown it can observe. The client owes it a `tasks/cancel` — but that call is itself `async`, inside a task that is already cancelled, so the obvious implementation is cancelled before it can send.

`MCPTaskDriver` emits it from a `Task.detached`, which does not inherit cancellation, and reports the result as a `CancelEmitOutcome` rather than swallowing it. *"We told the server"* and *"we hoped we told the server"* are different operational facts, and only one of them belongs in a log.

### 5 · Server hints are remote spin controls

`pollIntervalMs` arrives from the other side of a network boundary. A hint of `0` is a busy loop against the server and the battery; `86_400_000` silently parks the task for a day. Neither is a hostile-server hypothetical — both are ordinary bugs. The hint is honoured but **clamped** into `[base, maximum]`, and backoff is **full jitter** rather than a fixed multiple, because the failure being guarded is correlated: when a server sheds load, every client retrying on the same curve re-creates the spike.

---

## Also implemented

- **Extension negotiation** (`ExtensionNegotiator`) — reverse-DNS identifiers with strict parsing, independent versioning, highest-exact-match selection with **no implicit cross-major compatibility**, `.strict`/`.lenient` policy, and a deterministic report that records what was **declined and why**. Silent absence is the most expensive failure mode in capability negotiation.
- **Cacheable list results** (`ListResultCache`) — `ttlMs`/`cacheScope` with half-open expiry tested at the exact boundary, and `principal`-scoped entries partitioned by a non-reversible FNV-1a fingerprint so a cached tool catalog cannot be served to a different caller. Missing or unparseable hints default *down* to not-cacheable: over-caching a principal-scoped catalog is a cross-tenant disclosure.
- **Authorization hardening** — RFC 9207 `iss` validation before code redemption, SEP-2352 issuer-bound credentials that the transport refuses to send elsewhere, and a `SingleFlightTokenRefresher` where twenty concurrent 401s produce exactly one refresh. The naive `isRefreshing` flag does not work: actors are re-entrant, so every `await` lets another caller observe pre-refresh state. The in-flight work is stored as a `Task` and awaited by everyone — the only formulation that survives re-entrancy — plus a generation guard so a 401 from an already-replaced token does not just move the herd one step later.
- **Depth-limited JSON decoding** — a dynamic `JSONValue` is unavoidable for `_meta` and tool arguments, and the natural recursive `Decodable` conformance overflows the stack on a body of ten thousand `[` characters, before any validation runs.
- **`SimulatedMCPServer`** — a deterministic in-process server that enforces the stateless contract *from the other side*: it rejects any request that is not independently serviceable, and rotates instance identity per request. "This client is genuinely stateless" is a test that fails when it stops being true, not a claim in a README.

---

## Verification — what actually happened

- `swift build` and `swift test` on **Swift 6.2**, language mode **v6** (strict concurrency), in a headless Linux sandbox: **106 tests, 0 failures.**
- The suite is deterministic and instant — a `VirtualMCPClock` advances time instead of spending it, and a seeded `SeededRandomNumberGenerator` makes jitter reproducible. No test sleeps.
- Crash-edge coverage is explicit, not incidental: 500-level JSON nesting, negative and out-of-range array indices, empty collections, `NaN`/`±∞`/out-of-range progress values, `2^53 + 1` integer round-tripping, negative sequence numbers, malformed protocol versions, garbage response bodies, `Int.max` backoff attempts, negative TTLs, and incoherent backoff configurations. Every one is asserted to produce a typed error or a clamped value — never a trap.
- One genuine test-expectation bug was found and fixed during the run (a stale-poll count that assumed three discards where the trace produces two).
- **The `MCPStatelessClientUI` target is not covered by this.** It is `#if canImport(SwiftUI)`-guarded, so on Linux it compiles to an empty module. Its verification is the companion demo app, which was run on Simulator — see below.

There are exactly **three force-unwraps** in the source, all on compile-time string literals for well-known extension identifiers, each with a comment naming the test that proves the literal parses. There is no `try!`, no `as!`, and no `fatalError` outside test fixtures.

---

## Installation

```swift
.package(url: "https://github.com/rajatslakhina/mcp-stateless-client-kit.git", branch: "main")
```

```swift
let server = SimulatedMCPServer()                    // or your own MCPTransport
let client = MCPStatelessClient(transport: server)

let report = try await client.discover()             // optional under the stateless core
let (tools, fromCache) = try await client.listTools()

let resolution = try await client.callTool(
    name: "deploy",
    arguments: [:],
    responder: ScriptedInputResponder(answers: ["environment": .string("staging")])
)

if case .task(let handle) = resolution.outcome {
    let driver = await client.makeTaskDriver()
    let outcome = try await driver.drive(handle)
}
```

## Honest scope

This implements the protocol layer: stateless request construction, header-based routing, extension negotiation, cacheable list results, MRTR, and the tasks extension, plus the auth *rules* (issuer validation, issuer binding, single-flight refresh). It does **not** implement a full OAuth/CIMD flow, a `URLSession` transport, or `subscriptions/listen` — the transport is a one-method protocol precisely so a real one drops in without touching any of the logic above.

The wire shapes here are modelled from the published `2026-07-28` release notes and are a faithful independent implementation, not a copy of the official JSON schema. Where the release notes name a field (`ttlMs`, `cacheScope`, `resultType: "input_required"`, `inputResponses`, `Mcp-Method`, `Mcp-Name`), that name is used exactly.

## License

MIT.
