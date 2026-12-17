import Foundation
import NIOCore
import NIOPosix
import Testing
@testable import SwiftAgentHarness

/// Drives a real Chromium. Opt in with `SWIFTAGENTHARNESS_BROWSER_SMOKE=1`; needs Chrome or Chromium installed.
@Suite(
    "Managed browser smoke",
    .enabled(if: ProcessInfo.processInfo.environment["SWIFTAGENTHARNESS_BROWSER_SMOKE"] == "1"),
    .serialized
)
struct ManagedBrowserSmokeTests {
    static let page = """
    <!doctype html><html><head><title>Smoke page</title></head><body>
    <h1>Managed browser</h1>
    <button id="b" onclick="this.textContent='Clicked'">Click me</button>
    <label>Name <input id="name" autocomplete="name"></label>
    <label>Secret <input id="pw" type="password"></label>
    <a href="/second">Second page</a>
    <img src="http://tracker.test/pixel.png" alt="">
    </body></html>
    """

    static let second = "<!doctype html><title>Second</title><p>You made it.</p>"

    /// Reformats the number, strips the mask from the name, re-renders the code, and keeps a typed email only.
    static let checkout = """
    <!doctype html><html><head><title>Checkout</title></head><body style="margin:0;background:#fff"><form>
    <input id="num" autocomplete="cc-number" style="position:absolute;left:20px;top:20px;width:300px;height:30px">
    <input id="cname" autocomplete="cc-name" style="position:absolute;left:20px;top:100px;width:300px;height:30px;font-size:24px">
    <input id="csc" autocomplete="cc-csc" style="position:absolute;left:20px;top:180px;width:300px;height:30px">
    <select id="country" autocomplete="country" style="position:absolute;left:20px;top:260px;width:300px;height:30px"><option>FR</option><option>US</option></select>
    <input id="mail" autocomplete="username" style="position:absolute;left:20px;top:340px;width:300px;height:30px">
    </form><script>
    num.addEventListener('input', () => { num.value = num.value.replace(/\\D/g, '').replace(/(.{4})(?=.)/g, '$1 '); });
    cname.addEventListener('input', () => setTimeout(() => cname.removeAttribute('style'), 50));
    csc.addEventListener('change', () => setTimeout(() => { const n = csc.cloneNode(); n.removeAttribute('style'); n.value = csc.value; csc.replaceWith(n); }, 600));
    mail.addEventListener('input', e => { if (!e.isTrusted) mail.value = ''; });
    </script></body></html>
    """

    static let login = """
    <!doctype html><html><head><title>Sign in</title></head><body><form>
    <label>Email <input id="user" autocomplete="username"></label>
    <label>Password <input id="pw" type="password" autocomplete="current-password"></label>
    <label>New password <input id="np" type="password" autocomplete="new-password"></label>
    <label>Full name <input id="fn" autocomplete="name"></label>
    </form></body></html>
    """

    static let bits = """
    <!doctype html><html><head><title>Bits</title></head><body>
    <form action="/second"><label>Amount <input id="amount"></label><button type="submit">Pay now</button></form>
    <button id="ask" onclick="this.textContent = confirm('Really?') ? 'Confirmed' : 'Declined'">Ask</button>
    <a id="pop" href="/second" target="_blank">Open second</a>
    <a id="dl" href="/file">Get file</a>
    </body></html>
    """

    /// Serves the two pages over plain HTTP on loopback.
    private static func server() async throws -> (port: Int, channel: any Channel, task: Task<Void, Never>) {
        let server = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .bind(host: "127.0.0.1", port: 0) { channel in
                channel.eventLoop.makeCompletedFuture { try NIOAsyncChannel<ByteBuffer, ByteBuffer>(wrappingChannelSynchronously: channel) }
            }
        let task = Task<Void, Never> {
            try? await server.executeThenClose { inbound in
                try await withThrowingDiscardingTaskGroup { group in
                    for try await connection in inbound {
                        group.addTask {
                            try? await connection.executeThenClose { input, output in
                                var request = ""
                                for try await buffer in input {
                                    request += String(buffer: buffer)
                                    if request.contains("\r\n\r\n") { break }
                                }
                                let body = request.hasPrefix("GET /second") ? second
                                    : request.hasPrefix("GET /file") ? "payload"
                                    : request.hasPrefix("GET /bits") ? bits
                                    : request.hasPrefix("GET /login") ? login
                                    : request.hasPrefix("GET /checkout") ? checkout : page
                                let type = request.hasPrefix("GET /file")
                                    ? "application/octet-stream\r\nContent-Disposition: attachment; filename=\"setup.pkg\""
                                    : "text/html"
                                let response = "HTTP/1.1 200 OK\r\nContent-Type: \(type)\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
                                try await output.write(ByteBuffer(string: response))
                            }
                        }
                    }
                }
            }
        }
        return (try #require(server.channel.localAddress?.port), server.channel, task)
    }

    private static func lease(_ target: ManagedBrowserDisplayTarget, domain: String = "127.0.0.1") async throws -> Lease {
        try await target.lease(LeaseRequest(
            target: target.manifest.id,
            agentID: "smoke",
            grants: [.domain(domain, tier: .full)],
            budgets: ComputerUseBudgets(steps: 50, maxDuration: .seconds(600)),
            initiator: .operator,
            userPresent: true
        ))
    }

    @Test("Observes the DOM and pixels, clicks, types, sets values, and navigates")
    func drives() async throws {
        let server = try await Self.server()
        defer { Task { try? await server.channel.close(); await server.task.value } }
        let target = ManagedBrowserDisplayTarget.localChromium(
            configuration: ManagedBrowserConfiguration(network: BrowserNetworkPolicy(allowsPrivateNetwork: true, blockedDomains: ["tracker.test"])),
            chromium: ManagedChromiumConfiguration(headless: true)
        )
        let lease = try await Self.lease(target)
        let home = "http://127.0.0.1:\(server.port)/"

        let opened = try await target.act(lease, ActionBatch([.openURL(home)]))
        #expect(opened.first?.effect == .confirmed, "\(opened)")
        #expect(opened.first?.evidence?.contains("tracker.test") == true, "\(opened)")

        let first = try await target.observe(lease, ObserveRequest(modes: [.accessibility, .pixels], scope: .display(nil)))
        let tree = try #require(first.tree)
        print(tree.text)
        #expect(first.target.url == home)
        #expect(first.image?.geometry.imageSize == ImagePixelSize(width: 1280, height: 800))
        #expect(first.image?.geometry.capturedRect == DisplayRect(x: 0, y: 0, width: 1280, height: 800))
        let button = try #require(tree.elements.values.first { $0.role == "button" })
        let name = try #require(tree.elements.values.first { $0.role == "textbox" && $0.inputPurpose == "name" })
        let secret = try #require(tree.elements.values.first { $0.isSecureInput })
        let link = try #require(tree.elements.values.first { $0.role == "link" })
        #expect(tree.text.contains("heading 1 \"Managed browser\""))

        let clicked = try await target.act(lease, ActionBatch([.click(at: .ref(button.id, observation: first.id))]))
        #expect(clicked.first?.evidence?.contains("the page changed") == true, "\(clicked)")
        let typed = try await target.act(lease, ActionBatch([.type(text: "Ada", into: .ref(name.id, observation: first.id))]))
        #expect(typed.first?.effect == .unverifiable, "\(typed)")
        let set = try await target.act(lease, ActionBatch([.setValue(at: .ref(secret.id, observation: first.id), value: "hunter2")]))
        #expect(set.first?.effect == .confirmed, "\(set)")

        let second = try await target.observe(lease, ObserveRequest(modes: [.accessibility], scope: .display(nil)))
        let after = try #require(second.tree)
        #expect(after.elements[button.id]?.label == "Clicked")
        #expect(after.text.contains("value=\"Ada\""))
        #expect(after.text.contains("(7 characters)"))
        #expect(!after.text.contains("hunter2"))

        let stale = try await target.act(lease, ActionBatch([.click(at: .ref(button.id, observation: first.id))]))
        #expect(stale.first?.effect == .refused, "a label change is drift: \(stale)")

        let zoom = try await target.observe(lease, ObserveRequest(modes: [.pixels], scope: .region(DisplayRect(x: 0, y: 0, width: 200, height: 100))))
        #expect(zoom.image?.geometry.imageSize == ImagePixelSize(width: 400, height: 200))

        let navigated = try await target.act(lease, ActionBatch([.click(at: .point(link.frame!.center, observation: second.id))]))
        #expect(navigated.first?.evidence?.contains("navigated") == true, "\(navigated)")
        let third = try await target.observe(lease, ObserveRequest(modes: [.accessibility], scope: .display(nil)))
        #expect(third.target.url == home + "second")
        #expect(third.tree?.text.contains("You made it.") == true)

        let scheme = try await target.act(lease, ActionBatch([.openURL("file:///etc/hosts")]))
        #expect(scheme.first?.effect == .refused)
        await target.release(lease, reason: .completed)
    }

    @Test("Fills report the page's own origin, write straight into the chosen fields, and refuse a changed origin")
    func credentialFill() async throws {
        let server = try await Self.server()
        defer { Task { try? await server.channel.close(); await server.task.value } }
        let target = ManagedBrowserDisplayTarget.localChromium(
            configuration: ManagedBrowserConfiguration(network: BrowserNetworkPolicy(allowsPrivateNetwork: true)),
            chromium: ManagedChromiumConfiguration(headless: true)
        )
        let lease = try await Self.lease(target)
        _ = try await target.act(lease, ActionBatch([.openURL("http://127.0.0.1:\(server.port)/login")]))
        let origin = try #require(try await target.fillOrigin(lease))
        #expect(origin == .web("http://127.0.0.1:\(server.port)"))
        let fields = try await target.fillableFields(lease)
        #expect(fields.count == 4)
        let password = try #require(CredentialFillPlanner.passwordField(in: fields))
        #expect(password.purpose == "current-password")
        let user = try #require(CredentialFillPlanner.identifierField(in: fields))
        let name = try #require(fields.first { $0.purpose == "name" })

        let wrongOrigin = try await target.fill(lease, writes: [FillWrite(fieldID: password.id, value: SecretBytes("pw-value-1"), mask: false)], expectedOrigin: .web("https://example.com"))
        #expect(wrongOrigin == .originChanged)

        let kept = try await target.fill(lease, writes: [
            FillWrite(fieldID: user.id, value: SecretBytes("ada@example.com"), mask: false),
            FillWrite(fieldID: password.id, value: SecretBytes("pw-value-1"), mask: false),
            FillWrite(fieldID: name.id, value: SecretBytes("Ada Lovelace"), mask: true),
        ], expectedOrigin: origin)
        #expect(kept == .kept)
        let observed = try await target.observe(lease, ObserveRequest(modes: [.accessibility], scope: .display(nil)))
        let text = try #require(observed.tree?.text)
        #expect(text.contains("value=\"ada@example.com\""))
        #expect(text.contains("(10 characters)"))
        #expect(!text.contains("pw-value-1"))
        #expect(!text.contains("Ada Lovelace"), "a masked fill reads as a character count")
        #expect(text.contains("(12 characters)"))
        await target.release(lease, reason: .completed)
    }

    @Test("A reformatted value counts as kept and stays masked; a field the page uncovers is blacked out in captures")
    func filledFieldsStayMasked() async throws {
        let server = try await Self.server()
        defer { Task { try? await server.channel.close(); await server.task.value } }
        let target = ManagedBrowserDisplayTarget.localChromium(
            configuration: ManagedBrowserConfiguration(network: BrowserNetworkPolicy(allowsPrivateNetwork: true)),
            chromium: ManagedChromiumConfiguration(headless: true)
        )
        let lease = try await Self.lease(target)
        _ = try await target.act(lease, ActionBatch([.openURL("http://127.0.0.1:\(server.port)/checkout")]))
        let origin = try #require(try await target.fillOrigin(lease))
        let fields = Dictionary(uniqueKeysWithValues: try await target.fillableFields(lease).map { ($0.purpose ?? "", $0.id) })
        func write(_ purpose: String, _ value: String) throws -> FillWrite {
            FillWrite(fieldID: try #require(fields[purpose]), value: SecretBytes(value), mask: true, purpose: purpose)
        }
        let kept = try await target.fill(lease, writes: [
            write("cc-number", "4242424242424242"), write("cc-name", "Ada Lovelace"), write("cc-csc", "123"), write("country", "US"),
        ], expectedOrigin: origin)
        #expect(kept == .kept)
        try await Task.sleep(for: .milliseconds(700))

        func capture() async throws -> (text: String, image: Data) {
            let seen = try await target.observe(lease, ObserveRequest(modes: [.accessibility, .pixels], scope: .display(nil)))
            return (try #require(seen.tree?.text), try #require(seen.image?.data))
        }
        let first = try await capture()
        for value in ["4242", "Ada Lovelace", "value=\"123\"", "value=\"US\""] { #expect(!first.text.contains(value), "\(first.text)") }
        #expect(first.text.contains("(19 characters)") && first.text.contains("(12 characters)") && first.text.contains("(3 characters)"))
        // The select can't be obscured, and the page replaced the code field and unstyled the name field.
        #expect(try CredentialFillMaskTests.red(first.image, 100, 275) == 0)
        #expect(try CredentialFillMaskTests.red(first.image, 310, 35) > 200, "an obscured field isn't blacked out")

        // Once the field holds something else, it is an ordinary field again.
        let seen = try await target.observe(lease, ObserveRequest(modes: [.accessibility], scope: .display(nil)))
        let number = try #require(seen.tree?.elements.values.first { $0.inputPurpose == "cc-number" })
        _ = try await target.act(lease, ActionBatch([.setValue(at: .ref(number.id, observation: seen.id), value: "5555")]))
        #expect(try await capture().text.contains("value=\"5555\""))
        await target.release(lease, reason: .completed)
    }

    @Test("An identifier the page keeps only when typed is typed; a secret in the same position is refused")
    func typedFallback() async throws {
        let server = try await Self.server()
        defer { Task { try? await server.channel.close(); await server.task.value } }
        let target = ManagedBrowserDisplayTarget.localChromium(
            configuration: ManagedBrowserConfiguration(network: BrowserNetworkPolicy(allowsPrivateNetwork: true)),
            chromium: ManagedChromiumConfiguration(headless: true)
        )
        let lease = try await Self.lease(target)
        _ = try await target.act(lease, ActionBatch([.openURL("http://127.0.0.1:\(server.port)/checkout")]))
        let origin = try #require(try await target.fillOrigin(lease))
        let mail = try #require(try await target.fillableFields(lease).first { $0.purpose == "username" })
        let secret = FillWrite(fieldID: mail.id, value: SecretBytes("ada@example.com"), mask: false)
        #expect(try await target.fill(lease, writes: [secret], expectedOrigin: origin) == .reverted)
        var identifier = secret
        identifier.mayType = true
        #expect(try await target.fill(lease, writes: [identifier], expectedOrigin: origin) == .kept)
        await target.release(lease, reason: .completed)
    }

    @Test("Names Return's control, pauses on dialogs until answered, opens popups as tabs, and keeps downloads in the lease folder")
    func pageEvents() async throws {
        let server = try await Self.server()
        defer { Task { try? await server.channel.close(); await server.task.value } }
        let target = ManagedBrowserDisplayTarget.localChromium(
            configuration: ManagedBrowserConfiguration(network: BrowserNetworkPolicy(allowsPrivateNetwork: true)),
            chromium: ManagedChromiumConfiguration(headless: true)
        )
        let lease = try await Self.lease(target)
        let home = "http://127.0.0.1:\(server.port)/bits"
        _ = try await target.act(lease, ActionBatch([.openURL(home)]))
        let first = try await target.observe(lease, ObserveRequest(modes: [.dom], scope: .display(nil)))
        let tree = try #require(first.tree)
        let amount = try #require(tree.elements.values.first { $0.role == "textbox" })
        _ = try await target.act(lease, ActionBatch([.click(at: .ref(amount.id, observation: first.id))]))
        let focused = try await target.observe(lease, ObserveRequest(modes: [.dom], scope: .display(nil)))
        let submit = try #require(focused.tree?.returnTarget)
        #expect(focused.tree?.elements[submit]?.label == "Pay now")

        let ask = try #require(focused.tree?.elements.values.first { $0.label == "Ask" })
        _ = try await target.act(lease, ActionBatch([.click(at: .ref(ask.id, observation: focused.id))]))
        try await Task.sleep(for: .milliseconds(200))
        let dialog = try await target.observe(lease, ObserveRequest(modes: [.dom, .pixels], scope: .display(nil)))
        #expect(dialog.tree?.text.hasPrefix("dialog confirm \"Really?\"") == true, "\(dialog.tree?.text ?? "")")
        _ = try await target.act(lease, ActionBatch([.click(at: .ref("d1", observation: dialog.id))]))
        try await Task.sleep(for: .milliseconds(200))
        let answered = try await target.observe(lease, ObserveRequest(modes: [.dom], scope: .display(nil)))
        #expect(answered.tree?.elements.values.contains { $0.label == "Confirmed" } == true, "\(answered.tree?.text ?? "")")

        let pop = try #require(answered.tree?.elements.values.first { $0.label == "Open second" })
        _ = try await target.act(lease, ActionBatch([.click(at: .ref(pop.id, observation: answered.id))]))
        var popup = try await target.observe(lease, ObserveRequest(modes: [.dom], scope: .display(nil)))
        for _ in 0..<30 where popup.target.tabID == answered.target.tabID {
            try await Task.sleep(for: .milliseconds(100))
            popup = try await target.observe(lease, ObserveRequest(modes: [.dom], scope: .display(nil)))
        }
        #expect(popup.target.tabID != answered.target.tabID)
        #expect(popup.tree?.text.contains("You made it.") == true, "\(popup.tree?.text ?? "")")
        let back = try await target.observe(lease, ObserveRequest(modes: [.dom], scope: .tab(try #require(answered.target.tabID))))
        #expect(back.target.url == home)

        let file = try #require(back.tree?.elements.values.first { $0.label == "Get file" })
        _ = try await target.act(lease, ActionBatch([.click(at: .ref(file.id, observation: back.id))]))
        var downloads: [DisplayDownload] = []
        for _ in 0..<50 where !(downloads.first?.completed ?? false) {
            try await Task.sleep(for: .milliseconds(100))
            downloads = await target.downloads(lease)
        }
        let download = try #require(downloads.first)
        #expect(download.name == "setup.pkg")
        #expect(download.completed)
        #expect(download.disposable)
        #expect(FileManager.default.fileExists(atPath: download.path))
        await target.release(lease, reason: .completed)
        try? FileManager.default.removeItem(atPath: URL(fileURLWithPath: download.path).deletingLastPathComponent().path)
    }

    @Test("Streams the page to a live view and takes the viewer's input during takeover")
    func liveView() async throws {
        let server = try await Self.server()
        defer { Task { try? await server.channel.close(); await server.task.value } }
        let liveView = DisplayLiveViewServer()
        defer { Task { await liveView.stop() } }
        let target = ManagedBrowserDisplayTarget.localChromium(
            configuration: ManagedBrowserConfiguration(network: BrowserNetworkPolicy(allowsPrivateNetwork: true, blockedDomains: ["tracker.test"])),
            chromium: ManagedChromiumConfiguration(headless: true),
            liveView: liveView
        )
        let lease = try await Self.lease(target)
        _ = try await target.act(lease, ActionBatch([.openURL("http://127.0.0.1:\(server.port)/")]))
        let first = try await target.observe(lease, ObserveRequest(modes: [.accessibility], scope: .display(nil)))
        let button = try #require(first.tree?.elements.values.first { $0.role == "button" }?.frame)

        let viewer = try DisplayLiveViewServerTests.Viewer(try #require(try await target.liveView(lease)))
        #expect(try await viewer.status().control == false)
        let frame = try await viewer.frame()
        #expect(frame.jpeg.prefix(2) == Data([0xFF, 0xD8]))
        #expect(frame.width == 1280 && frame.height == 800)

        try await target.takeover(lease, on: true)
        #expect(try await viewer.status().control == true)
        let (x, y) = (button.center.x, button.center.y)
        try await viewer.send(#"{"type":"mouse","action":"down","x":\#(x),"y":\#(y),"button":"left","clickCount":1}"#)
        try await viewer.send(#"{"type":"mouse","action":"up","x":\#(x),"y":\#(y),"button":"left","clickCount":1}"#)
        try await viewer.roundTrip()
        try await Task.sleep(for: .milliseconds(300))
        try await target.takeover(lease, on: false)
        #expect(try await viewer.status().control == false)

        let after = try await target.observe(lease, ObserveRequest(modes: [.accessibility], scope: .display(nil)))
        #expect(after.tree?.elements.values.contains { $0.role == "button" && $0.label == "Clicked" } == true)
        await target.release(lease, reason: .completed)
        #expect(try await viewer.status().type == "ended")
    }

    @Test("The browser exits on its own when the harness's end of the pipe closes, and its profile is swept later")
    func exitsWithPipe() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("smoke-profiles-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        // No page is loaded, so the proxy port is never dialed.
        let browser = try await ManagedChromium.launch(ManagedChromiumConfiguration(headless: true, profileRoot: root), proxyPort: 9)
        let processID = browser.processID
        await browser.connection.close()
        let deadline = ContinuousClock.now + .seconds(10)
        var status: Int32 = 0
        var exited = false
        while ContinuousClock.now < deadline {
            if waitpid(processID, &status, WNOHANG) == processID { exited = true; break }
            try await Task.sleep(for: .milliseconds(100))
        }
        #expect(exited, "the browser outlived its pipe")
        if !exited { kill(processID, SIGKILL) }

        let profiles = try FileManager.default.contentsOfDirectory(atPath: root.path)
        #expect(profiles.count == 1, "the profile is left until something sweeps it")
        let old = Date().addingTimeInterval(-ManagedChromium.unlockedProfileGrace - 60)
        try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: root.appendingPathComponent(profiles[0]).path)
        ManagedChromium.removeStaleProfiles(in: root, hostName: ManagedChromium.currentHostName(), now: Date())
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
        await browser.shutdown()
    }

    @Test("Runs scripts against the page's DOM, out of reach of the page's JavaScript and the tree builder")
    func scripts() async throws {
        let server = try await Self.server()
        defer { Task { try? await server.channel.close(); await server.task.value } }
        let target = ManagedBrowserDisplayTarget.localChromium(
            configuration: ManagedBrowserConfiguration(network: BrowserNetworkPolicy(allowsPrivateNetwork: true, blockedDomains: ["tracker.test"])),
            chromium: ManagedChromiumConfiguration(headless: true)
        )
        let lease = try await Self.lease(target)
        _ = try await target.act(lease, ActionBatch([.openURL("http://127.0.0.1:\(server.port)/")]))
        func run(_ source: String, timeout: Int = 5_000) async throws -> ActionOutcome {
            try #require(try await target.act(lease, ActionBatch([.script(language: .javascript, source: source, timeoutMilliseconds: timeout)])).first)
        }

        let read = try await run("""
        await new Promise((resolve) => setTimeout(resolve, 10));
        document.getElementById("name").value = "Ada";
        return { title: document.title, heading: document.querySelector("h1").textContent, pageGlobal: typeof window.onclickHandlerFromPage };
        """)
        #expect(read.evidence?.contains(#"returned: {"title":"Smoke page","heading":"Managed browser","pageGlobal":"undefined"}"#) == true, "\(read)")
        let observed = try await target.observe(lease, ObserveRequest(modes: [.accessibility], scope: .display(nil)))
        #expect(observed.tree?.text.contains("Managed browser") == true, "the tree builder's world is untouched")

        let thrown = try await run("missing.call();")
        #expect(thrown.effect == .partial)
        #expect(thrown.evidence?.contains("threw: ReferenceError") == true, "\(thrown)")

        let slow = try await run("await new Promise(() => {});", timeout: 300)
        #expect(slow.evidence?.contains("timed out after 300 ms") == true, "\(slow)")

        let spin = try await run("while (true) {}", timeout: 300)
        #expect(spin.effect == .partial, "\(spin)")
        #expect(spin.evidence?.contains("stopped after 300 ms") == true, "\(spin)")
        let after = try await run("return 1 + 1;")
        #expect(after.evidence?.contains("returned: 2") == true, "the page still answers after a runaway script: \(after)")

        let blocked = try await run(#"location.href = "http://tracker.test/"; await new Promise((r) => setTimeout(r, 500)); return 0;"#)
        #expect(blocked.evidence?.contains("tracker.test") == true, "\(blocked)")
        await target.release(lease, reason: .completed)
    }

    @Test("Attaches to a running browser's own profile: a tab of its own, the user's tabs untouched, downloads kept and listed")
    func userBrowser() async throws {
        let server = try await Self.server()
        defer { Task { try? await server.channel.close(); await server.task.value } }
        let executable = try #require(ManagedChromiumConfiguration().resolvedExecutable())
        let profile = FileManager.default.temporaryDirectory.appendingPathComponent("user-browser-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: profile) }
        let chrome = Process()
        chrome.executableURL = executable
        chrome.arguments = [
            "--headless=new", "--remote-debugging-port=0", "--user-data-dir=\(profile.path)", "--no-first-run",
            "--no-default-browser-check", "--use-mock-keychain", "about:blank",
        ]
        chrome.standardOutput = FileHandle.nullDevice
        chrome.standardError = FileHandle.nullDevice
        try chrome.run()
        defer { chrome.terminate() }
        let endpoint = UserBrowserEndpoint.devToolsActivePort(directory: profile)
        for _ in 0..<100 where (try? endpoint.resolve()) == nil { try await Task.sleep(for: .milliseconds(100)) }
        let port = try #require(try endpoint.resolve().port)
        func pages() async throws -> [String] {
            let (data, _) = try await URLSession.shared.data(from: URL(string: "http://127.0.0.1:\(port)/json/list")!)
            let list = try #require(try JSONSerialization.jsonObject(with: data) as? [[String: Any]])
            return list.filter { $0["type"] as? String == "page" }.compactMap { $0["id"] as? String }.sorted()
        }
        let userTabs = try await pages()
        #expect(userTabs.count == 1)

        let target = ManagedBrowserDisplayTarget.userBrowser(
            endpoint: endpoint,
            configuration: ManagedBrowserConfiguration(id: "user-browser", label: "Your browser", network: BrowserNetworkPolicy(allowsPrivateNetwork: true))
        )
        let lease = try await Self.lease(target)
        #expect(try await pages().count == 2, "the agent gets a tab of its own")
        let home = "http://127.0.0.1:\(server.port)/"
        let opened = try await target.act(lease, ActionBatch([.openURL(home)]))
        #expect(opened.first?.effect == .confirmed, "\(opened)")
        let title = try await target.act(lease, ActionBatch([.script(language: .javascript, source: "return document.title;", timeoutMilliseconds: 2_000)]))
        #expect(title.first?.evidence?.contains(#"returned: "Smoke page""#) == true, "\(title)")

        _ = try await target.act(lease, ActionBatch([.openURL(home + "file")]))
        var downloads: [DisplayDownload] = []
        for _ in 0..<50 where !(downloads.first?.completed ?? false) {
            try await Task.sleep(for: .milliseconds(100))
            downloads = await target.downloads(lease)
        }
        let download = try #require(downloads.first)
        #expect(download.completed)
        #expect(!download.disposable, "the user's browser's downloads are kept")
        let observed = try await target.observe(lease, ObserveRequest(modes: [.accessibility], scope: .display(nil)))
        #expect(observed.tree?.text.contains("downloaded setup.pkg") == true, "\(observed.tree?.text ?? "")")

        await target.release(lease, reason: .completed)
        try? FileManager.default.removeItem(atPath: URL(fileURLWithPath: download.path).deletingLastPathComponent().path)
        #expect(try await pages() == userTabs, "release closes only the agent's tab")
        #expect(chrome.isRunning, "the user's browser keeps running")
    }

    @Test("Loopback is unreachable under the default policy, even through a page")
    func defaultPolicy() async throws {
        let server = try await Self.server()
        defer { Task { try? await server.channel.close(); await server.task.value } }
        let target = ManagedBrowserDisplayTarget.localChromium(chromium: ManagedChromiumConfiguration(headless: true))
        let lease = try await Self.lease(target)
        let refused = try await target.act(lease, ActionBatch([.openURL("http://127.0.0.1:\(server.port)/")]))
        #expect(refused.first?.effect == .refused)
        #expect(refused.first?.evidence?.contains("loopback") == true, "\(refused)")
        let local = try await target.act(lease, ActionBatch([.openURL("http://localhost:\(server.port)/")]))
        #expect(local.first?.effect == .refused, "\(local)")
        await target.release(lease, reason: .completed)
    }

    @Test("Public pages load through the proxy")
    func publicPage() async throws {
        let target = ManagedBrowserDisplayTarget.localChromium(chromium: ManagedChromiumConfiguration(headless: true))
        let lease = try await Self.lease(target, domain: "example.com")
        let opened = try await target.act(lease, ActionBatch([.openURL("https://example.com/")]))
        print(opened)
        let observed = try await target.observe(lease, ObserveRequest(modes: [.accessibility], scope: .display(nil)))
        print(observed.tree?.text ?? "no tree")
        #expect(observed.tree?.text.contains("Example Domain") == true)
        await target.release(lease, reason: .completed)
    }
}
