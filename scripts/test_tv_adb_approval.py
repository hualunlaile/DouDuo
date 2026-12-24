#!/usr/bin/env python3
"""等电视授权：允许后原连接不回应也要能继续，取消要立刻返回，拒绝不能干等，正常回应不受影响。"""
import pathlib, socket, struct, subprocess, sys, tempfile, threading, time

ROOT = pathlib.Path(__file__).resolve().parent.parent
CNXN, AUTH = 0x4E584E43, 0x48545541
MAIN = r"""
import Foundation
enum DTVApp { static let adbName = "test"; static func log(_ s: String) {} }
enum DTVKeychain {
    nonisolated(unsafe) static var m: [String: String] = [:]
    static func get(_ k: String) -> String? { m[k] }
    static func set(_ k: String, _ v: String) { m[k] = v }
}
@main struct Main {
    static func main() async {
        let a = CommandLine.arguments, t0 = Date()
        let s = DTVAdbSession(host: "127.0.0.1", port: UInt16(a[1])!)
        if a[2] == "cancel" { Task { try? await Task.sleep(for: .seconds(3)); s.close() } }
        var out = ""
        do { try await s.connect(onApproval: { print("asked") }); out = "ok " + s.info.title } catch { out = "error" }
        print(out, String(format: "%.1f", Date().timeIntervalSince(t0)))
        if out.hasPrefix("ok") { print("shell", (try? await s.shell("echo hi", timeout: 5)) ?? "failed") }
        s.close()
    }
}
"""

def msg(c, a0, a1, d=b""):
    return struct.pack("<6I", c, a0, a1, len(d), sum(d) & 0xFFFFFFFF, c ^ 0xFFFFFFFF) + d

class TV:
    """answer=True：允许后在原连接上回应；False：只认之后的新连接"""
    def __init__(self, answer, allow_after, drop=False):
        self.drop = drop
        self.answer, self.allow_after, self.allowed_at, self.keys = answer, allow_after, None, 0
        self.s = socket.create_server(("127.0.0.1", 0)); self.port = self.s.getsockname()[1]
        threading.Thread(target=self.loop, daemon=True).start()
    def loop(self):
        while True:
            c, _ = self.s.accept(); threading.Thread(target=self.serve, args=(c,), daemon=True).start()
    def allowed(self): return self.allowed_at is not None and time.time() >= self.allowed_at
    def serve(self, c):
        def rd(n):
            b = b""
            while len(b) < n:
                x = c.recv(n - len(b))
                if not x: raise EOFError
                b += x
            return b
        hello = msg(CNXN, 0x01000001, 262144, b"device::ro.product.model=FAKE_TV;features=cmd")
        try:
            while True:
                cmd, a0, a1, n, _, _ = struct.unpack("<6I", rd(24)); d = rd(n)
                if cmd == CNXN: c.sendall(msg(AUTH, 1, 0, b"t" * 20))
                elif cmd == AUTH and a0 == 2: c.sendall(hello if self.allowed() else msg(AUTH, 1, 0, b"u" * 20))
                elif cmd == AUTH and a0 == 3:
                    self.keys += 1; self.allowed_at = time.time() + self.allow_after
                    if self.drop: time.sleep(1); c.shutdown(socket.SHUT_RDWR); c.close(); return
                    if self.answer: time.sleep(self.allow_after); c.sendall(hello)
                elif cmd == 0x4E45504F:
                    c.sendall(msg(0x59414B4F, 7, a0)); c.sendall(msg(0x45545257, 7, a0, b"hi")); c.sendall(msg(0x45534C43, 7, a0))
        except (EOFError, OSError): pass

def main():
    with tempfile.TemporaryDirectory() as tmp:
        t = pathlib.Path(tmp); (t / "Main.swift").write_text(MAIN)
        subprocess.run(["xcrun", "swiftc", "-swift-version", "5", "-parse-as-library", str(ROOT / "DouDuo/TVKit/DTVAdb.swift"), str(t / "Main.swift"), "-o", str(t / "x")], check=True, stderr=subprocess.DEVNULL)
        def go(tv, mode="wait"):
            r = subprocess.run([str(t / "x"), str(tv.port), mode], capture_output=True, text=True, timeout=40).stdout.split("\n")
            print(r, "keys", tv.keys); return r
        tv = TV(False, 3); r = go(tv)
        assert r[0] == "asked" and r[1].startswith("ok FAKE TV") and float(r[1].split()[-1]) < 9 and r[2] == "shell hi" and tv.keys == 1, r
        tv = TV(True, 1); r = go(tv)
        assert r[1].startswith("ok FAKE TV") and r[2] == "shell hi" and tv.keys == 1, r
        tv = TV(False, 999); r = go(tv, "cancel")
        assert r[1].startswith("error") and float(r[1].split()[-1]) < 6, r
        tv = TV(False, 999, drop=True); r = go(tv)
        assert r[1].startswith("error") and float(r[1].split()[-1]) < 18, r
        tv = TV(False, 5, drop=True); r = go(tv)
        assert r[1].startswith("ok FAKE TV") and r[2] == "shell hi", r
    view = (ROOT / "DouDuo/TVKit/DTVDesktopView.swift").read_text()
    assert "interactiveDismissDisabled(model.busy)" not in view and "dtv.desk.cancel" in view
    print("ok")

if __name__ == "__main__":
    sys.exit(main())
