import Darwin

/// DIAGNOSTIC (issue #40), not for merge: on a fatal hardware signal, print
/// the faulting instruction's image and symbol plus a backtrace to stderr,
/// then let the default action run. The Intel CI runner gives us no crash
/// report, only "Floating point exception: 8".
enum CrashTrace {
    nonisolated(unsafe) private static var installed = false

    static func install() {
        guard !installed else { return }
        installed = true
        for sig in [SIGFPE, SIGILL, SIGSEGV, SIGBUS, SIGTRAP] {
            var action = sigaction()
            action.__sigaction_u.__sa_sigaction = { sig, info, context in
                CrashTrace.report(sig, info, context)
            }
            // SA_RESETHAND: returning re-executes the faulting instruction with
            // the default action, so the process still dies with the original
            // signal and exit status.
            action.sa_flags = SA_SIGINFO | SA_RESETHAND
            sigaction(sig, &action, nil)
        }
    }

    private static func write(_ s: String) {
        _ = s.withCString { Darwin.write(STDERR_FILENO, $0, strlen($0)) }
    }

    private static func describe(_ address: UInt) -> String {
        var info = Dl_info()
        guard address != 0,
              dladdr(UnsafeRawPointer(bitPattern: address), &info) != 0
        else { return String(address, radix: 16) }
        let image = info.dli_fname.map { String(cString: $0) } ?? "?"
        let symbol = info.dli_sname.map { String(cString: $0) } ?? "?"
        let base = UInt(bitPattern: info.dli_saddr)
        return "0x\(String(address, radix: 16)) \(symbol)+\(base == 0 ? 0 : address &- base) in \(image)"
    }

    private static func report(
        _ sig: Int32,
        _ info: UnsafeMutablePointer<__siginfo>?,
        _ context: UnsafeMutableRawPointer?
    ) {
        write("\n=== quill crash trace: signal \(sig) si_code \(info?.pointee.si_code ?? -1)\n")
        if let context {
            let mc = context.assumingMemoryBound(to: ucontext_t.self).pointee.uc_mcontext
            if let mc {
                #if arch(x86_64)
                let ss = mc.pointee.__ss
                write("pc: \(describe(UInt(ss.__rip)))\n")
                write("rax=\(String(ss.__rax, radix: 16)) rcx=\(String(ss.__rcx, radix: 16)) rdx=\(String(ss.__rdx, radix: 16)) rsi=\(String(ss.__rsi, radix: 16)) rdi=\(String(ss.__rdi, radix: 16)) r8=\(String(ss.__r8, radix: 16)) r9=\(String(ss.__r9, radix: 16))\n")
                #elseif arch(arm64)
                write("pc: \(describe(UInt(mc.pointee.__ss.__pc)))\n")
                #endif
            }
        }
        var frames = [UnsafeMutableRawPointer?](repeating: nil, count: 64)
        let n = backtrace(&frames, 64)
        for i in 0..<Int(n) {
            write("  #\(i) \(describe(UInt(bitPattern: frames[i])))\n")
        }
        write("=== end crash trace\n")
    }
}
