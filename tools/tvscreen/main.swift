// tvscreen: standalone macOS virtual TV display CLI (companion to Sunshine TV's automatic stream-managed display).
// Supports 4K Retina HiDPI (3840x2160 @ 2x 1080p UI, default), 1440p, 1080p, custom WxH, 24-120 Hz, HDR10, and
// crash-safe MacBook backlight blanking — without ever killing or restarting Sunshine.app.
import AppKit
import CoreGraphics
import Darwin

let pidFile = NSHomeDirectory() + "/Library/Caches/tvscreen.pid"
let logFile = NSHomeDirectory() + "/Library/Logs/tvscreen.log"
let brightnessStateFile = NSHomeDirectory() + "/Library/Caches/sunshine-tv-brightness.state"

struct Options {
  var command: String = ""
  var pixelWidth: UInt32 = 3840
  var pixelHeight: UInt32 = 2160
  var refreshRate: Double = 60.0
  var scaleMode: String = "auto"  // "auto", "hidpi", "native"
  var hdr: Bool = false
  var blankBuiltin: Bool = false
}

func usage() -> String {
  return """
    usage: tvscreen <on|off|status|run> [options]

    commands:
      on        Start background virtual TV display and make it main display (0, 0)
      off       Stop background virtual TV display and restore physical MacBook display
      status    Print current virtual TV display status and active main display geometry
      run       Run virtual TV display in the foreground until Ctrl-C / SIGTERM

    options:
      --4k              3840x2160 framebuffer (default; 1920x1080 2x Retina UI in auto mode)
      --1440p           2560x1440 framebuffer
      --1080p           1920x1080 framebuffer
      --res <WxH>       Custom even pixel resolution (e.g. 3840x2160, 3440x1440)
      --fps <Hz>        Refresh rate in Hz (default: 60, supports 120, 59.94, 30, 24, 23.976)
      --hidpi           Force 2x Retina HiDPI UI scaling (logical = W/2 x H/2)
      --native          Force 1x native UI scaling (logical = W x H)
      --hdr             Enable Rec.2020 PQ HDR10 transfer function (macOS 15+)
      --blank           Dim built-in MacBook display backlight to 0 while active
      --no-blank        Keep built-in MacBook display backlight unchanged (default)
      -h, --help        Show this help message
    """
}

func die(_ msg: String) -> Never {
  FileHandle.standardError.write("tvscreen: \(msg)\n".data(using: .utf8)!)
  exit(1)
}

func parseArgs(_ rawArgs: [String]) -> Options {
  var opts = Options()
  var i = 0
  while i < rawArgs.count {
    let arg = rawArgs[i]
    switch arg {
    case "-h", "--help", "help":
      print(usage())
      exit(0)
    case "on", "off", "status", "run":
      if opts.command.isEmpty {
        opts.command = arg
      } else {
        die("unexpected extra command '\(arg)'")
      }
    case "--4k":
      opts.pixelWidth = 3840
      opts.pixelHeight = 2160
    case "--1440p":
      opts.pixelWidth = 2560
      opts.pixelHeight = 1440
    case "--1080p":
      opts.pixelWidth = 1920
      opts.pixelHeight = 1080
    case "--res":
      i += 1
      guard i < rawArgs.count else { die("--res requires WIDTHxHEIGHT") }
      let parts = rawArgs[i].lowercased().split(separator: "x")
      guard parts.count == 2, let w = UInt32(parts[0]), let h = UInt32(parts[1]),
        w >= 640, h >= 360, w % 2 == 0, h % 2 == 0
      else {
        die("invalid resolution '\(rawArgs[i])' (expected even WIDTHxHEIGHT >= 640x360)")
      }
      opts.pixelWidth = w
      opts.pixelHeight = h
    case "--fps":
      i += 1
      guard i < rawArgs.count, let hz = Double(rawArgs[i]), hz >= 23.0, hz <= 240.0 else {
        die("--fps requires a refresh rate between 23 and 240 Hz")
      }
      opts.refreshRate = hz
    case "--hidpi":
      opts.scaleMode = "hidpi"
    case "--native":
      opts.scaleMode = "native"
    case "--hdr":
      opts.hdr = true
    case "--blank":
      opts.blankBuiltin = true
    case "--no-blank":
      opts.blankBuiltin = false
    default:
      die("unknown argument '\(arg)'\n\(usage())")
    }
    i += 1
  }
  if opts.command.isEmpty {
    die("missing command\n\(usage())")
  }
  return opts
}

typealias DSGetBrightnessFn = @convention(c) (CGDirectDisplayID, UnsafeMutablePointer<Float>) -> Int32
typealias DSSetBrightnessFn = @convention(c) (CGDirectDisplayID, Float) -> Int32

final class BacklightGuard {
  private var getBrightness: DSGetBrightnessFn?
  private var setBrightness: DSSetBrightnessFn?
  private var dimmedDisplay: CGDirectDisplayID = 0
  private var savedBrightness: Float = 0.5
  private var active = false

  init() {
    if let handle = dlopen("/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices", RTLD_LAZY) {
      if let g = dlsym(handle, "DisplayServicesGetBrightness") {
        getBrightness = unsafeBitCast(g, to: DSGetBrightnessFn.self)
      }
      if let s = dlsym(handle, "DisplayServicesSetBrightness") {
        setBrightness = unsafeBitCast(s, to: DSSetBrightnessFn.self)
      }
    }
  }

  func blankIfPossible() {
    guard !active, let getB = getBrightness, let setB = setBrightness else { return }
    let displays = onlineDisplays()
    guard displays.count >= 2, let builtin = displays.first(where: { CGDisplayIsBuiltin($0) != 0 }) else { return }
    var current: Float = 0
    guard getB(builtin, &current) == 0, current > 0.01 else { return }
    try? "\(builtin) \(current)\n".write(toFile: brightnessStateFile, atomically: true, encoding: .utf8)
    if setB(builtin, 0.0) == 0 {
      dimmedDisplay = builtin
      savedBrightness = current
      active = true
    } else {
      try? FileManager.default.removeItem(atPath: brightnessStateFile)
    }
  }

  func restore() {
    if active, let setB = setBrightness, dimmedDisplay != 0 {
      _ = setB(dimmedDisplay, max(0.05, min(1.0, savedBrightness)))
      active = false
      dimmedDisplay = 0
      try? FileManager.default.removeItem(atPath: brightnessStateFile)
      return
    }
    if let text = try? String(contentsOfFile: brightnessStateFile, encoding: .utf8) {
      let parts = text.split(whereSeparator: { $0.isWhitespace })
      if parts.count >= 2, let id = UInt32(parts[0]), let b = Float(parts[1]),
        let getB = getBrightness, let setB = setBrightness
      {
        var cur: Float = 1.0
        if getB(id, &cur) == 0, cur <= 0.01 {
          _ = setB(id, max(0.1, min(1.0, b)))
        }
      }
      try? FileManager.default.removeItem(atPath: brightnessStateFile)
    }
  }
}

func onlineDisplays() -> [CGDirectDisplayID] {
  var ids = [CGDirectDisplayID](repeating: 0, count: 32)
  var n: UInt32 = 0
  guard CGGetOnlineDisplayList(32, &ids, &n) == .success else { die("CGGetOnlineDisplayList failed") }
  return Array(ids.prefix(Int(n)))
}

func runningPID() -> pid_t? {
  guard let s = try? String(contentsOfFile: pidFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
    let pid = pid_t(s), pid > 0, kill(pid, 0) == 0
  else {
    return nil
  }
  var path = [CChar](repeating: 0, count: Int(MAXPATHLEN))
  guard proc_pidpath(pid, &path, UInt32(path.count)) > 0 else { return nil }
  let runningName = URL(fileURLWithPath: String(cString: path)).lastPathComponent
  return runningName == "tvscreen" ? pid : nil
}

func waitForExit(_ pid: pid_t, timeout: TimeInterval) {
  let deadline = Date().addingTimeInterval(timeout)
  while kill(pid, 0) == 0 {
    if Date() > deadline { die("tvscreen (pid \(pid)) did not exit within \(Int(timeout)) s") }
    Thread.sleep(forTimeInterval: 0.05)
  }
}

func makeMode(width: UInt32, height: UInt32, refreshRate: Double, hdr: Bool) -> CGVirtualDisplayMode {
  let sel = #selector(CGVirtualDisplayMode.init(width:height:refreshRate:transferFunction:))
  if hdr && CGVirtualDisplayMode.instancesRespond(to: sel) {
    return CGVirtualDisplayMode(width: width, height: height, refreshRate: refreshRate, transferFunction: 1)
  }
  return CGVirtualDisplayMode(width: width, height: height, refreshRate: refreshRate)
}

func selectDisplayMode(
  displayID: CGDirectDisplayID,
  logicalW: UInt32,
  logicalH: UInt32,
  pixelW: UInt32,
  pixelH: UInt32,
  refreshHz: Double
) -> CGDisplayMode? {
  let opts = [kCGDisplayShowDuplicateLowResolutionModes as String: true] as CFDictionary
  guard let modes = CGDisplayCopyAllDisplayModes(displayID, opts) as? [CGDisplayMode] else { return nil }
  var best: CGDisplayMode?
  var bestDiff = Double.greatestFiniteMagnitude
  for m in modes {
    if UInt32(m.width) == logicalW && UInt32(m.height) == logicalH
      && UInt32(m.pixelWidth) == pixelW && UInt32(m.pixelHeight) == pixelH
    {
      let diff = m.refreshRate > 0 ? abs(m.refreshRate - refreshHz) : 1e6
      if diff < bestDiff {
        best = m
        bestDiff = diff
      }
    }
  }
  return best
}

func runForeground(_ opts: Options) -> Never {
  if let pid = runningPID() { die("already running (pid \(pid))") }
  CGDisplayRegisterReconfigurationCallback({ _, _, _ in }, nil)

  let canHalve = opts.pixelWidth % 2 == 0 && opts.pixelHeight % 2 == 0
    && opts.pixelWidth / 2 >= 960 && opts.pixelHeight / 2 >= 540
  let useHiDPI: Bool
  switch opts.scaleMode {
  case "hidpi": useHiDPI = canHalve
  case "native": useHiDPI = false
  default: useHiDPI = canHalve && opts.pixelWidth >= 3200
  }
  let logicalW = useHiDPI ? opts.pixelWidth / 2 : opts.pixelWidth
  let logicalH = useHiDPI ? opts.pixelHeight / 2 : opts.pixelHeight

  let desc = CGVirtualDisplayDescriptor()
  desc.queue = DispatchQueue.main
  desc.name = "Sunshine TV"
  desc.maxPixelsWide = opts.pixelWidth
  desc.maxPixelsHigh = opts.pixelHeight
  desc.sizeInMillimeters = CGSize(width: 597, height: 336)
  desc.vendorID = 0x7476
  desc.productID = 0x5456
  desc.serialNum = 0x5354_5602
  if opts.hdr {
    desc.redPrimary = CGPoint(x: 0.708, y: 0.292)
    desc.greenPrimary = CGPoint(x: 0.170, y: 0.797)
    desc.bluePrimary = CGPoint(x: 0.131, y: 0.046)
  } else {
    desc.redPrimary = CGPoint(x: 0.640, y: 0.330)
    desc.greenPrimary = CGPoint(x: 0.300, y: 0.600)
    desc.bluePrimary = CGPoint(x: 0.150, y: 0.060)
  }
  desc.whitePoint = CGPoint(x: 0.3127, y: 0.3290)
  desc.terminationHandler = { _, _ in exit(0) }

  guard let display = CGVirtualDisplay(descriptor: desc) else { die("CGVirtualDisplay init failed") }

  var rates: [Double] = [opts.refreshRate]
  for r in [60.0, 59.94, 120.0, 30.0, 24.0, 23.976] where !rates.contains(where: { abs($0 - r) < 0.02 }) {
    rates.append(r)
  }
  var modes: [CGVirtualDisplayMode] = []
  for r in rates {
    modes.append(makeMode(width: logicalW, height: logicalH, refreshRate: r, hdr: opts.hdr))
    if useHiDPI {
      modes.append(makeMode(width: opts.pixelWidth, height: opts.pixelHeight, refreshRate: r, hdr: opts.hdr))
    }
  }

  let settings = CGVirtualDisplaySettings()
  settings.hiDPI = useHiDPI ? 1 : 0
  settings.modes = modes
  guard display.apply(settings) else { die("applySettings failed") }

  let vid = display.displayID
  guard vid != 0 else { die("virtual display got no display ID") }

  let oldMain = CGMainDisplayID()
  let deadline = Date().addingTimeInterval(15)
  while !onlineDisplays().contains(vid) {
    if Date() > deadline { die("virtual display \(vid) never came online") }
    RunLoop.main.run(until: Date().addingTimeInterval(0.05))
  }

  var cfg: CGDisplayConfigRef?
  guard CGBeginDisplayConfiguration(&cfg) == .success else { die("CGBeginDisplayConfiguration failed") }
  if let targetMode = selectDisplayMode(
    displayID: vid,
    logicalW: logicalW,
    logicalH: logicalH,
    pixelW: opts.pixelWidth,
    pixelH: opts.pixelHeight,
    refreshHz: opts.refreshRate
  ) {
    CGConfigureDisplayWithDisplayMode(cfg, vid, targetMode, nil)
  }
  CGConfigureDisplayOrigin(cfg, vid, 0, 0)
  if oldMain != 0 && oldMain != vid {
    CGConfigureDisplayOrigin(cfg, oldMain, Int32(logicalW), 0)
  }
  guard CGCompleteDisplayConfiguration(cfg, .forSession) == .success else {
    die("could not configure virtual TV display as main")
  }

  let backlight = BacklightGuard()
  if opts.blankBuiltin {
    backlight.blankIfPossible()
  }

  try? FileManager.default.createDirectory(
    at: URL(fileURLWithPath: pidFile).deletingLastPathComponent(),
    withIntermediateDirectories: true
  )
  try! "\(getpid())".write(toFile: pidFile, atomically: true, encoding: .utf8)
  print(
    "tvscreen: display \(vid) \(opts.pixelWidth)x\(opts.pixelHeight) (\(logicalW)x\(logicalH)\(useHiDPI ? " @ 2x HiDPI" : "")) @ \(opts.refreshRate) Hz\(opts.hdr ? " [HDR10]" : "") is main (pid \(getpid()))"
  )

  var sources: [DispatchSourceSignal] = []
  for sig in [SIGINT, SIGTERM] {
    signal(sig, SIG_IGN)
    let src = DispatchSource.makeSignalSource(signal: sig, queue: .main)
    src.setEventHandler {
      backlight.restore()
      try? FileManager.default.removeItem(atPath: pidFile)
      withExtendedLifetime(display) {}
      exit(0)
    }
    src.resume()
    sources.append(src)
  }
  withExtendedLifetime(sources) { dispatchMain() }
}

func startDaemon(_ rawArgs: [String]) {
  if let pid = runningPID() { die("already running (pid \(pid))") }
  var childArgs = ["run"]
  for a in rawArgs where a != "on" {
    childArgs.append(a)
  }

  try? FileManager.default.createDirectory(
    at: URL(fileURLWithPath: logFile).deletingLastPathComponent(),
    withIntermediateDirectories: true
  )
  FileManager.default.createFile(atPath: logFile, contents: nil)
  let logHandle = FileHandle(forWritingAtPath: logFile)

  let proc = Process()
  proc.executableURL = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
  proc.arguments = childArgs
  proc.standardInput = FileHandle.nullDevice
  proc.standardOutput = logHandle ?? FileHandle.nullDevice
  proc.standardError = logHandle ?? FileHandle.nullDevice
  do { try proc.run() } catch { die("failed to spawn daemon: \(error)") }

  let deadline = Date().addingTimeInterval(20)
  while runningPID() == nil {
    if !proc.isRunning {
      let err = (try? String(contentsOfFile: logFile, encoding: .utf8)) ?? ""
      die("daemon exited (\(proc.terminationStatus)): \(err)")
    }
    if Date() > deadline { die("timed out waiting for virtual TV display") }
    Thread.sleep(forTimeInterval: 0.05)
  }
  printStatus()
}

func stopDaemon() {
  let backlight = BacklightGuard()
  guard let pid = runningPID() else {
    backlight.restore()
    die("not running")
  }
  kill(pid, SIGTERM)
  waitForExit(pid, timeout: 5)
  backlight.restore()
  try? FileManager.default.removeItem(atPath: pidFile)
  printStatus()
}

func printStatus() {
  let main = CGMainDisplayID()
  let mode = CGDisplayCopyDisplayMode(main)
  let pw = mode.map { $0.pixelWidth } ?? CGDisplayPixelsWide(main)
  let ph = mode.map { $0.pixelHeight } ?? CGDisplayPixelsHigh(main)
  let lw = mode.map { $0.width } ?? pw
  let lh = mode.map { $0.height } ?? ph
  let hz = mode.map { $0.refreshRate } ?? 0.0
  let isVirtual = CGDisplayVendorNumber(main) == 0x7476
  if let pid = runningPID() {
    print("on (pid \(pid)) — main display \(main)\(isVirtual ? " [Sunshine TV]" : ""): \(pw)x\(ph) (\(lw)x\(lh) pts) @ \(hz) Hz")
  } else {
    print("off — main display \(main)\(isVirtual ? " [Sunshine TV]" : ""): \(pw)x\(ph) (\(lw)x\(lh) pts) @ \(hz) Hz")
  }
}

let rawArgs = Array(CommandLine.arguments.dropFirst())
let opts = parseArgs(rawArgs)
switch opts.command {
case "run": runForeground(opts)
case "on": startDaemon(rawArgs)
case "off": stopDaemon()
case "status": printStatus()
default: die(usage())
}
