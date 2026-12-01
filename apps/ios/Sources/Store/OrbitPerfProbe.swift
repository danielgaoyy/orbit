#if DEBUG
import Foundation
import QuartzCore
import UIKit

final class OrbitPerfProbe {
    static let shared = OrbitPerfProbe()

    private let stateLock = NSLock()
    private let writeQueue = DispatchQueue(label: "dev.orbit.ios.perfprobe.write", qos: .utility)
    private let watchdogQueue = DispatchQueue(label: "dev.orbit.ios.perfprobe.watchdog", qos: .userInitiated)

    private var enabled = false
    private var fileHandle: FileHandle?
    private var startUptimeNs: UInt64 = DispatchTime.now().uptimeNanoseconds

    private var watchdogTimer: DispatchSourceTimer?
    private var pendingPingStartNs: UInt64 = 0
    private var lastInFlightLogNs: UInt64 = 0
    private var isSuspendedInBackground = false
    private var watchdogGeneration: UInt64 = 0
    private var lifecycleObservers: [NSObjectProtocol] = []

    private var displayLink: CADisplayLink?
    private var lastFrameTimestamp: CFTimeInterval = 0
    private var frameCountWindow: Int = 0
    private var droppedFramesWindow: Int = 0
    private var maxFrameMsWindow: Double = 0
    private var windowStartTimestamp: CFTimeInterval = 0

    private init() {}

    var isEnabled: Bool {
        stateLock.lock()
        let val = enabled
        stateLock.unlock()
        return val
    }

    func configure(outputPath: String) {
        let trimmed = outputPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        let url = URL(fileURLWithPath: trimmed)
        let dir = url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: url.path, contents: Data(), attributes: nil)

        guard let handle = try? FileHandle(forWritingTo: url) else {
            return
        }
        try? handle.truncate(atOffset: 0)

        stateLock.lock()
        fileHandle = handle
        startUptimeNs = DispatchTime.now().uptimeNanoseconds
        pendingPingStartNs = 0
        lastInFlightLogNs = 0
        isSuspendedInBackground = false
        enabled = true
        stateLock.unlock()

        installLifecycleObservers()
        record(event: "probe_started", detail: ["path": url.path])
        startWatchdog()
        startDisplayLinkIfNeeded()
    }

    private func installLifecycleObservers() {
        for observer in lifecycleObservers {
            NotificationCenter.default.removeObserver(observer)
        }
        lifecycleObservers.removeAll()

        let bgObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            self.stateLock.lock()
            self.watchdogGeneration &+= 1
            self.isSuspendedInBackground = true
            self.pendingPingStartNs = 0
            self.lastInFlightLogNs = 0
            self.stateLock.unlock()
            self.watchdogTimer?.cancel()
            self.watchdogTimer = nil
            self.displayLink?.invalidate()
            self.displayLink = nil
            self.lastFrameTimestamp = 0
            self.windowStartTimestamp = 0
        }

        let fgObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.willEnterForegroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            self.stateLock.lock()
            guard self.isSuspendedInBackground else {
                self.stateLock.unlock()
                return
            }
            self.isSuspendedInBackground = false
            self.pendingPingStartNs = 0
            self.lastInFlightLogNs = 0
            let active = self.enabled
            self.stateLock.unlock()
            guard active else { return }
            self.startWatchdog()
            self.startDisplayLinkIfNeeded()
        }

        lifecycleObservers = [bgObserver, fgObserver]
    }

    func record(event: String, detail: [String: Any] = [:]) {
        stateLock.lock()
        guard enabled, let handle = fileHandle else {
            stateLock.unlock()
            return
        }
        let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds &- startUptimeNs) / 1_000_000.0
        stateLock.unlock()

        var payload = detail
        payload["event"] = event
        payload["t_ms"] = (elapsedMs * 100.0).rounded() / 100.0
        payload["main_thread"] = Thread.isMainThread

        guard JSONSerialization.isValidJSONObject(payload),
              var data = try? JSONSerialization.data(withJSONObject: payload, options: []) else {
            return
        }
        data.append(0x0A) // newline

        writeQueue.async {
            self.stateLock.lock()
            let activeHandle = self.fileHandle
            self.stateLock.unlock()
            activeHandle?.write(data)
        }
    }

    func measureFFI<T>(_ label: String, _ work: () -> T) -> T {
        guard isEnabled, Thread.isMainThread else {
            return work()
        }
        let t0 = DispatchTime.now().uptimeNanoseconds
        let result = work()
        let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds &- t0) / 1_000_000.0
        record(event: "main_thread_ffi", detail: [
            "label": label,
            "duration_ms": (elapsedMs * 100.0).rounded() / 100.0
        ])
        return result
    }

    private func startWatchdog() {
        watchdogTimer?.cancel()
        stateLock.lock()
        watchdogGeneration &+= 1
        stateLock.unlock()
        let timer = DispatchSource.makeTimerSource(queue: watchdogQueue)
        timer.schedule(deadline: .now() + .milliseconds(25), repeating: .milliseconds(25))
        timer.setEventHandler { [weak self] in
            self?.tickWatchdog()
        }
        watchdogTimer = timer
        timer.resume()
    }

    private func tickWatchdog() {
        let nowNs = DispatchTime.now().uptimeNanoseconds
        stateLock.lock()
        guard enabled, !isSuspendedInBackground else {
            stateLock.unlock()
            return
        }
        if pendingPingStartNs != 0 {
            let inFlightMs = Double(nowNs &- pendingPingStartNs) / 1_000_000.0
            let sinceLastLogMs = Double(nowNs &- lastInFlightLogNs) / 1_000_000.0
            if inFlightMs >= 500.0 && sinceLastLogMs >= 500.0 {
                lastInFlightLogNs = nowNs
                stateLock.unlock()
                record(event: "in_flight_stall", detail: [
                    "stalled_ms": (inFlightMs * 100.0).rounded() / 100.0
                ])
                return
            }
            stateLock.unlock()
            return
        }

        let scheduledNs = nowNs
        let generation = watchdogGeneration
        pendingPingStartNs = scheduledNs
        stateLock.unlock()

        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let execNs = DispatchTime.now().uptimeNanoseconds
            self.stateLock.lock()
            let shouldRecord = self.watchdogGeneration == generation && self.enabled && !self.isSuspendedInBackground
            if shouldRecord {
                self.pendingPingStartNs = 0
                self.lastInFlightLogNs = 0
            }
            self.stateLock.unlock()

            guard shouldRecord else { return }
            let delayMs = Double(execNs &- scheduledNs) / 1_000_000.0
            let roundedMs = (delayMs * 100.0).rounded() / 100.0
            if delayMs >= 1000.0 {
                self.record(event: "freeze", detail: ["duration_ms": roundedMs])
            } else if delayMs >= 250.0 {
                self.record(event: "hang", detail: ["duration_ms": roundedMs])
            } else if delayMs >= 60.0 {
                self.record(event: "hitch", detail: ["duration_ms": roundedMs])
            }
        }
    }

    private func startDisplayLinkIfNeeded() {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.isEnabled else { return }
            self.displayLink?.invalidate()
            let link = CADisplayLink(target: self, selector: #selector(self.onDisplayLinkTick(_:)))
            link.add(to: .main, forMode: .common)
            self.lastFrameTimestamp = 0
            self.windowStartTimestamp = 0
            self.frameCountWindow = 0
            self.droppedFramesWindow = 0
            self.maxFrameMsWindow = 0
            self.displayLink = link
        }
    }

    @objc private func onDisplayLinkTick(_ link: CADisplayLink) {
        let ts = link.timestamp
        if lastFrameTimestamp == 0 {
            lastFrameTimestamp = ts
            windowStartTimestamp = ts
            return
        }
        let dtMs = (ts - lastFrameTimestamp) * 1000.0
        lastFrameTimestamp = ts
        frameCountWindow += 1
        if dtMs > maxFrameMsWindow {
            maxFrameMsWindow = dtMs
        }
        if dtMs > 22.0 {
            droppedFramesWindow += 1
        }
        if ts - windowStartTimestamp >= 1.0 {
            let elapsedSec = max(0.001, ts - windowStartTimestamp)
            let fps = Double(frameCountWindow) / elapsedSec
            let dropped = droppedFramesWindow
            let maxMs = (maxFrameMsWindow * 100.0).rounded() / 100.0
            let frames = frameCountWindow
            windowStartTimestamp = ts
            frameCountWindow = 0
            droppedFramesWindow = 0
            maxFrameMsWindow = 0
            if dropped > 0 || maxMs > 22.0 {
                record(event: "frame_summary", detail: [
                    "frames": frames,
                    "fps": (fps * 10.0).rounded() / 10.0,
                    "dropped_frames": dropped,
                    "max_frame_ms": maxMs
                ])
            }
        }
    }
}
#endif
