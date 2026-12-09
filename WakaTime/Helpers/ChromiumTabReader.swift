import Cocoa

// Reads the active tab of a Chromium browser's front window through its AppleScript dictionary. Accessibility
// often finds no address field in Helium, so most of its heartbeats used to carry no site at all (WAKA-117).
// The read runs on the watcher's queue, only for the frontmost app on an activity tick, the same cadence as the
// Accessibility read it replaces. Each Apple Event has a short timeout, and a timeout or a denied permission
// stops further events for a while, so a hung browser or a refused permission falls straight back to
// Accessibility instead of holding up every tick.
final class ChromiumTabReader {
    enum Result: Equatable {
        // The active tab's address without its http(s) scheme, the shape Accessibility reads from the address bar.
        case url(String)
        // The front window is incognito: nothing may be recorded for it.
        case incognito
        // No answer from Apple Events: the caller falls back to Accessibility.
        case unavailable
    }

    enum Property {
        case frontWindowMode
        case activeTabURL
    }

    enum Reply: Equatable {
        case value(String?)
        case error(OSStatus)
    }

    // Helium is the browser Accessibility fails on. Chrome and Brave share the dictionary, but Accessibility
    // reads them well, and adding them would show their users a new permission prompt for no gain.
    static let scriptableApps: Set<MonitoredApp> = [.helium]

    static let eventTimeout: TimeInterval = 0.5
    // Checking the permission does not prompt, but a denied app is still left alone for a while.
    static let deniedBackoff: TimeInterval = 600
    static let timeoutBackoff: TimeInterval = 30

    static let shared = ChromiumTabReader()

    private let lock = NSLock()
    private let now: () -> Date
    private let permission: (pid_t, _ askUserIfNeeded: Bool) -> OSStatus
    private let requestConsent: (@escaping () -> Void) -> Void
    private let send: (pid_t, Property) -> Reply

    private var blockedUntil = [String: Date]()
    private var consentRequested = Set<String>()

    init(
        now: @escaping () -> Date = Date.init,
        permission: @escaping (pid_t, Bool) -> OSStatus = AppleEvents.permission,
        requestConsent: @escaping (@escaping () -> Void) -> Void = { DispatchQueue.global(qos: .utility).async(execute: $0) },
        send: @escaping (pid_t, Property) -> Reply = AppleEvents.get
    ) {
        self.now = now
        self.permission = permission
        self.requestConsent = requestConsent
        self.send = send
    }

    func read(_ app: NSRunningApplication) -> Result {
        guard let monitoredApp = app.monitoredApp else { return .unavailable }
        return read(monitoredApp, pid: app.processIdentifier)
    }

    func read(_ monitoredApp: MonitoredApp, pid: pid_t) -> Result {
        guard Self.scriptableApps.contains(monitoredApp) else { return .unavailable }

        let key = monitoredApp.rawValue
        guard !isBlocked(key) else { return .unavailable }

        switch permission(pid, false) {
            case noErr:
                break
            case OSStatus(errAEEventWouldRequireUserConsent):
                askOnce(key, pid: pid)
                return .unavailable
            case OSStatus(errAEEventNotPermitted):
                block(key, for: Self.deniedBackoff)
                return .unavailable
            default:
                return .unavailable
        }

        guard let mode = value(of: .frontWindowMode, pid: pid, key: key) else { return .unavailable }
        switch Self.windowMode(mode) {
            case .incognito:
                return .incognito
            case .normal:
                break
            case .unknown:
                return .unavailable
        }

        guard let url = value(of: .activeTabURL, pid: pid, key: key) else { return .unavailable }
        return Self.address(fromTabURL: url).map(Result.url) ?? .unavailable
    }

    enum WindowMode {
        case normal
        case incognito
        case unknown
    }

    // Only a window that says it is normal is read; a mode the browser does not report is treated as unknown,
    // so the caller falls back to Accessibility as before.
    static func windowMode(_ mode: String) -> WindowMode {
        switch mode.lowercased() {
            case "normal": return .normal
            case "incognito": return .incognito
            default: return .unknown
        }
    }

    // Accessibility reads the address bar, where Chromium leaves out the http(s) scheme, and the rest of the
    // app expects that shape (domainFromUrl prepends https://). Other schemes (chrome://newtab, about:blank,
    // file://) are not web sites and yield nothing, leaving them to Accessibility as before.
    static func address(fromTabURL url: String?) -> String? {
        guard let url else { return nil }

        let trimmed = url.trimmingCharacters(in: .whitespacesAndNewlines)
        for scheme in ["https://", "http://"] where trimmed.lowercased().hasPrefix(scheme) {
            let address = String(trimmed.dropFirst(scheme.count))
            return address.isEmpty ? nil : address
        }
        return nil
    }

    private func value(of property: Property, pid: pid_t, key: String) -> String? {
        switch send(pid, property) {
            case .value(let value):
                return value
            case .error(let status):
                switch Int(status) {
                    case errAEEventNotPermitted:
                        block(key, for: Self.deniedBackoff)
                    case errAETimeout:
                        Logging.default.log("Apple Event to \(key) timed out, using Accessibility for \(Int(Self.timeoutBackoff))s")
                        block(key, for: Self.timeoutBackoff)
                    default:
                        break
                }
                return nil
        }
    }

    // The system prompt blocks until the user answers, so it is asked off the watcher's queue, once per launch.
    private func askOnce(_ key: String, pid: pid_t) {
        lock.lock()
        let inserted = consentRequested.insert(key).inserted
        lock.unlock()
        guard inserted else { return }

        let permission = permission
        requestConsent {
            _ = permission(pid, true)
        }
    }

    private func isBlocked(_ key: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }

        guard let until = blockedUntil[key] else { return false }
        if now() < until { return true }
        blockedUntil[key] = nil
        return false
    }

    private func block(_ key: String, for interval: TimeInterval) {
        lock.lock()
        defer { lock.unlock() }

        blockedUntil[key] = now().addingTimeInterval(interval)
    }
}

// The Apple Events behind ChromiumTabReader: `get mode of window 1` and `get URL of active tab of window 1`,
// built as object specifiers so they can carry a timeout, which NSAppleScript cannot.
enum AppleEvents {
    static func permission(pid: pid_t, askUserIfNeeded: Bool) -> OSStatus {
        let target = NSAppleEventDescriptor(processIdentifier: pid)
        guard let desc = target.aeDesc else { return OSStatus(procNotFound) }
        return AEDeterminePermissionToAutomateTarget(desc, typeWildCard, typeWildCard, askUserIfNeeded)
    }

    static func get(pid: pid_t, property: ChromiumTabReader.Property) -> ChromiumTabReader.Reply {
        let window = specifier(
            want: fourCharCode("cwin"),
            form: OSType(formAbsolutePosition),
            data: NSAppleEventDescriptor(int32: 1),
            from: NSAppleEventDescriptor.null()
        )
        let object: NSAppleEventDescriptor
        switch property {
            case .frontWindowMode:
                object = self.property(fourCharCode("mode"), of: window)
            case .activeTabURL:
                object = self.property(fourCharCode("URL "), of: self.property(fourCharCode("acTa"), of: window))
        }

        let event = NSAppleEventDescriptor(
            eventClass: AEEventClass(kAECoreSuite),
            eventID: AEEventID(kAEGetData),
            targetDescriptor: NSAppleEventDescriptor(processIdentifier: pid),
            returnID: AEReturnID(kAutoGenerateReturnID),
            transactionID: AETransactionID(kAnyTransactionID)
        )
        event.setParam(object, forKeyword: keyDirectObject)

        do {
            let reply = try event.sendEvent(options: [.waitForReply, .neverInteract], timeout: ChromiumTabReader.eventTimeout)
            if let error = reply.paramDescriptor(forKeyword: keyErrorNumber), error.int32Value != noErr {
                return .error(error.int32Value)
            }
            return .value(reply.paramDescriptor(forKeyword: keyDirectObject)?.stringValue)
        } catch {
            return .error(OSStatus(truncatingIfNeeded: (error as NSError).code))
        }
    }

    private static func property(_ code: FourCharCode, of container: NSAppleEventDescriptor) -> NSAppleEventDescriptor {
        specifier(
            want: OSType(typeProperty),
            form: OSType(formPropertyID),
            data: NSAppleEventDescriptor(typeCode: code),
            from: container
        )
    }

    private static func specifier(
        want: DescType,
        form: OSType,
        data: NSAppleEventDescriptor,
        from container: NSAppleEventDescriptor
    ) -> NSAppleEventDescriptor {
        let record = NSAppleEventDescriptor.record()
        record.setDescriptor(NSAppleEventDescriptor(typeCode: want), forKeyword: AEKeyword(keyAEDesiredClass))
        record.setDescriptor(NSAppleEventDescriptor(enumCode: form), forKeyword: AEKeyword(keyAEKeyForm))
        record.setDescriptor(data, forKeyword: AEKeyword(keyAEKeyData))
        record.setDescriptor(container, forKeyword: AEKeyword(keyAEContainer))
        return record.coerce(toDescriptorType: DescType(typeObjectSpecifier)) ?? record
    }

    private static func fourCharCode(_ string: String) -> FourCharCode {
        string.utf8.reduce(0) { $0 << 8 | FourCharCode($1) }
    }
}
