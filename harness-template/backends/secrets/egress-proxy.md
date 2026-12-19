# Egress Proxy: Placeholder Substitution for Subprocesses

> Sibling page of [secrets/README.md](./README.md). How a command the agent runs can call an authenticated API without its process ever holding the credential. The execution environment launches the process and owns its network; this page owns what happens to its outbound requests.

## TL;DR

A subprocess gets a **placeholder** in place of each protected secret, plus proxy settings that send its HTTP(S) traffic through a **harness-owned proxy**. The proxy authenticates the process, looks the placeholder up in that process's **grant**, checks the destination host against the secret's **binding**, and only then substitutes the real value and forwards the request. A placeholder that leaks is worthless anywhere else: to another host, from another process, after the grant is revoked.

Seven rules:

1. **Placeholders are authenticated and grant-scoped.** Use authenticated ciphertext (or a random token looked up per grant), with a recognizable prefix and suffix so the proxy can find it in a stream. A placeholder that is unknown, tampered with, or belongs to another grant is refused before anything is forwarded. It is never silently stripped.
2. **Authorize before resolving.** The order is fixed: proxy authentication → find the placeholder in *this* process's grant → match the normalized destination host against the secret's exact bindings → then decrypt or resolve → substitute → forward. A disallowed request never causes the real value to be loaded.
3. **Grants are per process and revocable.** Each managed process gets its own proxy credential and a fixed snapshot of the run's secrets and bindings. Exit, cancellation, timeout and shutdown revoke the grant and close its connections. Sibling processes keep theirs.
4. **Secret binding and traffic policy are separate checks.** A binding says where *a credential* may go. A traffic allowlist says where *any request* may go. Sandboxes should have both: default-deny traffic for untrusted workloads, plus SSRF deny ranges checked at connect time.
5. **TLS interception is local and short-lived.** A CA generated per harness start whose private key never leaves the host and is never installed in the system trust store, with short-lived leaf certificates. The CA bundle goes to the child through the standard variables. Plain HTTP is never substituted.
6. **Mandatory beats cooperative.** Proxy variables only constrain clients that honour them. Where the backend allows it, put the sandbox on a network whose **only** route out is the proxy. Either way, the placeholder is the primary defence, because it survives a proxy bypass.
7. **No proxy, no secrets.** A backend that can't route through the proxy gets no protected entries. Never real values as a fallback.

---

## How this fits the architecture

The proxy is a host-side component owned by the [Secrets](./README.md) backend and wired in by the [execution environment](../execution-environments/README.md):

- **The sandbox backend declares its egress** in its manifest: `"proxied"` (it can route children through the proxy, optionally with network isolation), `"direct"` (it can't), or `"none"` (no network). Only `"proxied"` backends receive placeholders.
- **The exec layer creates the grant** after approval and launch checks, and puts the grant's environment into the child: proxy URL with per-process credentials, CA variables, placeholders. It revokes the grant from the same supervisor that owns the process ([execution-environments § one supervised registry](../execution-environments/README.md#long-running-processes-one-supervised-registry)).
- **The Tool System never sees a value.** The `exec` tool's arguments and results carry variable names and placeholders at most. The redaction registry scrubs any placeholder a command prints, so ciphertext doesn't pile up in context either.
- **The same idea runs inside the harness process** for its own provider calls ([README § Delivery path 1](./README.md#delivery-path-1-references-resolved-in-process)). There the "proxy" is the guarded HTTP client, and the grant is the process itself.

---

## Recommendation

### What the child receives

```
HTTPS_PROXY / HTTP_PROXY      http://grant:<per-process-password>@127.0.0.1:<port>
NO_PROXY                      loopback only (127.0.0.1,localhost,::1); nothing else inherited
NODE_USE_ENV_PROXY=1          so the runtime's global fetch honours the proxy variables
SSL_CERT_FILE, CURL_CA_BUNDLE, REQUESTS_CA_BUNDLE, GIT_SSL_CAINFO   → combined bundle
NODE_EXTRA_CA_CERTS           → proxy CA (adds to the store; see TLS below)
<NAME>, <alias…>              placeholder for each protected entry in the snapshot
GIT_CONFIG_*                  a credential helper that presents the placeholder for gitHosts
```

- **Standard variable names.** Put the placeholder under the name the tool already reads (`OPENAI_API_KEY`), plus declared aliases (`GH_TOKEN` alongside `GITHUB_TOKEN`). SDKs and CLIs then work unchanged.
- **Refuse overrides.** If operator or project config would set any of these variables, a mapped secret name, or launch arguments that replace the network or environment, **refuse to start** the process and name the colliding keys. An explicit opt-out may exist. It disables the guarantee and is logged as doing so.
- **Bind the listener narrowly.** Loopback for local children. For containers, the bridge interface the container reaches (never `0.0.0.0`). A leaked proxy password is then useless from the network.
- **Deliver per exec, not per container.** The proxy credentials and placeholders change with every grant, and the CA changes at every harness start. Put them into each exec's environment, and write the CA bundle to a path the exec layer refreshes for each grant (a bind-mounted file, or a file written when the exec starts). Never bake them into an image, or into a long-lived container's environment when it is created. Otherwise the container stops working at the next harness restart.

### Placeholders

- **Format.** A fixed prefix, a version, the authenticated ciphertext of `{entry id, grant id}`, and a fixed suffix. For example `hp-sent-v1.<base64url AEAD>.end`. The AEAD key is held by the proxy and rotated at every start. The prefix and suffix let the proxy scan streams cheaply, and let the redactor find placeholders in output. A random token with a per-grant lookup table is an acceptable alternative. What matters is that the placeholder means nothing outside its grant.
- **Unknown placeholder-shaped bytes fail the request.** That includes tampered ciphertext, placeholders from an expired grant, and placeholders copied from another process. The client gets an error naming the problem. Forwarding the placeholder would leak grant ciphertext to the destination. Stripping it would send an unauthenticated request that fails in a confusing way.
- **A blind tunnel is safe by construction.** For a host on the bypass list (below), the placeholder travels inside end-to-end TLS. The vendor receives ciphertext, rejects it as an invalid credential, and learns nothing.

### Grants are per process

```ts
type EgressGrant = {
  id: string
  process: ProcessHandle             // from the exec layer's supervised registry
  proxyPassword: string              // random per grant; Basic proxy auth
  snapshot: {                        // fixed at grant creation
    entries: Array<{ name: string; entryId: string; hosts: string[]; version: string }>
  }
  revokedAt?: number
}
```

- **Created after approval, revoked by the supervisor.** The process supervisor owns the process and its grant together. Cancellation revokes the grant *before* it terminates the process, so a process that ignores the signal can't send another request. Revocation fences the grant first, then closes its connections, upstream requests and tunnels.
- **Background processes keep their grant** after the turn that started them ends, until they exit or are stopped. Stopping one command never revokes another's grant.
- **Fixed snapshot.** A later command can't widen an existing process's grant. Rotations and binding edits reach new processes in new runs.
- **No grant for processes that outlive the harness.** When the harness stops, every grant is revoked. A command launched to survive a restart gets no placeholders, and the launch result says how many credentials were withheld.
- **Job-scoped grants** for setup work (a dev container's post-create step, a dependency install). The operator approves a map of environment names to store references for the job. The repository's own config may *select* from that map but can't add entries or grant destinations. The job gets only those entries.

### The request path

For each request:

1. **Authenticate the grant.** Use the `Proxy-Authorization` credentials. Missing, wrong or revoked credentials get `407` and are never forwarded. Strip the header before forwarding.
2. **Normalize the destination.** Lowercase, IDNA to ASCII, no trailing dot. Inside a `CONNECT` tunnel, the inner request must keep the tunnel's scheme, host and port, whatever its URL or `Host` header says.
3. **Apply traffic policy** (below). Refused → `403` with a body naming the host and the operator setting that would allow it.
4. **Find placeholders** in the URL, the headers and the body. Scan the body as a stream with a carry window wide enough for one placeholder, so one split across chunk boundaries is still found. Decode origin `Authorization: Basic` credentials, check them, and re-encode. Don't decode other base64.
5. **For each placeholder:** look it up in this grant, check that the destination host is in the entry's bindings (exact match), then resolve the value. Any failure refuses the whole request, naming the secret and the host and giving the operator command to bind it.
6. **Substitute and forward.** HTTPS only. **Don't follow redirects in the proxy**, because each redirected request must pass the destination check again on its own.
7. **Audit.** Record grant, process, destination, which secret names were substituted, outcome, and bytes. Never values, never placeholders.

**Bounds and framing.** A placeholder and the real value almost never have the same length, so substitution changes the body's length. Buffer fixed-length bodies up to a per-request limit (around 100 MiB), substitute, and forward with a recomputed `Content-Length`. A body that arrived chunked is substituted as a stream, with the same carry window, and forwarded chunked. A fixed-length body over the buffer limit that contains a placeholder is refused with an error naming the limit. Forwarding it with the declared length would corrupt it, and re-framing it as chunked breaks destinations that require a length (presigned uploads, for example). A compressed body (`Content-Encoding` other than `identity`) hides placeholders from the scan: decode it, substitute and re-encode it within the same limits. A body in an encoding the proxy can't decode is forwarded only to hosts that no entry in the grant is bound to, and refused for bound hosts. Share a memory budget across grants and return `503` when it's exhausted, rather than growing without limit. Give each buffered upload a deadline.

### Bindings: exact hosts

- **Exact hostnames only, by default.** Lowercase ASCII or punycode, no ports, no wildcards. HTTPS to an IP literal is never intercepted, because no leaf certificate is issued for an address, so a binding is always a name. A secret with no hosts is never substituted. It is still usable through in-process references.
- **The agent proposes, the human decides.** Hosts come from the masked request's editable list, or from the operator's CLI or settings. A refusal message gives the exact command to add the host, so the human takes an informed step, never an automatic one.
- **Where the value goes is part of the binding when the scheme needs it.** Most APIs take a bearer header. Some take a vendor header (`x-api-key`, `api-key`) or a query parameter (`?key=`). Substituting wherever the placeholder appears covers all of these. If you restrict substitution to declared locations to reduce reflection, declare them per binding.
- **Hostname binding is not IP pinning.** A compromised resolver can send an allowed name to another address. The SSRF ranges below close the internal-address case. Pinning certificates or IPs is out of scope.

### Traffic policy

A binding protects the *credential*. A request without any placeholder can still go anywhere, and that includes exfiltrating data. So the proxy also applies traffic policy:

- **A traffic allowlist.** Bound hosts are always reachable for their own grant. Beyond them: absent means unrestricted (acceptable for a trusted local developer), a list means those hosts only, and an empty list means lockdown (bound hosts only). **Default to an allowlist for sandboxes running untrusted code.**
- **SSRF deny ranges, checked at connect time** after DNS resolution: loopback, link-local (including cloud metadata addresses), RFC 1918, carrier-grade NAT, IPv6 unique-local, IPv4-mapped IPv6, and the benchmarking range. Checking at connect time defeats DNS rebinding through an allowed name. The one exception is plain HTTP to a *literal* loopback address, which may pass under traffic policy for local dev servers, and never with a substitution.
- **A bypass list** for certificate-pinned clients: exact hosts that get an authenticated blind `CONNECT` tunnel. No substitution happens inside it.
- **Allowed is not trusted.** An allowed host that reflects request headers (an echo endpoint, a debugging service, a misconfigured API) returns the plaintext to the agent. Exfiltration in request bodies to an allowed host isn't prevented either, only audited. Keep allowlists short, and don't bind secrets to hosts that echo.

### TLS interception

- **One CA per harness start.** Create the private key mode `0600` from its first byte, in a `0700` directory, with no symlink following, and remove it at shutdown. Never install the CA in the system trust store. Issue leaf certificates with a short lifetime (a day), renewed on demand without replacing the CA, so running children keep trusting the same issuer. Include the key identifiers strict clients require.
- **Distribute a combined bundle.** Give the child the public roots plus the proxy CA, through the variables above. A sandbox profile that restricts file reads must still allow the system's TLS configuration directory, or OpenSSL-based clients won't start. Watch for asymmetries between runtimes. Some variables *replace* the trust store (OpenSSL's `SSL_CERT_FILE`, curl's bundle) and one *adds* to it (`NODE_EXTRA_CA_CERTS`). A runtime that keeps its built-in roots can complete TLS directly on a raw socket.
- **Keep destination trust current.** The proxy validates upstream certificates itself. Apply distrust decisions for compromised roots to its store, and fail closed on validation errors. Never offer "disable verification" as a fix.
- **Report health.** Surface certificate-preparation failures and an approaching CA expiry in status and doctor output. A failed interception worker closes protected egress until restart, rather than letting traffic through without substitution.
- **Protocol limits to document:** HTTP/1.1 upstream is enough to start with. WebSocket handshakes can be substituted, but frames pass through unchanged. Non-443 HTTPS substitution is optional. Serving one request per intercepted connection, by forcing `Connection: close` on both sides, is an acceptable first implementation. It costs a handshake per request, and it avoids tracking keep-alive framing across substitutions.

### Making the proxy mandatory

Proxy variables are cooperative. A process can open a raw socket, use its own CA, or ignore `HTTPS_PROXY`. Two consequences:

- **The placeholder is the primary defence.** A process that bypasses the proxy carries only ciphertext that no destination accepts.
- **Network isolation makes traffic policy real.** For container and VM backends, attach the sandbox to an internal network with no default route, where the proxy (or a dual-homed egress gateway) is the only way out. Then the traffic allowlist binds every client, not just cooperating ones. Local, unsandboxed children can't be confined this way, so treat their traffic policy as defence in depth only.

### Credentials that can't be swapped by replacement

Some schemes don't carry the secret in the request:

- **Request signing** (cloud SigV4-style signatures computed from a secret key).
- **Tokens minted locally** from a service-account file.
- **Mutual TLS** client certificates.

Text substitution can't handle these. The options, in order of preference:

1. **The proxy performs the scheme.** It signs the request, or mints and attaches the token, for bound hosts. This is more code per scheme, and the right answer for high-value cloud credentials.
2. **Short-lived, narrowly scoped credentials** issued per run and handed to the process as a *readable* entry, so the damage is bounded by scope and expiry.
3. **Not available in proxied sandboxes.** The harness warns at setup when such credentials are present in the environment it would pass through, and lists them in status.

Never silently pass the long-lived real credential through while reporting the sandbox as protected.

### Remote backends

When the process runs on another machine (an SSH host, a cloud worker, a hosted sandbox), the proxy stays on **the host that owns the credential**:

- **The remote side receives** placeholders, the public CA bundle, and proxy settings pointing at a bridge back to the host. Proxy authentication for the upstream hop stays on the host. It is never written into the remote environment or a snapshot of it.
- **The bridge allows** only the hosts the job's grant binds, plus what the operator's traffic policy allows.
- **Ending the job** (cancel, finish, failure) revokes the grant, stops the bridge, and removes temporary CA files on both sides.
- **Snapshots of the remote environment** record environment names and store references, never values or placeholder bytes.

### Rotation and lifecycle

- **Rotating a real value** in the store takes effect for new runs, with no placeholder changes and no sandbox rebuild.
- **Rotating the proxy's AEAD key** invalidates every outstanding placeholder. It happens at each harness start by design: grants don't survive restarts anyway.
- **External sources fail loud.** If the operator chose an external manager as the source, the proxy refuses to start when it can't fetch the mapped values. It never falls back to stale environment values, because that breaks the rotation guarantee the operator chose the manager for.
- **Long-lived containers record their egress posture** in a label or similar marker. A container created while the proxy was disabled is not reused for a session that needs protected secrets. Secret rotations and harness restarts don't affect reuse, because the CA bundle, proxy credentials and placeholders arrive per exec (see [What the child receives](#what-the-child-receives)).

---

## Alternatives

### Off-the-shelf credential-injection proxy with static tokens

A third-party forward proxy, configured with a mapping from opaque tokens to real environment values and a default-deny allowlist, run as a daemon beside the harness. **What it gets right:** standard provider variable names carry tokens, so SDKs work unchanged. Unknown hosts get `403` before any bytes leave. SSRF ranges are checked at connect time. The daemon is a separate process, so harness memory never holds the swapped request. **Trade-offs:** tokens are long-lived until rotated and shared by every sandbox. Their scope is the global allowlist, not each secret's own hosts. Grants aren't tied to a process, so cancelling a command doesn't revoke anything. The proxy's mapping and config live on disk. A good first step, and a reasonable permanent answer for a short list of model-provider keys.

### Header injection by host, no placeholder in the child

The child gets nothing secret at all, not even a placeholder. The proxy adds `Authorization` (or a configured header) to every request bound for the secret's hosts. **Trade-off:** it's simpler, and there's nothing in the environment to leak. But tools that refuse to run without a credential variable need a dummy value. A request to the bound host that the agent didn't intend to authenticate gets authenticated anyway. And there's no way to tell which of two credentials for the same host the process meant to use. It works well for a single-purpose sandbox with one credential per host.

### Signing proxy for cloud APIs

The proxy holds the signing key and signs requests to the bound cloud endpoints. **Trade-off:** it's the only way to keep a long-lived signing key out of the sandbox, at the cost of a per-scheme implementation that has to track the provider's signing rules. Worth building for the one or two clouds a deployment actually uses.

---

## Anti-patterns

- **Real values when the proxy is down.** "Temporarily" becomes permanent the first time the proxy breaks, and nobody notices the downgrade.
- **Forwarding or stripping an unknown placeholder.** Forwarding leaks grant ciphertext to a third party. Stripping turns a tampered placeholder into a mysterious `401`.
- **Resolving before authorizing.** Loading the real value to check whether it may be sent means a disallowed request still pulled it into memory and maybe into a log.
- **Following redirects in the proxy.** A redirect from an allowed host to an attacker's host would carry the substituted header with it.
- **Wildcard bindings by default.** One dangling subdomain receives the credential.
- **One proxy password for every process.** Cancelling a command can't revoke anything, and a compromised process can impersonate a sibling with a different snapshot.
- **Installing the CA in the system trust store.** Every process on the machine now trusts a key the harness generated, long after the harness has stopped.
- **Substituting over plain HTTP.** The credential crosses the network in the clear. Refuse it, even to hosts that are allowed.
- **Binding the listener to all interfaces.** Anyone on the network with a leaked proxy password can spend the credentials.
- **Logging the substituted request.** Proxies that log full headers for debugging write the credential to disk. Audit names and destinations only.

---

## Cross-references

- [secrets/README.md](./README.md): the store, the four delivery paths, masked requests, the redaction registry, snapshots.
- [execution-environments](../execution-environments/README.md): sandbox manifests, the supervised process registry that owns grants, child-environment scrubbing, remote backends.
- [computer-use](../computer-use/README.md): network policy for browser and desktop targets, which shares the SSRF ranges.
- [permissions](../../core/tool-system/permissions.md): exec approval happens before a grant is created.
- [runs](../../core/conversation-manager/runs.md): run snapshots and process lifetime across restarts.
- [observability](../../cross-cutting/observability/README.md): audit records for egress (destinations and secret names, never values).
