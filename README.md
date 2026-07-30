# MCPStatelessClient

**A native Swift client for the MCP `2026-07-28` stateless specification — the revision that deleted the handshake.**

On 28 July 2026 the Model Context Protocol [stopped being a stateful, bidirectional protocol](https://blog.modelcontextprotocol.io/posts/2026-07-28/). `initialize`/`initialized` are gone. `Mcp-Session-Id` is gone. Every request is now self-describing plain HTTP, so any request can land on any instance behind a round-robin load balancer.

The Tier 1 SDKs (TypeScript, Python, Go, C#) shipped support the same day. Rust is in beta. **Swift is not on either list** — the official `modelcontextprotocol/swift-sdk` is still pinned to `2025-11-25`, a revision that speaks a lifecycle this one deleted.

So this is not a wrapper. It is the protocol layer itself, written against the new spec.

> **Runnable demo app: [mcp-stateless-client-kit-demo-app](https://github.com/rajatslakhina/mcp-stateless-client-kit-demo-app)** — a separate repo that consumes this package by its git URL, the way any external consumer would.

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

The release notes give two reasons for requiring `Mcp-Method` and `Mcp-Name`. One is operational — "Your gateway, rate limiter, or WAF can route and **meter** on those headers instead of parsing JSON bodies." The other is not: the summary bullet says gateways "can route and **authorize** on headers directly."

Read the second one as a threat model. If the gateway authorizes on the header and the server executes the body, a request carrying `Mcp-Name: search` alongside `"name": "delete_everything"` walks an unauthorized call straight through the policy layer. The gateway is not being careless — it is doing exactly what the spec invites, and the mismatch is invisible to it by construction.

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

`MCPTaskLifecycle` is a value type with exactly two rules: **sequence orders, arrival does not** (any observation at or below the high-water mark is discarded), and **terminal absorbs** (nothing moves a completed, failed or cancelled task again).

This is not defensive programming. Consecutive polls are answered by different instances — reordering is what round-robin load balancing *does*. Without a sequence to order them, a completed task visibly reverts to `working`.

An earlier draft of this type also carried a full `isLegal(from:to:)` transition table and a `rejectedIllegal` outcome, and the README advertised it. Both were deleted, because every cell of that table returned `true`: from a non-terminal state, every state this protocol defines is a reachable next one, and the terminal cases were already handled a branch earlier. A table whose every answer is yes is decoration, and an unreachable enum case described in a README is worse than no case at all. The commit history keeps it; the code does not.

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
- **Three products, not one.** `MCPStatelessClient` is the only thing a real consumer links. The fakes — `SimulatedMCPServer`, `ScriptedInputResponder`, `CountingTokenMinter` — and the demo's orchestration live in a separate `MCPStatelessClientHarness` product, and the SwiftUI demo in a third. An earlier layout had all of it in the shipping target, which meant every consumer's binary carried a simulated server and a token-minting test double because they were convenient to reach from the demo.
- **`SimulatedMCPServer`** — a deterministic in-process server that enforces the stateless contract *from the other side*: it rejects any request that is not independently serviceable, and rotates instance identity per request. "This client is genuinely stateless" is a test that fails when it stops being true, not a claim in a README.
- **`DemoFlow`** — the demo app's orchestration, deliberately placed in the platform-agnostic harness module rather than inside the SwiftUI view. A view cannot be compiled or tested on Linux, so anything that matters and lives inside one is, in practice, unverified. Pulling the *sequence* out leaves the view as pure layout and puts the part worth getting right under test.

---

## Verification — what actually happened

- `swift build` and `swift test` on **Swift 6.2**, language mode **v6** (strict concurrency), in a headless Linux sandbox: **120 tests, 0 failures.**
- The suite is deterministic and instant — a `VirtualMCPClock` advances time instead of spending it, and a seeded `SeededRandomNumberGenerator` makes jitter reproducible. No test sleeps.
- Crash-edge coverage is explicit, not incidental: 500-level JSON nesting, negative and out-of-range array indices, empty collections, `NaN`/`±∞`/out-of-range progress values, `2^53 + 1` integer round-tripping, negative sequence numbers, malformed protocol versions, garbage response bodies, `Int.max` backoff attempts, negative TTLs, and incoherent backoff configurations. Every one is asserted to produce a typed error or a clamped value — never a trap.
- **CI has run, and it earned its place immediately.** `.github/workflows/ci.yml` runs the suite on `swift:6.2` plus a macOS job that builds every target against the iOS SDK. Its **first run was red**: a stale duplicate of `SimulatedMCPServer.swift` was briefly present in both `Sources/MCPStatelessClient/` and `Sources/MCPStatelessClientHarness/`, and the test target `@testable import`s both, so every reference became `'SimulatedMCPServer' is ambiguous for type lookup`. That is a genuine defect that a single-tree local run could not surface, caught by CI on the first push and fixed by deleting the stale file. Both jobs are green on `main` now.
- Independent review rounds found and fixed real defects, not cosmetics: a stale-poll count that assumed three discards where the trace produces two, and — more usefully — an ordering defect where the transcript was emitted through unstructured `Task`s and therefore came out *shuffled*, printing a discarded poll one line before it happened. `TranscriptBuffer` replaced it with a synchronous, lock-guarded append, and `testTranscriptOrderMatchesTheServersActualPollSequence` now pins the exact shape. A later round found a hard compile error in `DemoScene.swift` (a `public` property exposing an internal type — the exact class of bug a Linux-only run cannot see), an `Int(exactly: value.rounded())` that silently accepted fractional JSON numbers — `2.9` became `3` — instead of rejecting them, and a `Mcp-Name` header being set to a task id when it is specified to carry a tool name — which would have handed a gateway an opaque id in the field this library's own threat model says it authorizes on.
- **`MCPStatelessClientUI` is not covered by the Linux run** — it is `#if canImport(SwiftUI)`-guarded, so `import SwiftUI` does not resolve there and it compiles to an empty module. It **is** covered by the macOS CI job, which builds it against the iOS SDK; the log shows `Linking MCPStatelessClientUI.o` followed by `Build Succeeded`, and a follow-up step greps for that target name so the job cannot go green while silently skipping the one thing it exists to check. The workflow also sets `pipefail`, because without it the exit status of `xcodebuild | xcpretty` is xcpretty's and a failed build reports success.
- Independently of that, `DemoFlow` lives in `MCPStatelessClientHarness` rather than in the view so the demo's *behaviour* is testable everywhere: the ten `DemoFlowTests` cover the whole sequence (negotiation narration, the cache hit on the second `tools/list`, all three MRTR rounds, a *visibly discarded* out-of-order poll in the exact position the server produces it, failure narration, and the invariant that every emitted progress value is finite and inside `0...1`), leaving the view holding layout and nothing else.
- **The demo app compiles, but was never launched on Simulator.** This is the one remaining gap and it is worth stating precisely: CI proves the code builds for an iOS Simulator destination; nobody has watched it run.
-  The pipeline that produced it runs unattended on a schedule, and macOS screen-control approval cannot be granted in that context — so the live run was blocked by the environment, not skipped by choice. The `Demo.xcodeproj` was hand-authored and machine-checked instead: balanced braces and parentheses, every referenced PBX object id resolved against its definition, and the shared scheme validated as XML. Treat "opens and runs in Xcode" as unproven until someone opens it. Everything above it in this list is proven.

There are exactly **five force-unwraps** in the source, all on `static let` constants built from compile-time string literals — three well-known extension identifiers in `ExtensionNegotiation.swift`, two protocol-version literals in `ProtocolVersion.swift`. Each carries a comment naming the test that proves its literal parses (`ExtensionNegotiationTests.testWellKnownIdentifiersParse`, `WireTests.testWellKnownProtocolVersionLiteralsParse`), so a typo fails the suite rather than trapping at first use. There is no `try!`, no `as!`, and no `fatalError` outside test fixtures.

---

## Installation

```swift
.package(url: "https://github.com/rajatslakhina/mcp-stateless-client-kit.git", branch: "main")
```

```swift
import Foundation
import MCPStatelessClient

// The one thing you must supply: stateless request/response over HTTP.
struct URLSessionTransport: MCPTransport {
    let endpoint: URL
    func send(_ request: HTTPRequestEnvelope) async throws -> HTTPResponseEnvelope {
        var urlRequest = URLRequest(url: endpoint)
        urlRequest.httpMethod = "POST"
        urlRequest.httpBody = request.body
        for (field, value) in request.headers { urlRequest.setValue(value, forHTTPHeaderField: field) }
        let (data, response) = try await URLSession.shared.data(for: urlRequest)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        return HTTPResponseEnvelope(status: status, body: data)
    }
}

let client = MCPStatelessClient(transport: URLSessionTransport(endpoint: endpoint))

let report = try await client.discover()          // optional under the stateless core
let (tools, servedFromCache) = try await client.listTools()

let resolution = try await client.callTool(
    name: "deploy",
    arguments: [:],
    responder: myResponder                        // any MRTRInputResponder
)

if case .task(let handle) = resolution.outcome {
    let outcome = try await client.makeTaskDriver().drive(handle)
}
```

To run any of that with no server at all, add the harness product and swap the transport for `SimulatedMCPServer()`:

```swift
.product(name: "MCPStatelessClientHarness", package: "mcp-stateless-client-kit")
```

## Honest scope

This implements the protocol layer: stateless request construction, header-based routing, extension negotiation, cacheable list results, MRTR, and the tasks extension, plus the auth *rules* (issuer validation, issuer binding, single-flight refresh). It does **not** implement a full OAuth/CIMD flow, a `URLSession` transport, or `subscriptions/listen` — the transport is a one-method protocol precisely so a real one drops in without touching any of the logic above.

One method is worth naming explicitly: the release notes describe the tasks extension as "a poll-based `tasks/get` and a new `tasks/update`." This client implements `tasks/get` and a `tasks/cancel` that the release notes do not mention — cancellation is modelled here because an abandoned task with no connection to close is a real client obligation, but the method name is this implementation's, not the spec's. `tasks/update` and `subscriptions/listen` are not implemented.

Two of the three well-known extension identifiers are extrapolations: the release notes name MCP Apps and Enterprise Managed Authorization as extensions but spell out only `io.modelcontextprotocol/tasks`. The `apps` and `enterprise-managed-authorization` identifiers here follow the same convention and should be treated as placeholders until the registry confirms them — nothing in the negotiator depends on them being right, which is rather the point of a governed identifier scheme.

The wire shapes here are modelled from the published `2026-07-28` release notes and are a faithful independent implementation, not a copy of the official JSON schema. Where the release notes name a field (`ttlMs`, `cacheScope`, `resultType: "input_required"`, `inputResponses`, `Mcp-Method`, `Mcp-Name`), that name is used exactly.

## Demo app

**[mcp-stateless-client-kit-demo-app](https://github.com/rajatslakhina/mcp-stateless-client-kit-demo-app)** — an iOS app in its own repository that depends on this package via `XCRemoteSwiftPackageReference` at this repo's git URL, not a local path. It runs the whole flow against the in-process simulated server with no network, and its README carries the transcript this suite produces.

## License

MIT.
