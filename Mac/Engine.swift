import Foundation

/// speakd.py runs inside the app, on a thread of its own, so the models' memory is the app's
/// and there is one process to look at. The app still talks to it over HTTP, as `speak` does.
enum Engine {
  static let log = NSHomeDirectory() + "/Library/Logs/speakd.log"

  /// Catches what would end the interpreter: Python's own handling of `sys.exit` exits the process, the app included.
  private static let wrapper = """
    import runpy, sys, traceback
    script = sys.argv[1]
    sys.argv = [script]
    sys.path.insert(0, script.rpartition("/")[0])
    print(f"speakd: in Speakd.app, python {sys.executable}", file=sys.stderr, flush=True)
    try:
        runpy.run_path(script, run_name="__main__")
    except BaseException:
        traceback.print_exc()
    """

  /// Starts Python on the bundled speakd.py. Returns why it could not, or nil; `stopped` runs if it ends later.
  static func start(stopped: @escaping @Sendable () -> Void) -> String? {
    guard let script = Bundle.main.path(forResource: "speakd", ofType: "py") else { return "speakd.py is not in the app." }
    let home = ((Bundle.main.object(forInfoDictionaryKey: "CaramelHome") as? String ?? "") as NSString).expandingTildeInPath
    guard !home.isEmpty else { return "CARAMEL_HOME is not set: see Config/Local.xcconfig.example." }
    let venv = home + "/.venv"
    guard let cfg = try? String(contentsOfFile: venv + "/pyvenv.cfg", encoding: .utf8),
          let line = cfg.split(separator: "\n").first(where: { $0.hasPrefix("home") }),
          let bin = line.split(separator: "=", maxSplits: 1).last?.trimmingCharacters(in: .whitespaces)
    else { return "No Caramel-2 venv at \(venv)." }
    // ponytail: the layout of uv's and python-build-standalone's Pythons (bin/ beside lib/libpython3.x.dylib);
    // a framework Python keeps its library elsewhere and needs a second place to look.
    let lib = (bin as NSString).deletingLastPathComponent + "/lib"
    guard let name = (try? FileManager.default.contentsOfDirectory(atPath: lib))?
      .filter({ $0.hasPrefix("libpython3.") && $0.hasSuffix(".dylib") }).sorted().last
    else { return "No libpython3 in \(lib)." }

    setenv("CARAMEL_HOME", home, 1)
    setenv("__PYVENV_LAUNCHER__", venv + "/bin/python", 1)   // makes Python take the venv, though the executable is the app
    setenv("PYTHONDONTWRITEBYTECODE", "1", 1)                // a __pycache__ in the bundle would break its signature
    freopen(log, "a", stderr)                                // the daemon logs to stderr, which an app does not have

    guard let handle = dlopen(lib + "/" + name, RTLD_NOW | RTLD_GLOBAL), let symbol = dlsym(handle, "Py_BytesMain")
    else { return String(cString: dlerror()) }
    typealias Main = @convention(c) (Int32, UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>) -> Int32
    let main = unsafeBitCast(symbol, to: Main.self)
    let thread = Thread {
      var argv: [UnsafeMutablePointer<CChar>?] = ["Speakd", "-c", wrapper, script].map { strdup($0) } + [nil]
      _ = main(4, &argv)
      stopped()
    }
    thread.name = "speakd.py"
    thread.stackSize = 16 << 20   // a secondary thread gets 512 KB, too little for Python's imports
    thread.start()
    return nil
  }

  /// Why the daemon ended, as far as its log says.
  static func lastLogLine() -> String {
    let lines = (try? String(contentsOfFile: log, encoding: .utf8))?.split(separator: "\n") ?? []
    return "The speech engine stopped: \(lines.last ?? "see \(log)")"
  }
}
