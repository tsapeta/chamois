import Chamois
import ChamoisCore
import ChamoisNode
import Foundation
import Testing

@Suite("WebSocket, node:tls, and node:https")
struct NetworkingTLSTests {
    // Self-signed test certificates (valid 2019-01-01 to 2049-12-31, SAN: DNS:localhost, IP:127.0.0.1). Apple platforms reject a
    // certificate with such a long period if it starts after 2019-06-30, so new certificates must keep the start date:
    //   openssl req -x509 -new -key test.key -sha256 -not_before 20190101000000Z -not_after 20491231235959Z -subj /CN=localhost \
    //     -config /dev/null -addext basicConstraints=critical,CA:TRUE -addext keyUsage=critical,digitalSignature,keyEncipherment,keyCertSign \
    //     -addext extendedKeyUsage=serverAuth -addext subjectAltName=DNS:localhost,IP:127.0.0.1
    private static let testRSACert = """
    -----BEGIN CERTIFICATE-----
    MIIDCjCCAfKgAwIBAgIUdRi7O2qmPHRq+VXHaMcumezKpKEwDQYJKoZIhvcNAQEL
    BQAwFDESMBAGA1UEAwwJbG9jYWxob3N0MB4XDTE5MDEwMTAwMDAwMFoXDTQ5MTIz
    MTIzNTk1OVowFDESMBAGA1UEAwwJbG9jYWxob3N0MIIBIjANBgkqhkiG9w0BAQEF
    AAOCAQ8AMIIBCgKCAQEAtN98WVf5WGRs0WNXeklCOBdhoedN/L5KxgH/+DIyhYij
    NH0NEk7mhZ8/iYO1mWPw8HlfpHc/WFU8xF1Z+KaMifUoTAnfy4x9piVMUSb9hYGN
    cHYXn9prIk7EaAl4w/JDcgvFH7Anp8H+RGJcp2qU7rKbIlFdHFD0Jl0MmZ66bpo6
    rfXeDQJjqyiTtXn4jG6bY4g6YDA9PWHLwIKQo8+n78zsW/zPClPp4FPUF5Vfvf0m
    /sKzLpznusRuWkYpvQABOWq/x8TsI2srOFNfaCoImlahT1jxdKas/gPagMLGV5Pd
    rx44wJGSct0nzBivCD/qzjJJM4PQT/ZM2Ck+n0G9ewIDAQABo1QwUjAPBgNVHRMB
    Af8EBTADAQH/MA4GA1UdDwEB/wQEAwICpDATBgNVHSUEDDAKBggrBgEFBQcDATAa
    BgNVHREEEzARgglsb2NhbGhvc3SHBH8AAAEwDQYJKoZIhvcNAQELBQADggEBAClK
    gBx7G4F0QGWCqgym/0HimtO9C77mDcCcGHB0wS0byYyKI+Hcnx3vPIyDNmfV1Bhj
    Mz3Dq3oVX91TXqy5uMvSKzzYyYN5T+037GmZ7gLsdazwIR2ammXydR8IRlmAWcHE
    IQ31JFIhLkpR/VZiIxsJUFZPdt+WxK9wbX6SY/wKgOyBCNt3GIM7qeRss4Dkjkmc
    HQPUeSqtiJ02ykPrus5hcIT4kftg+eiR+9+JaclVXARe8pJrJMDX7frxa97i+MzV
    5EZe540/QAl3eolZTl2D6QU9Bhs5Kdh10FjvQVZ4kwMJwvT3+Y131kR86BH29z1W
    KgC6gcThT/YiVL6Lz2E=
    -----END CERTIFICATE-----
    """

    private static let testRSAKey = """
    -----BEGIN PRIVATE KEY-----
    MIIEvQIBADANBgkqhkiG9w0BAQEFAASCBKcwggSjAgEAAoIBAQC033xZV/lYZGzR
    Y1d6SUI4F2Gh5038vkrGAf/4MjKFiKM0fQ0STuaFnz+Jg7WZY/DweV+kdz9YVTzE
    XVn4poyJ9ShMCd/LjH2mJUxRJv2FgY1wdhef2msiTsRoCXjD8kNyC8UfsCenwf5E
    YlynapTuspsiUV0cUPQmXQyZnrpumjqt9d4NAmOrKJO1efiMbptjiDpgMD09YcvA
    gpCjz6fvzOxb/M8KU+ngU9QXlV+9/Sb+wrMunOe6xG5aRim9AAE5ar/HxOwjays4
    U19oKgiaVqFPWPF0pqz+A9qAwsZXk92vHjjAkZJy3SfMGK8IP+rOMkkzg9BP9kzY
    KT6fQb17AgMBAAECggEAB28qJF5bBGv4RwqPKJqrPjTD0aZF5jrVRic3fXZlIJtZ
    oSL34kYPVo2rMslD/qtR1puxt5S8X0wwyuqbwJfqR3jyo5F1h99dG/LR6YH+dW06
    QlWWqf50Kda7K7WIwUqk+Aj0AyK36b7HZy/0M/nLzk9vOrosANzY9CmEU5CBHchn
    G0KjLRh+Sbj9E4i1XQPGm7h+lEUQwtNx2jNANFgmPSEHbNqpfW+AHQZarS0V7vw1
    mNGCkqDaNribL14ewwr+OMSxtOYMsFpyT59058/2LX9o+/ou4LQkFimRqGzNSGLe
    UFqN48Ty4wf5vliBBGxYNggrHXHU7khldHt3B0Lo4QKBgQDqBp5WKXWCmzaKX+YD
    XTuygeI8L60/1swg0ceZIJUDGu4R0HTxgh6GXl8DIWTndqCPAUxxhndGWlmvL5Ml
    CKAL2c+VVCfNgFVUwAKVO2vN45qe73EMFnxo5OKfFME5Zvu98Pk+GHKbN2eMTFuA
    qsO+xxRJ7NZ+3rO83HCkugnA4QKBgQDF2zVtoIr9Tj6Aw7x9uKClby+k1uqdYtbz
    THISx3DzCgcMi54SOuWvtw5rQpoydUnuI1oz2Cg2HILu1vFtE8beEI2dsZJ+6xdV
    TwZ37G9ZleaC5z2zAlul3xhfbowfZG3v7+/oFZcFJcQhCGgUUpQW5NblVuBWCnJm
    dr55MNhd2wKBgDIuiyNErpr7910CpUrRYiyr5zwqqQbIY2siMJ+oOeu5iZUuUvU6
    hpsff1YnggCUEme3ypGJWOgwFY0YMYA+cjs4UGff7M0HGMUcizE+1aYHiS9Nfrst
    0y2W7vVXuPs7Fv4qvvdOvLyFy+Fsui5D78dn3vTfITuBO59i0ZCxB8hhAoGBAK7v
    n3C7ZsiKWtcMuWbLTDaZdR2g7DWVw4nAiIe0EVjB//OGqo9hxd0z1Crf62g7rc9B
    MKrwLrWRRe8Y2sNfnhCPwDayX12aTLofsg9sXBNwZyxMepAAwLmK5IjUPE4xRMbF
    dW/VTv69Iok2XpfBX7BSSvLhel54xCd2S/jpSBTLAoGADeSZUviVU5rcHfJf9VMV
    aBKwTx/+d+EoxmvaS23RUZk44R4lgnjSAAxeGCiP90sk6fHAPjkpgT4MKHPptTr8
    GcNbB6xjEYY4Faoyf+V6NX3YUxb5/wUTmyamMGdMw7aI3EfZFgfQ9yKxDl34vh2B
    FFIaX7di7IUE0xEJlqhEio4=
    -----END PRIVATE KEY-----
    """

    private static let testECCert = """
    -----BEGIN CERTIFICATE-----
    MIIBfjCCASSgAwIBAgIUEhE/BV1H+/cvGN1j/XCkOiV+6W8wCgYIKoZIzj0EAwIw
    FDESMBAGA1UEAwwJbG9jYWxob3N0MB4XDTE5MDEwMTAwMDAwMFoXDTQ5MTIzMTIz
    NTk1OVowFDESMBAGA1UEAwwJbG9jYWxob3N0MFkwEwYHKoZIzj0CAQYIKoZIzj0D
    AQcDQgAEuQlkBhWEIyiSBHSNz5KR64Em2DC5FQ6TcSncYi+ZMm4B4cek8oXWrwLq
    brkXMsRtl7d2MCQxT6pZ4p9ZwTm4tKNUMFIwDwYDVR0TAQH/BAUwAwEB/zAOBgNV
    HQ8BAf8EBAMCAqQwEwYDVR0lBAwwCgYIKwYBBQUHAwEwGgYDVR0RBBMwEYIJbG9j
    YWxob3N0hwR/AAABMAoGCCqGSM49BAMCA0gAMEUCIQCTUI4M527uDjjhNBfv9SdX
    DWEQR5wL3+ko3oQUN9KLoAIgEYprGAEl9v0atpIRsJIuxzQBA/fDb97u0LbW3/ZN
    1E0=
    -----END CERTIFICATE-----
    """

    private static let testECKey = """
    -----BEGIN EC PRIVATE KEY-----
    MHcCAQEEIBnv/Wh+vD8s2wQv2r+jnTnF3HIwuI4FOXt6zC5AXlP6oAoGCCqGSM49
    AwEHoUQDQgAEuQlkBhWEIyiSBHSNz5KR64Em2DC5FQ6TcSncYi+ZMm4B4cek8oXW
    rwLqbrkXMsRtl7d2MCQxT6pZ4p9ZwTm4tA==
    -----END EC PRIVATE KEY-----
    """

    private func runModule(_ source: String, gcStress: Bool = false) throws -> String {
        let vm = JSVM()
        vm.heap.gcStress = gcStress
        let loop = try vm.installWebGlobals()
        let loader = JSModuleLoader()
        loader.attachDynamicImport(to: vm)
        try vm.installNodeBuiltins(loader: loader)
        try vm.withBoundary {
            try vm.setGlobal("__TEST_RSA_CERT", value: try vm.allocString(Self.testRSACert))
            try vm.setGlobal("__TEST_RSA_KEY", value: try vm.allocString(Self.testRSAKey))
            try vm.setGlobal("__TEST_EC_CERT", value: try vm.allocString(Self.testECCert))
            try vm.setGlobal("__TEST_EC_KEY", value: try vm.allocString(Self.testECKey))
        }
        let res = try vm.evaluateModule(source, virtualPath: "/tls-test/main.mjs", loader: loader)
        let resPin = vm.pinRoot(res)
        defer { vm.unpinRoot(resPin) }
        var rejectedErr: Error? = nil
        try vm.withBoundary {
            let cur = vm.getRoot(resPin)
            let thenFn = (try? vm.getPropertyThrowing(cur, atomId: vm.internAtom("then"))) ?? .undefined
            if vm.isCallable(thenFn) {
                let thenPin = vm.pinRoot(thenFn)
                defer { vm.unpinRoot(thenPin) }
                let onR = try vm.registerNativeFunction({ vm, _, args in
                    rejectedErr = VMError.jsException(vm.toDisplayString(args[0]))
                    return .undefined
                }, name: "", length: 1)
                let rPin = vm.pinRoot(onR)
                defer { vm.unpinRoot(rPin) }
                _ = try vm.call(vm.getRoot(thenPin), thisVal: vm.getRoot(resPin), args: [.undefined, vm.getRoot(rPin)])
            }
        }
        try loop.drain(on: vm)
        loader.clearCache(on: vm)
        if let rejectedErr { throw rejectedErr }
        return vm.readString(vm.getGlobal("__netTlsRes")) ?? ""
    }

    @Test("node:tls loopback RSA + ECDSA, custom CA verify, rejectUnauthorized, and node:https GET/POST/keep-alive (normal + gcStress)")
    func testNodeTLSAndHTTPS() throws {
        let js = """
        import tls from "node:tls";
        import https from "node:https";

        const log = [];

        // 1. node:tls RSA server + verified custom CA client + unverified client + rejected client.
        const tlsSrv = tls.createServer({
            key: globalThis.__TEST_RSA_KEY,
            cert: globalThis.__TEST_RSA_CERT,
        }, (socket) => {
            let acc = "";
            socket.on("data", (d) => {
                acc += d.toString("utf8");
                if (acc.indexOf("\\n") >= 0) {
                    const line = acc.split("\\n")[0];
                    socket.write("TLS-ECHO:" + line.toUpperCase() + "\\n", () => {
                        socket.destroy();
                    });
                }
            });
        });
        await new Promise((resolve) => tlsSrv.listen(0, "127.0.0.1", resolve));
        try {
            const tlsPort = tlsSrv.address().port;

            // 1a. Verified against custom CA
            const r1 = await new Promise((resolve, reject) => {
                const c = tls.connect({
                    host: "127.0.0.1",
                    port: tlsPort,
                    servername: "localhost",
                    ca: globalThis.__TEST_RSA_CERT,
                    rejectUnauthorized: true,
                }, () => {
                    c.write("hello-rsa\\n");
                });
                const bufs = [];
                c.on("data", (d) => bufs.push(d));
                c.on("end", () => {
                    resolve({
                        ok: c.authorized,
                        proto: c.getProtocol(),
                        encrypted: c.encrypted,
                        body: Buffer.concat(bufs).toString("utf8").trim(),
                    });
                });
                c.on("error", reject);
            });
            log.push("tlsRSA:" + r1.ok + ":" + (r1.proto === "TLSv1.3" || r1.proto === "TLSv1.2") + ":" + r1.encrypted + ":" + r1.body);

            // 1b. rejectUnauthorized: false succeeds even without CA
            const r2 = await new Promise((resolve, reject) => {
                const c = tls.connect({
                    host: "127.0.0.1",
                    port: tlsPort,
                    rejectUnauthorized: false,
                }, () => c.write("insecure-ok\\n"));
                const bufs = [];
                c.on("data", (d) => bufs.push(d));
                c.on("end", () => resolve({ auth: c.authorized, body: Buffer.concat(bufs).toString("utf8").trim() }));
                c.on("error", reject);
            });
            log.push("tlsInsec:" + r2.auth + ":" + r2.body);

            // 1c. rejectUnauthorized: true without CA fails handshake
            const rejectedOk = await new Promise((resolve) => {
                const c = tls.connect({
                    host: "127.0.0.1",
                    port: tlsPort,
                    servername: "localhost",
                    rejectUnauthorized: true,
                }, () => {
                    c.destroy();
                    resolve(false);
                });
                c.on("error", () => resolve(true));
            });
            log.push("tlsReject:" + rejectedOk);
        } finally {
            await new Promise((resolve) => tlsSrv.close(resolve));
        }

        // 2. node:https server using ECDSA P-256 SEC1 key + GET, POST, and keep-alive Agent reuse.
        const httpsSrv = https.createServer({
            key: globalThis.__TEST_EC_KEY,
            cert: globalThis.__TEST_EC_CERT,
        }, (req, res) => {
            if (req.method === "POST") {
                const parts = [];
                req.on("data", (c) => parts.push(c));
                req.on("end", () => {
                    const body = JSON.parse(Buffer.concat(parts).toString("utf8"));
                    res.writeHead(201, { "content-type": "application/json" });
                    res.end(JSON.stringify({ echoed: body.msg.toUpperCase(), secure: req.socket.encrypted }));
                });
                return;
            }
            res.writeHead(200, { "content-type": "text/plain" });
            res.write("chunk-1:");
            res.end("chunk-2:" + req.url);
        });
        await new Promise((resolve) => httpsSrv.listen(0, "127.0.0.1", resolve));
        const agent = new https.Agent({ keepAlive: true, ca: globalThis.__TEST_EC_CERT, servername: "localhost" });
        let h1, h2;
        try {
            const httpsPort = httpsSrv.address().port;
            const doReq = (method, path, payload) => new Promise((resolve, reject) => {
                const req = https.request({
                    hostname: "127.0.0.1",
                    port: httpsPort,
                    path,
                    method,
                    agent,
                    headers: payload ? { "content-type": "application/json" } : {},
                }, (res) => {
                    const bufs = [];
                    res.on("data", (c) => bufs.push(c));
                    res.on("end", () => resolve({
                        status: res.statusCode,
                        body: Buffer.concat(bufs).toString("utf8"),
                        reused: req.reusedSocket,
                    }));
                });
                req.on("error", reject);
                if (payload) req.write(payload);
                req.end();
            });

            h1 = await doReq("GET", "/hello", null);
            h2 = await doReq("POST", "/echo", JSON.stringify({ msg: "chamois-tls" }));
        } finally {
            agent.destroy();
            await new Promise((resolve) => httpsSrv.close(resolve));
        }

        const h2Json = JSON.parse(h2.body);
        log.push("httpsGet:" + h1.status + ":" + h1.body + ":" + h1.reused);
        log.push("httpsPost:" + h2.status + ":" + h2Json.echoed + ":" + h2Json.secure + ":" + h2.reused);

        globalThis.__netTlsRes = log.join("|");
        """

        let expected = "tlsRSA:true:true:true:TLS-ECHO:HELLO-RSA|tlsInsec:false:TLS-ECHO:INSECURE-OK|tlsReject:true|httpsGet:200:chunk-1:chunk-2:/hello:false|httpsPost:201:CHAMOIS-TLS:true:true"
        for gcStress in [false, true] {
            let out = try runModule(js, gcStress: gcStress)
            #expect(out == expected)
        }
    }

    @Test("node:https Server closes the socket after the last response, also when the client keeps its side open (normal + gcStress)")
    func testHTTPSServerCloseWithOpenClient() throws {
        let js = """
        import https from "node:https";
        import tls from "node:tls";
        globalThis.__netTlsRes = await new Promise((resolve) => {
            let sock, timer, text = "";
            const finish = (what) => { clearTimeout(timer); sock.destroy(); server.close(); resolve(what + ":" + JSON.stringify(text.split("\\r\\n\\r\\n")[1])); };
            const server = https.createServer({ key: globalThis.__TEST_EC_KEY, cert: globalThis.__TEST_EC_CERT }, (req, res) => res.end("body"));
            timer = setTimeout(() => finish("timeout"), 20000);
            server.listen(0, "127.0.0.1", () => {
                sock = tls.connect({ port: server.address().port, host: "127.0.0.1", rejectUnauthorized: false, allowHalfOpen: true }, () => {
                    sock.write("GET / HTTP/1.1\\r\\nHost: a\\r\\nConnection: close\\r\\n\\r\\n");
                });
                sock.on("data", (c) => { text += c; });
                sock.on("error", (e) => finish("error " + e.code));
                sock.on("end", () => server.close(() => finish("closed")));
            });
        });
        """
        for gcStress in [false, true] {
            let out = try runModule(js, gcStress: gcStress)
            #expect(out == "closed:\"body\"")
        }
    }

    @Test("Web WebSocket client over ws:// and wss:// (subprotocols, text, binary, fragmented frames, ping/pong, close, sandboxed, gcStress)")
    func testWebSocketClientWSAndWSS() throws {
        // 1. Verify sandboxed WebGlobals omits WebSocket while default installs it.
        do {
            let vm = JSVM()
            _ = try vm.installWebGlobals(options: .sandboxed)
            let ok = try vm.evaluate("typeof WebSocket === 'undefined'")
            #expect(ok.asBool == true)
        }

        // 2. Full RFC 6455 loopback server on both node:http (ws://) and node:https (wss://).
        let js = """
        import http from "node:http";
        import https from "node:https";
        import crypto from "node:crypto";

        const WS_GUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11";

        function buildServerFrame(opcode, payloadBuf, fin = true) {
            const len = payloadBuf.length;
            let hdr;
            if (len < 126) {
                hdr = Buffer.from([(fin ? 0x80 : 0x00) | opcode, len]);
            } else {
                hdr = Buffer.from([(fin ? 0x80 : 0x00) | opcode, 126, (len >> 8) & 0xFF, len & 0xFF]);
            }
            return Buffer.concat([hdr, payloadBuf]);
        }

        function attachWSServer(srv, pongLog) {
            srv.on("upgrade", (req, socket) => {
                const key = req.headers["sec-websocket-key"];
                const accept = crypto.createHash("sha1").update(key + WS_GUID).digest("base64");
                const protos = req.headers["sec-websocket-protocol"];
                const chosen = protos ? protos.split(",")[0].trim() : "";
                let resp =
                    "HTTP/1.1 101 Switching Protocols\\r\\n" +
                    "Upgrade: websocket\\r\\n" +
                    "Connection: Upgrade\\r\\n" +
                    "Sec-WebSocket-Accept: " + accept + "\\r\\n";
                if (chosen) resp += "Sec-WebSocket-Protocol: " + chosen + "\\r\\n";
                resp += "\\r\\n";
                socket.write(resp);

                let rx = Buffer.alloc(0);
                socket.on("data", (chunk) => {
                    rx = Buffer.concat([rx, chunk]);
                    while (rx.length >= 2) {
                        const b0 = rx[0];
                        const b1 = rx[1];
                        const opcode = b0 & 0x0F;
                        const masked = (b1 & 0x80) !== 0;
                        let len = b1 & 0x7F;
                        let off = 2;
                        if (len === 126) {
                            if (rx.length < 4) return;
                            len = (rx[2] << 8) | rx[3];
                            off = 4;
                        }
                        const total = off + (masked ? 4 : 0) + len;
                        if (rx.length < total) return;
                        let payload = Buffer.from(rx.subarray(off + (masked ? 4 : 0), total));
                        if (masked) {
                            const mask = rx.subarray(off, off + 4);
                            for (let i = 0; i < payload.length; i++) payload[i] ^= mask[i & 3];
                        }
                        rx = rx.subarray(total);

                        if (opcode === 0x1) {
                            const txt = payload.toString("utf8");
                            if (txt === "frag") {
                                // Send fragmented text message + ping in between!
                                socket.write(buildServerFrame(0x1, Buffer.from("partA-"), false));
                                socket.write(buildServerFrame(0x9, Buffer.from("ping-check"), true));
                                socket.write(buildServerFrame(0x0, Buffer.from("partB"), true));
                            } else {
                                socket.write(buildServerFrame(0x1, Buffer.from("echo:" + txt), true));
                            }
                        } else if (opcode === 0x2) {
                            // Reverse bytes and echo binary back
                            const rev = Buffer.from(payload);
                            rev.reverse();
                            socket.write(buildServerFrame(0x2, rev, true));
                        } else if (opcode === 0xA) {
                            pongLog.push(payload.toString("utf8"));
                        } else if (opcode === 0x8) {
                            socket.write(buildServerFrame(0x8, payload, true));
                            socket.end();
                        }
                    }
                });
            });
        }

        async function runWSExchange(url, opts) {
            return await new Promise((resolve, reject) => {
                const ws = opts !== undefined ? new WebSocket(url, opts) : new WebSocket(url);
                ws.binaryType = "arraybuffer";
                const msgs = [];
                let openProto = "";
                ws.addEventListener("open", () => {
                    openProto = ws.protocol;
                    ws.send("hello");
                    ws.send(new Uint8Array([1, 2, 3, 4]));
                    ws.send("frag");
                }, { once: true });
                ws.onmessage = (ev) => {
                    if (typeof ev.data === "string") {
                        msgs.push(ev.data);
                    } else {
                        msgs.push("bin:" + Array.from(new Uint8Array(ev.data)).join(","));
                    }
                    if (msgs.length === 3) {
                        ws.close(1000, "done");
                    }
                };
                ws.onerror = (ev) => reject(new Error(ev.message || "ws error"));
                ws.onclose = (ev) => {
                    resolve({
                        proto: openProto,
                        msgs,
                        code: ev.code,
                        reason: ev.reason,
                        clean: ev.wasClean,
                        finalState: ws.readyState,
                    });
                };
            });
        }

        const pongs = [];
        const httpSrv = http.createServer();
        attachWSServer(httpSrv, pongs);
        await new Promise((resolve) => httpSrv.listen(0, "127.0.0.1", resolve));
        const wsPort = httpSrv.address().port;
        let wsRes;
        try {
            wsRes = await runWSExchange("ws://127.0.0.1:" + wsPort + "/chat", ["v1.chat", "v2.chat"]);
        } finally {
            await new Promise((resolve) => httpSrv.close(resolve));
        }

        const httpsSrv = https.createServer({
            key: globalThis.__TEST_RSA_KEY,
            cert: globalThis.__TEST_RSA_CERT,
        });
        attachWSServer(httpsSrv, pongs);
        await new Promise((resolve) => httpsSrv.listen(0, "127.0.0.1", resolve));
        const wssPort = httpsSrv.address().port;
        let wssRes;
        try {
            wssRes = await runWSExchange("wss://127.0.0.1:" + wssPort + "/secure", {
                protocols: ["wss.proto"],
                ca: globalThis.__TEST_RSA_CERT,
                rejectUnauthorized: true,
            });
        } finally {
            await new Promise((resolve) => httpsSrv.close(resolve));
        }

        globalThis.__netTlsRes = [
            "ws:" + wsRes.proto + ":" + wsRes.msgs.join("/") + ":" + wsRes.code + ":" + wsRes.reason + ":" + wsRes.clean + ":" + wsRes.finalState,
            "wss:" + wssRes.proto + ":" + wssRes.msgs.join("/") + ":" + wssRes.code + ":" + wssRes.reason + ":" + wssRes.clean + ":" + wssRes.finalState,
            "pongs:" + pongs.join(","),
        ].join("|");
        """

        let expected = "ws:v1.chat:echo:hello/bin:4,3,2,1/partA-partB:1000:done:true:3|wss:wss.proto:echo:hello/bin:4,3,2,1/partA-partB:1000:done:true:3|pongs:ping-check,ping-check"
        for gcStress in [false, true] {
            let out = try runModule(js, gcStress: gcStress)
            #expect(out == expected)
        }
    }

    @Test("many small TLS records in both directions keep their bytes, also when several records arrive together")
    func testSmallRecordsKeepTheirBytes() throws {
        @Sendable func byte(_ position: Int) -> UInt8 { UInt8(truncatingIfNeeded: position &* 31 &+ position >> 8) }
        let recordCount = 20_000
        let total = (0..<recordCount).reduce(0) { $0 + 1 + $1 % 23 }

        @Sendable func send(on connection: ChamoisTLSConnection) throws {
            var position = 0
            for record in 0..<recordCount {
                let length = 1 + record % 23
                try connection.writeAll((position..<position + length).map(byte))
                position += length
            }
        }
        /// Returns the number of bytes before the first wrong byte or the end.
        @Sendable func receive(on connection: ChamoisTLSConnection) throws -> Int {
            var position = 0
            while position < total {
                let bytes = try connection.read()
                if bytes.isEmpty { break }
                for value in bytes {
                    if value != byte(position) { return position }
                    position += 1
                }
            }
            return position
        }

        let server = try ChamoisTLSServer.listen(options: ChamoisTLSServerOptions(
            host: "127.0.0.1", certPEM: Data(Self.testRSACert.utf8), keyPEM: Data(Self.testRSAKey.utf8)))
        defer { server.close() }
        // Both sides of the handshake need a thread.
        let connections = ChamoisLock<[ChamoisTLSConnection]>(initialState: [])
        DispatchQueue.concurrentPerform(iterations: 2) { index in
            let connection = index == 0
                ? try? server.acceptNext()?.get()
                : try? ChamoisTLSConnection.connect(options: ChamoisTLSClientOptions(
                    host: "127.0.0.1", port: UInt16(server.localAddress.port), rejectUnauthorized: false))
            if let connection { connections.withLock { $0.append(connection) } }
        }
        let sides = connections.withLock { $0 }
        defer { sides.forEach { $0.close() } }
        try #require(sides.count == 2)

        let results = ChamoisLock<[Int]>(initialState: [])
        DispatchQueue.concurrentPerform(iterations: 4) { index in
            let side = sides[index / 2]
            let result = index % 2 == 0 ? (try? send(on: side)).map { total } : try? receive(on: side)
            results.withLock { $0.append(result ?? -1) }
        }
        #expect(results.withLock { $0 } == [total, total, total, total])
    }
}
