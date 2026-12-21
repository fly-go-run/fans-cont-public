import FanCore
import Foundation
import os

// fanhelperd: root LaunchDaemon, started on demand by launchd when a client connects.
// All policy lives in HelperCore; this file only wires it to XPC, timers, signals and power events.

let logger = Logger(subsystem: Identity.bundleID, category: "helper")
let queue = DispatchQueue(label: "\(Identity.helperID).core")
/// Power notifications arrive here, not on `queue`: a long request ahead of them (an unlock can block `queue`
/// for 10 s) must not delay the answer that lets the system sleep.
let powerQueue = DispatchQueue(label: "\(Identity.helperID).power")

/// Exit after this long with no lease and no requests; launchd restarts us on the next connection.
let idleExit: TimeInterval = 60
/// How long the answer to "going to sleep" may wait for the fans to be handed back. Normally milliseconds.
/// If `queue` is busy longer than this, sleep goes ahead and the release follows (see HelperCore.didWake).
let sleepAnswerTimeout: TimeInterval = 3

final class Host: NSObject, NSXPCListenerDelegate, FanHelperXPC, @unchecked Sendable {
  // Everything below is touched only on `queue`.
  private let core: HelperCore
  private var timer: DispatchSourceTimer?
  private var signalSources: [DispatchSourceSignal] = []
  private var powerObserver: SystemPowerObserver?

  init(core: HelperCore) {
    self.core = core
  }

  func start() {
    queue.sync {
      core.start()
    }

    let timer = DispatchSource.makeTimerSource(queue: queue)
    timer.schedule(deadline: .now() + 1, repeating: 1)
    timer.setEventHandler { [unowned self] in
      core.tick()
      if !core.isHoldingFans, !core.hasPendingWork, Date().timeIntervalSince(core.lastActivity) > idleExit {
        logger.info("idle, exiting")
        exit(0)
      }
    }
    timer.resume()
    self.timer = timer

    for sig in [SIGTERM, SIGINT, SIGHUP] {
      signal(sig, SIG_IGN)
      let source = DispatchSource.makeSignalSource(signal: sig, queue: queue)
      source.setEventHandler { [unowned self] in
        logger.info("signal \(sig), releasing and exiting")
        core.terminate()
        exit(0)
      }
      source.resume()
      signalSources.append(source)
    }

    registerForSleep()
  }

  // MARK: XPC

  func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
    // The listener's code-signing requirement already rejected anything not signed by us.
    connection.exportedInterface = NSXPCInterface(with: FanHelperXPC.self)
    connection.exportedObject = self
    connection.resume()
    return true
  }

  func send(_ request: Data, reply: @escaping @Sendable (Data) -> Void) {
    queue.async { [self] in
      let response: HelperResponse
      var shutdown = false
      do {
        let decoded = try IPCCoding.decoder().decode(HelperRequest.self, from: request)
        response = core.handle(decoded)
        shutdown = decoded.op == .shutdown
      } catch {
        response = core.handle(HelperRequest(op: .status)).withError("Bad request: \(error.localizedDescription)")
      }
      reply((try? IPCCoding.encoder().encode(response)) ?? Data())
      if shutdown {
        logger.info("shutdown requested")
        queue.asyncAfter(deadline: .now() + 0.2) { exit(0) }
      }
    }
  }

  // MARK: Sleep

  /// SystemPowerObserver delivers on `powerQueue` and answers every sleep request itself right after the
  /// handler returns. Releasing the fans has to run on `queue` (the SMC and the lease belong to it), so the
  /// handler hands it over and waits for it, but at most `sleepAnswerTimeout`: the worst case for the
  /// answer is that long, never "however long the queue is busy". Closing the lid, the menu and idle sleep
  /// all come through the same notification.
  private func registerForSleep() {
    let observer = SystemPowerObserver(queue: powerQueue) { [unowned self] message in
      switch message {
      case .willSleep:
        let done = DispatchSemaphore(value: 0)
        queue.async { [self] in
          core.willSleep()
          done.signal()
        }
        if done.wait(timeout: .now() + sleepAnswerTimeout) == .timedOut {
          logger.error("queue busy; answering the sleep request before the fans were released")
        }
      case .didWake:
        queue.async { [self] in core.didWake() }
      case .canSleep:
        break
      }
    }
    guard observer.start() else {
      logger.error("IORegisterForSystemPower failed; fans will not be released before sleep")
      return
    }
    powerObserver = observer
  }
}

extension HelperResponse {
  func withError(_ message: String) -> HelperResponse {
    HelperResponse(
      ok: false,
      error: message,
      lease: lease,
      cooldownUntil: cooldownUntil,
      lastRelease: lastRelease,
      hotLimit: hotLimit,
      version: version
    )
  }
}

guard getuid() == 0 else {
  FileHandle.standardError.write(Data("fanhelperd must run as root (it is started by launchd).\n".utf8))
  exit(1)
}

let smc: SMC
do {
  smc = try SMC()
} catch {
  logger.fault("cannot open SMC: \(error.localizedDescription, privacy: .public)")
  exit(1)
}

let core = HelperCore(
  hardware: SMCFanHardware(smc: smc),
  marker: FileLeaseMarker(url: URL(fileURLWithPath: "/Library/Application Support/FansCont/helper-lease.json")),
  log: { logger.notice("\($0, privacy: .public)") }
)
let host = Host(core: core)
host.start()

let listener = NSXPCListener(machServiceName: Identity.helperMachService)
listener.setConnectionCodeSigningRequirement(Identity.clientRequirement)
listener.delegate = host
listener.resume()
logger.info("fanhelperd \(HelperCore.version, privacy: .public) listening")

dispatchMain()
