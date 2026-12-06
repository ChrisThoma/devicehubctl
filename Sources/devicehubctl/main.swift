// Press DeviceHub's device controls (fold poses, rotate, Home) for one simulator.
//
// Xcode 27's DeviceHub replaced Simulator.app. simctl has no rotate or fold
// command, DeviceHub has no AppleScript dictionary, and System Events sees no
// UI in it. The accessibility API called directly does see the window,
// including the action bar under the device. This finds the window showing a
// given UDID (opening a new one rather than taking over a window another
// session is looking at) and presses a button there by its label.
//
// Long presses, drags and Split View use real touches instead, sent to the
// simulator's digitizer service (see Touches below).
//
// https://github.com/ChrisThoma/devicehubctl

import ApplicationServices
import Foundation
import ImageIO
import XPC

func attr(_ e: AXUIElement, _ name: String) -> CFTypeRef? {
  var v: CFTypeRef?
  AXUIElementCopyAttributeValue(e, name as CFString, &v)
  return v
}
func str(_ e: AXUIElement, _ name: String) -> String { (attr(e, name) as? String) ?? "" }
func element(_ v: CFTypeRef?) -> AXUIElement? {
  guard let v, CFGetTypeID(v) == AXUIElementGetTypeID() else { return nil }
  return (v as! AXUIElement)
}
func elements(_ v: CFTypeRef?) -> [AXUIElement] { ((v as? [AnyObject]) ?? []).compactMap { element($0) } }
func children(_ e: AXUIElement) -> [AXUIElement] { elements(attr(e, "AXChildren")) }

func find(_ e: AXUIElement, depth: Int = 0, maxDepth: Int = 40, _ match: (AXUIElement) -> Bool) -> AXUIElement? {
  if match(e) { return e }
  guard depth < maxDepth else { return nil }
  for k in children(e) { if let r = find(k, depth: depth + 1, maxDepth: maxDepth, match) { return r } }
  return nil
}

func fail(_ msg: String) -> Never {
  FileHandle.standardError.write((msg + "\n").data(using: .utf8)!)
  exit(1)
}

func waitFor<T>(_ seconds: Double, _ probe: () -> T?) -> T? {
  let end = Date().addingTimeInterval(seconds)
  repeat {
    if let v = probe() { return v }
    usleep(250_000)
  } while Date() < end
  return nil
}

func simctlDevices() -> [[String: Any]] {
  let p = Process()
  p.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
  p.arguments = ["simctl", "list", "devices", "-j"]
  let out = Pipe()
  p.standardOutput = out
  try! p.run()
  let data = out.fileHandleForReading.readDataToEndOfFile()
  p.waitUntilExit()
  let json = try! JSONSerialization.jsonObject(with: data) as! [String: Any]
  return Array((json["devices"] as! [String: Any]).values.compactMap { $0 as? [[String: Any]] }.joined())
}

// Simulator UDID, name and state from simctl, so the window can be matched by
// title. "booted" is accepted when exactly one simulator is booted; with more,
// guessing could drive a device someone else is using.
func simDevice(_ udid: String) -> (udid: String, name: String, state: String, nameIsShared: Bool) {
  let all = simctlDevices()
  let device = { (d: [String: Any]) -> (String, String, String, Bool) in
    let name = d["name"] as! String
    return (d["udid"] as! String, name, d["state"] as! String, all.filter { ($0["name"] as? String) == name }.count > 1)
  }
  if udid == "booted" {
    let booted = all.filter { ($0["state"] as? String) == "Booted" }
    guard booted.count == 1 else {
      fail(booted.isEmpty ? "No simulator is booted." : "\(booted.count) simulators are booted. Pass a UDID instead of \"booted\".")
    }
    return device(booted[0])
  }
  guard let d = all.first(where: { ($0["udid"] as? String) == udid }) else { fail("No simulator with UDID \(udid).") }
  return device(d)
}

func deviceHub() -> AXUIElement {
  // While the screen is locked DeviceHub reports its windows as the app
  // itself, with nothing inside them.
  let session = CGSessionCopyCurrentDictionary() as? [String: Any] ?? [:]
  if (session["CGSSessionScreenIsLocked"] as? Bool) == true {
    fail("The Mac's screen is locked, so DeviceHub's window can't be read. Unlock it and try again.")
  }
  guard AXIsProcessTrusted() else {
    fail("This terminal needs Accessibility access (System Settings > Privacy & Security > Accessibility).")
  }
  let p = Process()
  p.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
  p.arguments = ["-x", "DeviceHub"]
  let out = Pipe()
  p.standardOutput = out
  try! p.run()
  p.waitUntilExit()
  let pids = String(data: out.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)!
  guard let pid = pids.split(separator: "\n").first.flatMap({ pid_t($0) }) else {
    fail("DeviceHub isn't running. Open it with: open -a DeviceHub")
  }
  let app = AXUIElementCreateApplication(pid)
  // DeviceHub's accessibility interface sometimes stops answering, even when
  // the app is idle. Nothing short of a relaunch has brought it back.
  AXUIElementSetMessagingTimeout(app, 5)
  var role: CFTypeRef?
  if AXUIElementCopyAttributeValue(app, "AXRole" as CFString, &role) != .success {
    fail("""
    DeviceHub isn't answering accessibility requests. Quit and reopen it, then boot
    the simulators again (quitting DeviceHub shuts down the simulators it shows).
    """)
  }
  return app
}

func windows(_ app: AXUIElement) -> [AXUIElement] {
  elements(attr(app, "AXWindows")).filter { str($0, "AXRole") == "AXWindow" }
}

// The UDID of the device a window's sidebar has selected, or nil when the
// sidebar is hidden.
func selectedUDID(_ w: AXUIElement) -> String? {
  guard let sidebar = find(w, { str($0, "AXRole") == "AXOutline" }),
        let row = elements(attr(sidebar, "AXSelectedRows")).first,
        let cell = find(row, maxDepth: 6, { str($0, "AXIdentifier").hasPrefix("TableRow.Device.") }) else { return nil }
  return String(str(cell, "AXIdentifier").dropFirst("TableRow.Device.".count))
}

// Matched by the sidebar's selected UDID, so two simulators with the same name
// never share a window. Titles ("iPhone Duo – iOS 27.1") are the fallback for
// a window with its sidebar hidden, and only when the name is unique.
func windowShowing(_ app: AXUIElement, _ device: (udid: String, name: String, state: String, nameIsShared: Bool)) -> AXUIElement? {
  let all = windows(app)
  if let w = all.first(where: { selectedUDID($0) == device.udid }) { return w }
  guard !device.nameIsShared else { return nil }
  return all.first { selectedUDID($0) == nil && str($0, "AXTitle").hasPrefix(device.name + " – ") }
}

func pressMenu(_ app: AXUIElement, _ menu: String, _ item: String) {
  guard let bar = element(attr(app, "AXMenuBar")),
        let top = children(bar).first(where: { str($0, "AXTitle") == menu }),
        let entry = find(top, maxDepth: 3, { str($0, "AXTitle") == item }) else {
    fail("DeviceHub has no \(menu) > \(item) menu item.")
  }
  AXUIElementPerformAction(entry, "AXPress" as CFString)
}

// Select a device in a window's sidebar and wait for the window to show it.
func select(_ w: AXUIElement, _ udid: String) -> Bool {
  let rowID = "TableRow.Device.\(udid)"
  guard let cell = waitFor(5, { find(w, { str($0, "AXIdentifier") == rowID }) }) else { return false }
  var e: AXUIElement? = cell
  while let x = e, str(x, "AXRole") != "AXRow" { e = element(attr(x, "AXParent")) }
  guard let row = e else { return false }
  AXUIElementSetAttributeValue(row, "AXSelected" as CFString, kCFBooleanTrue)
  return waitFor(10, { selectedUDID(w) == udid ? true : nil }) != nil
}

// One window change at a time, across every session on this Mac. Two runs
// opening windows at once could each pick up the other's new window, and a
// run reusing an idle window could take one that reattach() has switched to a
// shut-down stand-in for a moment. Touches and reads don't take the lock, so
// one agent's long press doesn't hold up another agent's fold.
func withWindowLock<T>(_ body: () -> T) -> T {
  let fd = open((NSTemporaryDirectory() as NSString).appendingPathComponent("devicehubctl.lock"), O_CREAT | O_RDWR, 0o644)
  if fd >= 0 { flock(fd, LOCK_EX) }
  defer { if fd >= 0 { flock(fd, LOCK_UN); close(fd) } }
  return body()
}

// The window for this device, opening a new one when no window shows it.
func window(for udid: String, _ app: AXUIElement) -> AXUIElement {
  let device = simDevice(udid)
  if device.state == "Booted", let w = windowShowing(app, device) { return w }
  return withWindowLock { openWindow(for: device, app) }
}

func openWindow(for device: (udid: String, name: String, state: String, nameIsShared: Bool), _ app: AXUIElement) -> AXUIElement {
  let (udid, name, state, _) = device
  guard state == "Booted" else { fail("\(name) is \(state). Boot it first: xcrun simctl boot \(udid)") }
  if let w = windowShowing(app, device) { return w }

  // A window left on a device that isn't booted (its simulator was shut down,
  // or a reattach didn't switch back) is nobody's view, so it's reused before
  // opening another. Without this, windows pile up over a day of sessions.
  let booted = Set(simctlDevices().filter { ($0["state"] as? String) == "Booted" }.compactMap { $0["udid"] as? String })
  if let idle = windows(app).first(where: { selectedUDID($0).map { !booted.contains($0) } ?? false }),
     select(idle, udid),
     waitFor(10, { str(idle, "AXTitle").hasPrefix(name + " – ") ? true : nil }) != nil {
    return idle
  }

  let before = Set(windows(app).map { CFHash($0) })
  pressMenu(app, "File", "New Window")
  guard let fresh = waitFor(10, { windows(app).first { !before.contains(CFHash($0)) } }) else {
    fail("DeviceHub didn't open a new window.")
  }
  // A new window starts on the device the last one showed.
  if selectedUDID(fresh) == udid { return fresh }
  guard select(fresh, udid),
        waitFor(10, { str(fresh, "AXTitle").hasPrefix(name + " – ") ? true : nil }) != nil else {
    fail("DeviceHub didn't switch to \(name).")
  }
  return fresh
}

// The action bar under the device: the group holding the Screenshot button,
// which every device has. The simulated iPhone's own accessibility tree (home
// screen icons, app buttons) is in the same window, so the search stays
// inside that group.
func controls(_ w: AXUIElement) -> [AXUIElement] {
  guard let shot = find(w, { str($0, "AXRole") == "AXButton" && str($0, "AXIdentifier") == "camera.viewfinder" }),
        let bar = element(attr(shot, "AXParent")) else { return [] }
  var found: [AXUIElement] = []
  func walk(_ e: AXUIElement, _ depth: Int) {
    if str(e, "AXSubrole") == "iOSContentGroup" { return }
    if str(e, "AXRole") == "AXButton", !str(e, "AXDescription").isEmpty { found.append(e) }
    guard depth < 3 else { return }
    for k in children(e) { walk(k, depth + 1) }
  }
  walk(bar, 0)
  return found
}

func press(_ w: AXUIElement, _ label: String) {
  guard let b = waitFor(5, { controls(w).first { str($0, "AXDescription").caseInsensitiveCompare(label) == .orderedSame } }) else {
    let have = controls(w).map { str($0, "AXDescription") }.joined(separator: ", ")
    fail("No \"\(label)\" control. This device has: \(have)")
  }
  let err = AXUIElementPerformAction(b, "AXPress" as CFString)
  guard err == .success else { fail("Pressing \"\(label)\" failed (AXError \(err.rawValue)).") }
}

// The simulated device's own accessibility tree: home screen icons, and the
// running app's buttons, text and fields. idb can't read an iPhone Duo; this can.
func screen(_ w: AXUIElement) -> AXUIElement? {
  find(w, { str($0, "AXSubrole") == "iOSContentGroup" })
}

// Every element with something to call it by under one element, depth first.
func named(under e: AXUIElement) -> [AXUIElement] {
  var found: [AXUIElement] = []
  func walk(_ e: AXUIElement) {
    if !label(e).isEmpty || !value(e).isEmpty || !str(e, "AXIdentifier").isEmpty { found.append(e) }
    for k in children(e) { walk(k) }
  }
  walk(e)
  return found
}

// Every element with something to call it by, depth first, in screen order.
// An identifier alone counts: an unlabelled group with id=Arrangement says
// which sheet is up. Navigation bar buttons (Edit, Done, Close, Cancel) never
// reach DeviceHub's tree at all; touch them by their place in a screenshot.
func screenElements(_ w: AXUIElement) -> [AXUIElement] {
  guard let root = screen(w) else { return [] }
  return children(root).flatMap { named(under: $0) }
}

func label(_ e: AXUIElement) -> String {
  let d = str(e, "AXDescription")
  return d.isEmpty ? str(e, "AXTitle") : d
}
// An adjustable element (a slider, or a SwiftUI stepper given the adjustable
// trait) reports its AXValue as a number, often nan, and what VoiceOver
// speaks as AXValueDescription ("3 times"). Print the spoken one.
func value(_ e: AXUIElement) -> String {
  let spoken = str(e, "AXValueDescription")
  if !spoken.isEmpty { return spoken }
  guard let v = attr(e, "AXValue") else { return "" }
  return (v as? String) ?? "\(v)"
}

// DeviceHub fills in the device's screen tree a few seconds after a boot or a
// pose change. With several devices open it sometimes leaves a window's tree
// empty for good; showing another device in that window and switching back
// brings it back. The stand-in is a shut-down simulator, so no running device
// is shown twice.
func reattach(_ w: AXUIElement, _ udid: String) {
  withWindowLock { switchAway(w, udid) }
}

func switchAway(_ w: AXUIElement, _ udid: String) {
  let standIn = simctlDevices().first { ($0["state"] as? String) == "Shutdown" && ($0["udid"] as? String) != udid }
  guard let other = standIn?["udid"] as? String, select(w, other) else { return }
  sleep(2)
  _ = select(w, udid)
}

func screenElements(_ w: AXUIElement, _ udid: String) -> [AXUIElement] {
  let nonEmpty = { () -> [AXUIElement]? in
    let found = screenElements(w)
    return found.isEmpty ? nil : found
  }
  if let found = waitFor(5, nonEmpty) { return found }
  reattach(w, udid)
  return waitFor(10, nonEmpty) ?? []
}

// An element by its label (case-insensitive) or identifier.
func named(_ target: String) -> (AXUIElement) -> Bool {
  { label($0).caseInsensitiveCompare(target) == .orderedSame || str($0, "AXIdentifier") == target }
}

// A row that SwiftUI combines into one button reads "SPELL · ABUNDANCE, Bay
// Leaf Wish, Gives a modest..."; its title is one of those comma parts. Used
// only when nothing on screen has the target as its whole label.
func partNamed(_ target: String) -> (AXUIElement) -> Bool {
  { label($0).components(separatedBy: ", ").contains { $0.trimmingCharacters(in: .whitespaces).caseInsensitiveCompare(target) == .orderedSame } }
}

func matching(_ elements: [AXUIElement], _ target: String) -> [AXUIElement] {
  let whole = elements.filter(named(target))
  return whole.isEmpty ? elements.filter(partNamed(target)) : whole
}

func onScreen(_ w: AXUIElement, _ udid: String, _ target: String) -> [AXUIElement] {
  let matches = matching(screenElements(w, udid), target)
  return matches.isEmpty ? waitFor(5, { () -> [AXUIElement]? in
    let m = matching(screenElements(w), target)
    return m.isEmpty ? nil : m
  }) ?? [] : matches
}

// The one element called target. With several, a single control among text
// wins (a track header Button "Pulse 1" over the keyboard's caption "Pulse 1");
// otherwise this lists them rather than guess, and "Label#2" picks the second.
// Taking the first match used to long-press the wrong Songs row.
func onScreenOrFail(_ w: AXUIElement, _ udid: String, _ target: String) -> AXUIElement {
  var matches = onScreen(w, udid, target)
  var pick: Int?
  if matches.isEmpty, let hash = target.lastIndex(of: "#"), let n = Int(target[target.index(after: hash)...]), n > 0 {
    pick = n
    matches = onScreen(w, udid, String(target[..<hash]))
  }
  guard !matches.isEmpty else {
    let have = screenElements(w).map(label).filter { !$0.isEmpty }.map { "\"\($0)\"" }.joined(separator: ", ")
    fail("Nothing on screen called \"\(target)\". On screen: \(have)")
  }
  if let pick {
    guard pick <= matches.count else { fail("Only \(matches.count) elements are called \"\(target.prefix(upTo: target.lastIndex(of: "#")!))\".") }
    return matches[pick - 1]
  }
  if matches.count == 1 { return matches[0] }
  let text: Set<String> = ["AXStaticText", "AXHeading", "AXGroup"]
  let controls = matches.filter { !text.contains(str($0, "AXRole")) }
  if controls.count == 1 { return controls[0] }
  let list = matches.enumerated().map { "\(target)#\($0.offset + 1) (\(str($0.element, "AXRole").replacingOccurrences(of: "AX", with: "")))" }
  fail("\(matches.count) elements are called \"\(target)\": \(list.joined(separator: ", ")). Pick one with #n.")
}

func tap(_ w: AXUIElement, _ udid: String, _ target: String) {
  let e = onScreenOrFail(w, udid, target)
  let err = AXUIElementPerformAction(e, "AXPress" as CFString)
  // A tap that opens an app or a screen often removes the element before
  // DeviceHub can confirm the press, which reports "cannot complete".
  if err == .cannotComplete {
    FileHandle.standardError.write("Tapped \"\(target)\"; DeviceHub didn't confirm it. Check with tree.\n".data(using: .utf8)!)
    return
  }
  guard err == .success else { fail("Tapping \"\(target)\" failed (AXError \(err.rawValue)).") }
}

// MARK: Touches

// An accessibility press can't long-press or drag. Real touches go to dtuhidd,
// the digitizer service inside the simulator, over the same XPC route idb
// uses: CoreSimulator looks up the service's Mach port and two private
// libxpc functions turn it into a host-to-simulator connection. Unlike idb,
// this reaches the iPhone Duo's inner display. SimulatorKit's older
// IndigoHID mouse-event path is avoided on purpose: one of its messages
// crashed backboardd.

let digitizerService = "com.apple.coredevice.feature.remote.hid.digitizer"

// A point as fractions (0...1) of a display in its native orientation.
typealias Point = (x: Double, y: Double)

// The CoreSimulator methods used, called on objects from the private framework.
@objc protocol CoreSimulatorCalls {
  @objc(sharedServiceContextForDeveloperDir:error:) func sharedServiceContext(_ dir: String, _ error: NSErrorPointer) -> AnyObject?
  @objc(defaultDeviceSetWithError:) func defaultDeviceSet(_ error: NSErrorPointer) -> AnyObject?
  var devicesByUDID: NSDictionary { get }
  @objc(lookup:error:) func lookup(_ service: String, _ error: NSErrorPointer) -> mach_port_t
}

func output(_ tool: String, _ arguments: [String]) -> (status: Int32, text: String) {
  let p = Process()
  p.executableURL = URL(fileURLWithPath: tool)
  p.arguments = arguments
  let out = Pipe()
  p.standardOutput = out
  p.standardError = out
  try! p.run()
  let data = out.fileHandleForReading.readDataToEndOfFile()
  p.waitUntilExit()
  return (p.terminationStatus, String(data: data, encoding: .utf8) ?? "")
}

func digitizerConnection(_ udid: String) -> xpc_connection_t {
  typealias EndpointFromPort = @convention(c) (mach_port_t, UInt64, UInt64) -> Unmanaged<AnyObject>?
  typealias EnableSim2Host = @convention(c) (xpc_connection_t) -> Void
  guard dlopen("/Library/Developer/PrivateFrameworks/CoreSimulator.framework/CoreSimulator", RTLD_NOW) != nil,
        let contextClass = NSClassFromString("SimServiceContext"),
        let endpointSymbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "xpc_endpoint_create_mach_port_4sim"),
        let sim2hostSymbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "xpc_connection_enable_sim2host_4sim") else {
    fail("Couldn't load CoreSimulator's touch support.")
  }
  let selected = output("/usr/bin/xcode-select", ["-p"])
  let developerDir = selected.status == 0 ? selected.text.trimmingCharacters(in: .whitespacesAndNewlines) : "/Applications/Xcode.app/Contents/Developer"
  var error: NSError?
  let calls = { (o: AnyObject) in unsafeBitCast(o, to: CoreSimulatorCalls.self) }
  guard let context = calls(contextClass).sharedServiceContext(developerDir, &error),
        let set = calls(context).defaultDeviceSet(&error),
        let uuid = NSUUID(uuidString: udid),
        let device = calls(set).devicesByUDID[uuid] as AnyObject? else {
    fail("CoreSimulator doesn't know \(udid).\(error.map { " \($0.localizedDescription)" } ?? "")")
  }
  let port = calls(device).lookup(digitizerService, &error)
  guard port != MACH_PORT_NULL else {
    fail("The simulator's touch service isn't running.\(error.map { " \($0.localizedDescription)" } ?? "")")
  }
  let endpointFromPort = unsafeBitCast(endpointSymbol, to: EndpointFromPort.self)
  guard let endpoint = endpointFromPort(port, 0, 0)?.takeRetainedValue() as? xpc_endpoint_t else {
    fail("Couldn't connect to the simulator's touch service.")
  }
  let connection = xpc_connection_create_from_endpoint(endpoint)
  // Without this the service sees the connection but never a message.
  unsafeBitCast(sim2hostSymbol, to: EnableSim2Host.self)(connection)
  xpc_connection_set_event_handler(connection) { _ in }
  xpc_connection_resume(connection)
  return connection
}

func message(_ type: String, _ payload: xpc_object_t, barrier: Bool) -> xpc_object_t {
  let m = xpc_dictionary_create(nil, nil, 0)
  xpc_dictionary_set_string(m, "messageType", type)
  xpc_dictionary_set_bool(m, "isBarrier", barrier)
  xpc_dictionary_set_string(m, "featureIdentifier", digitizerService)
  xpc_dictionary_set_value(m, "payload", payload)
  return m
}

// A no-op key event sent as a barrier. dtuhidd answers it only once
// everything before it is handled.
func barrier(_ c: xpc_connection_t) -> Bool {
  let p = xpc_dictionary_create(nil, nil, 0)
  xpc_dictionary_set_uint64(p, "usageCode", 0)
  xpc_dictionary_set_uint64(p, "state", 2)
  let reply = xpc_connection_send_message_with_reply_sync(c, message("IndigoKeyboardButtonEvent", p, barrier: true))
  return xpc_get_type(reply) != XPC_TYPE_ERROR
}

enum Phase: UInt64 { case start = 0, move = 1, end = 2 }

// Opens the connection, runs the gesture, and waits for dtuhidd to finish it.
// dtuhidd opens its own services on the first message and drops events that
// arrive meanwhile, so it gets a barrier and a moment before the first touch.
// send(phase, a) is one finger; send(phase, a, b) is two, b as dtuhidd's pointTwo.
struct Sender {
  let send: (Phase, Point, Point?) -> Void
  func callAsFunction(_ phase: Phase, _ a: Point, _ b: Point? = nil) { send(phase, a, b) }
}

func touches(_ udid: String, display: UInt64, _ gesture: (Sender) -> Void) {
  let c = digitizerConnection(udid)
  guard barrier(c) else { fail("The simulator's touch service didn't answer.") }
  usleep(300_000)
  gesture(Sender { phase, point, second in
    let p = xpc_dictionary_create(nil, nil, 0)
    func set(_ key: String, _ point: Point) {
      let pt = xpc_dictionary_create(nil, nil, 0)
      xpc_dictionary_set_double(pt, "x", min(max(point.x, 0), 1))
      xpc_dictionary_set_double(pt, "y", min(max(point.y, 0), 1))
      xpc_dictionary_set_value(p, key, pt)
    }
    set("pointOne", point)
    if let second { set("pointTwo", second) }
    xpc_dictionary_set_uint64(p, "eventType", phase.rawValue)
    xpc_dictionary_set_uint64(p, "edge", 0)
    xpc_dictionary_set_uint64(p, "target", display)
    xpc_connection_send_message(c, message("IndigoDigitizerEvent", p, barrier: false))
    let sent = DispatchSemaphore(value: 0)
    xpc_connection_send_barrier(c) { sent.signal() }
    sent.wait()
  })
  if !barrier(c) { FileHandle.standardError.write("The touch service didn't confirm the last touch.\n".data(using: .utf8)!) }
  xpc_connection_cancel(c)
}

func hold(_ udid: String, display: UInt64, _ at: Point, seconds: Double) {
  touches(udid, display: display) { send in
    send(.start, at)
    usleep(useconds_t(seconds * 1_000_000))
    send(.end, at)
  }
}

// About 60 moves a second, which scrolls lists the way a finger does.
func drag(_ udid: String, display: UInt64, from a: Point, to b: Point, seconds: Double) {
  touches(udid, display: display) { send in
    let steps = max(2, Int(seconds / 0.016))
    send(.start, a)
    for i in 1...steps {
      usleep(useconds_t(seconds / Double(steps) * 1_000_000))
      let t = Double(i) / Double(steps)
      send(.move, (a.x + (b.x - a.x) * t, a.y + (b.y - a.y) * t))
    }
    send(.end, b)
  }
}

// Two fingers, each moving in a straight line, at the same 60 moves a second.
func twoFinger(_ udid: String, display: UInt64, from a: (Point, Point), to b: (Point, Point), seconds: Double) {
  func lerp(_ p: Point, _ q: Point, _ t: Double) -> Point { (p.x + (q.x - p.x) * t, p.y + (q.y - p.y) * t) }
  touches(udid, display: display) { send in
    let steps = max(2, Int(seconds / 0.016))
    send(.start, a.0, a.1)
    for i in 1...steps {
      usleep(useconds_t(seconds / Double(steps) * 1_000_000))
      let t = Double(i) / Double(steps)
      send(.move, lerp(a.0, b.0, t), lerp(a.1, b.1, t))
    }
    send(.end, b.0, b.1)
  }
}

// MARK: Which display

// dtuhidd's digitizer targets. A Duo's outer display is the main touchscreen;
// its inner display is target 3. Other devices have only the main one.
enum Display { case outer, inner }
func digitizerTarget(_ d: Display) -> UInt64 { d == .inner ? 3 : 0 }

func isDuo(_ udid: String) -> Bool {
  let d = simctlDevices().first { ($0["udid"] as? String) == udid }
  return (d?["deviceTypeIdentifier"] as? String) == "com.apple.CoreSimulator.SimDeviceType.iPhone-Duo"
}

// A simctl screenshot of one display: its size in pixels, and a small grey
// thumbnail, enough to tell black from live. Kept for the rest of the run
// unless a fresh one is asked for, since each takes 0.4 to 1.5 s.
var screenshots: [Int: (size: CGSize, grey: [UInt8])] = [:]
func screenshot(_ udid: String, _ number: Int, fresh: Bool = false) -> (size: CGSize, grey: [UInt8])? {
  if !fresh, let kept = screenshots[number] { return kept }
  let file = (NSTemporaryDirectory() as NSString).appendingPathComponent("devicehubctl-\(getpid())-\(number).png")
  defer { try? FileManager.default.removeItem(atPath: file) }
  guard output("/usr/bin/xcrun", ["simctl", "io", udid, "screenshot", "--display=\(number)", file]).status == 0,
        let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: file) as CFURL, nil),
        let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
  let (width, height) = (96, 96)
  var pixels = [UInt8](repeating: 0, count: width * height)
  let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
    guard let ctx = CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
                              bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(),
                              bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
    ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
    return true
  }
  guard drawn else { return nil }
  let shot = (size: CGSize(width: image.width, height: image.height), grey: pixels)
  screenshots[number] = shot
  return shot
}

func screenshotNumber(_ d: Display) -> Int { d == .inner ? 3 : 1 }

// True when a simctl screenshot of that display is all black, which is how
// the display that isn't live captures.
func displayIsBlack(_ udid: String, _ number: Int, fresh: Bool = false) -> Bool? {
  screenshot(udid, number, fresh: fresh).map { !$0.grey.contains { $0 > 8 } }
}

// DeviceHub takes the pose press at once but the simulator gets there later,
// 3 to 5 s on a loaded Mac, and an agent that screenshots too soon gets the
// old screen. So a pose returns only once the outer display has gone black
// (opening) or lit up (closing), and the screen tree has filled in again.
// Only the outer display is polled: its screenshots take a third as long.
func settle(_ w: AXUIElement, _ udid: String, live want: Display, since start: Date, _ label: String) {
  let landed = waitFor(15) { displayIsBlack(udid, 1, fresh: true).map { $0 == (want == .inner) ? true : nil } ?? nil }
  guard landed != nil else { fail("Pressed \(label), but after 15 s the \(want) display still isn't the live one.") }
  // The outer display goes black before the inner one draws, and a touch
  // in that gap can't tell which display is live.
  if want == .inner { _ = waitFor(10) { displayIsBlack(udid, 3, fresh: true) == false ? true : nil } }
  _ = screenElements(w, udid)
  print("\(label): \(want) display live after \(String(format: "%.1f", Date().timeIntervalSince(start))) s")
}

// DeviceHub's pose buttons don't say which pose is current, so a Duo's live
// display is found from screenshots: the one that isn't live is black.
func liveDisplay(_ udid: String, override: Display?) -> Display {
  if let override { return override }
  guard isDuo(udid) else { return .outer }
  // Mid-fold both displays can capture black for a moment, so look again for a few seconds.
  var fresh = false
  let live = waitFor(5) { () -> Display? in
    defer { fresh = true }
    switch (displayIsBlack(udid, 1, fresh: fresh), displayIsBlack(udid, 3, fresh: fresh)) {
    case (true, false): return .inner
    case (false, true): return .outer
    default: return nil
    }
  }
  guard let live else { fail("Can't tell which of the Duo's displays is live. Pass --display outer or --display inner.") }
  return live
}

// MARK: Screenshot points to touch points

// Rotations made with `rotate`, kept per simulator so touches can follow them.
// A rotation made by hand in DeviceHub isn't seen; the screenshot's shape
// catches most of those (see quarterTurns).
// A record belongs to one boot: a simulator boots upright, so a record left
// from before a reboot would turn every touch (two turns flip it 180 degrees).
// The boot is told by the PID of the simulator's launchd_sim.
func turnsFile(_ udid: String) -> String {
  (NSTemporaryDirectory() as NSString).appendingPathComponent("devicehubctl-turns-\(udid)")
}
func bootID(_ udid: String) -> String {
  let pids = output("/usr/bin/pgrep", ["-f", "Devices/\(udid)/data/var/run/launchd_bootstrap.plist"]).text
  return pids.split(separator: "\n").first.map(String.init) ?? ""
}
func recordedTurns(_ udid: String) -> Int {
  let parts = ((try? String(contentsOfFile: turnsFile(udid), encoding: .utf8)) ?? "").split(separator: " ")
  guard let turns = parts.first.flatMap({ Int($0) }), parts.count == 2, String(parts[1]) == bootID(udid) else { return 0 }
  return turns
}
func recordTurns(_ udid: String, _ turns: Int) {
  try? "\((turns % 4 + 4) % 4) \(bootID(udid))".write(toFile: turnsFile(udid), atomically: true, encoding: .utf8)
}

// Quarter turns between what a screenshot shows and the digitizer's native
// frame. The inner display starts one turn off (its screenshots are
// landscape, its digitizer portrait), and each `rotate` adds one, as long as
// the app follows the device. When the screenshot's shape says the app didn't
// (Chiptune stays portrait on the outer display), the app's own orientation
// is the one that counts.
func quarterTurns(_ udid: String, _ d: Display) -> Int {
  let base = d == .inner ? 1 : 0
  let turns = (base + recordedTurns(udid)) % 4
  guard let size = screenshot(udid, screenshotNumber(d))?.size else { return turns }
  let landscape = size.width > size.height
  return (turns % 2 == 1) == landscape ? turns : (landscape ? 1 : 0)
}

// A point as fractions of the display's screenshot, as saved, to the
// digitizer's frame. Checked on the outer display at 0, 1 and 3 turns and on
// the inner display at 0 and 1.
func touchPoint(_ p: Point, _ udid: String, on d: Display) -> Point { touchPoints(udid, on: d)(p) }
// The same, with the turns worked out once: finding them runs pgrep.
func touchPoints(_ udid: String, on d: Display) -> (Point) -> Point {
  let turns = quarterTurns(udid, d)
  return { p in
    var p = p
    for _ in 0..<turns { p = (p.y, 1 - p.x) }
    return p
  }
}

func frame(_ e: AXUIElement) -> CGRect? {
  guard let p = attr(e, "AXPosition"), let s = attr(e, "AXSize") else { return nil }
  var origin = CGPoint.zero, size = CGSize.zero
  guard AXValueGetValue(p as! AXValue, .cgPoint, &origin), AXValueGetValue(s as! AXValue, .cgSize, &size) else { return nil }
  return CGRect(origin: origin, size: size)
}

// Where to touch an element, in the digitizer's frame. The screen tree's frame
// doesn't say where the live display is: on a Duo it is always the inner
// display's native portrait size (626 x 890 points) whichever is live. Apps
// lay their elements out the way the screenshot shows them, landscape on the
// inner display and at the same scale (so a smaller box) on the outer one.
// SpringBoard lays the Home Screen out in the display's native frame instead,
// and turns it as a whole. So the scale comes from the inner display (or the
// only one), the live display's box is its screenshot at that scale, and on
// a turned display the Home Screen (found by its page dots or its search
// button; an app's scrolled-off content rules out judging by extent) is read
// as native.
func touchPoint(of e: AXUIElement, _ w: AXUIElement, _ udid: String, on d: Display) -> Point {
  guard let root = screen(w), let r = frame(root), r.width > 0, r.height > 0, let f = frame(e),
        let live = screenshot(udid, screenshotNumber(d))?.size,
        let full = (isDuo(udid) ? screenshot(udid, 3) : screenshot(udid, 1))?.size else {
    fail("DeviceHub didn't give a frame for \"\(label(e))\".")
  }
  let scale = max(r.width, r.height) / max(full.width, full.height)
  let box = CGSize(width: live.width * scale, height: live.height * scale)
  let (x, y) = (Double(f.midX - r.minX), Double(f.midY - r.minY))
  if quarterTurns(udid, d) % 2 == 1 {
    if pageDots(w) != nil || screenElements(w).contains(where: { str($0, "AXIdentifier") == "spotlight-search-button" }) {
      return (x / Double(box.height), y / Double(box.width))
    }
  }
  return touchPoint((x / Double(box.width), y / Double(box.height)), udid, on: d)
}

func longPress(_ w: AXUIElement, _ udid: String, _ target: String, seconds: Double, display: Display?) {
  let e = onScreenOrFail(w, udid, target)
  let d = liveDisplay(udid, override: display)
  hold(udid, display: digitizerTarget(d), touchPoint(of: e, w, udid, on: d), seconds: seconds)
}

// Type with the on-screen keyboard, one key press at a time. Each key is a
// button in the screen tree, labelled with what it types ("a", "A" while
// Shift is on, "1" on the numbers layout). A character that isn't showing
// sends Shift or a layout key first. The keyboard comes last in the tree, so
// the last match is the key, not an app button with the same label.
func type(_ w: AXUIElement, _ udid: String, _ text: String) {
  let names: [Character: String] = [" ": "space", "&": "ampersand"]
  func key(_ label: String, in all: [AXUIElement]) -> AXUIElement? {
    all.last { str($0, "AXDescription") == label || (label != " " && str($0, "AXIdentifier") == label) }
  }
  // Reading the whole screen takes about 3 s on a busy app. The keys sit
  // loose at the end of the screen tree's top level, so only the last stretch
  // of it, from 60 elements before the space bar, is read for each key.
  _ = screenElements(w, udid)
  guard let root = screen(w),
        let space = children(root).lastIndex(where: { key("space", in: named(under: $0)) != nil }) else {
    fail("No keyboard on screen. Tap or touch a text field first.")
  }
  let from = max(0, space - 60)
  func keys() -> [AXUIElement] {
    children(root).dropFirst(from).flatMap { named(under: $0) }.filter { str($0, "AXRole") == "AXButton" }
  }
  for c in text {
    let want = names[c] ?? String(c)
    var pressed = false
    for _ in 0..<4 {
      let all = keys()
      if let k = key(want, in: all) {
        AXUIElementPerformAction(k, "AXPress" as CFString)
        pressed = true
        break
      }
      // Letters live on the letters layout, under or over Shift; the rest
      // on the numbers or symbols layout.
      let switchTo = c.isLetter
        ? (key("letters", in: all) == nil ? "shift" : "letters")
        : (key("numbers", in: all) != nil ? "numbers" : (key("symbols", in: all) != nil ? "symbols" : "numbers"))
      guard let s = key(switchTo, in: all) else { break }
      AXUIElementPerformAction(s, "AXPress" as CFString)
      usleep(250_000)
    }
    guard pressed else { fail("The keyboard has no key for \"\(c)\". Typed up to it.") }
    usleep(120_000)
  }
}

let splitItem = "com.apple.springboardhome.application-shortcut-item.open-in-split"

// The Home Screen's page dots, which the tree lists as a slider valued
// "Page 2 of 3". Its increment and decrement actions turn the page; a swipe
// sent as touches doesn't.
func pageDots(_ w: AXUIElement) -> (dots: AXUIElement, page: Int, of: Int)? {
  guard let dots = screenElements(w).first(where: { value($0).hasPrefix("Page ") }) else { return nil }
  let n = value(dots).split(separator: " ").compactMap { Int($0) }
  return n.count == 2 ? (dots, n[0], n[1]) : nil
}

func turnPage(_ w: AXUIElement, forward: Bool) {
  guard let before = pageDots(w) else { return }
  AXUIElementPerformAction(before.dots, (forward ? "AXIncrement" : "AXDecrement") as CFString)
  _ = waitFor(3, { pageDots(w).flatMap { $0.page != before.page ? true : nil } })
}

// The icon on the current Home Screen page, or else on the first page that
// has it, turning back to page one first.
func homeIcon(_ w: AXUIElement, _ udid: String, _ icon: String) -> AXUIElement? {
  if let e = screenElements(w, udid).first(where: named(icon)) { return e }
  guard let start = pageDots(w) else { return nil }
  for _ in 1..<max(start.page, 1) { turnPage(w, forward: false) }
  for page in 1...start.of {
    if page > 1 { turnPage(w, forward: true) }
    if let e = waitFor(1, { screenElements(w).first(where: named(icon)) }) { return e }
  }
  return nil
}

// Long-press a Home Screen icon and choose Open in Split View. The other half
// shows a Home Screen that DeviceHub leaves out of the screen tree, but an app
// launched then opens there.
func split(_ w: AXUIElement, _ udid: String, _ icon: String, bundleID: String?, display: Display?) {
  guard let e = homeIcon(w, udid, icon) else {
    let pages = pageDots(w).map { " on any of the \($0.of) Home Screen pages" } ?? " on screen"
    fail("""
    No "\(icon)" icon\(pages).
    Press Home first if an app is open. An app that's only in the App Library can't
    be split this way: split with an icon that is on the Home Screen and pass the
    other app's bundle id.
    """)
  }
  // The menu opens only for a hold lifted between about 0.7 and 1.5 s: shorter
  // does nothing, and from about 2 s the Home Screen goes into jiggle mode
  // instead. So the hold is timed, not ended by watching the tree, whose reads
  // take 1 to 18 s. One retry after Home covers a touch SpringBoard missed.
  let shortcut = { (e: AXUIElement) in str(e, "AXIdentifier").hasPrefix("com.apple.springboardhome.application-shortcut-item") }
  let d = liveDisplay(udid, override: display)
  let at = touchPoint(of: e, w, udid, on: d)
  var found: AXUIElement?
  for attempt in 1...2 {
    hold(udid, display: digitizerTarget(d), at, seconds: 1.0)
    found = waitFor(4, { screenElements(w).first { str($0, "AXIdentifier") == splitItem } })
    if found != nil || attempt == 2 || screenElements(w).contains(where: shortcut) { break }
    press(w, "Home")
    sleep(1)
  }
  guard let item = found else {
    let offered = screenElements(w).filter(shortcut)
    let have = offered.map(label).joined(separator: ", ")
    // Home closes the menu, or ends jiggle mode if the hold started it.
    press(w, "Home")
    fail(offered.isEmpty
      ? "Long-pressing \"\(icon)\" didn't open its menu. Pressed Home to leave the Home Screen as it was."
      : "\"\(icon)\" has no Open in Split View. Its menu offered: \(have)")
  }
  let err = AXUIElementPerformAction(item, "AXPress" as CFString)
  guard err == .success || err == .cannotComplete else { fail("Choosing Open in Split View failed (AXError \(err.rawValue)).") }
  guard let bundleID else { return }
  sleep(2)
  let launched = output("/usr/bin/xcrun", ["simctl", "launch", udid, bundleID])
  guard launched.status == 0 else { fail("Split View opened, but launching \(bundleID) failed: \(launched.text)") }
}

// MARK: Hinge

// DeviceHub's pose buttons stop at three angles. SpringBoard itself has a test
// service, com.apple.springboard.sbdisplay, that sweeps the hinge to any angle
// through the system's own path, so apps get UIHingeInteraction updates, status
// changes and the display hand-off as they do from a real fold. Its client
// class is in SpringBoardServices, but only a process inside the simulator can
// reach it, and SpringBoard asks that process for the entitlement
// com.apple.springboard.sbdisplay.service. So a small helper is compiled here
// for the simulator and run with simctl spawn. It carries the entitlement in a
// __TEXT,__entitlements section, which is how Xcode gives simulator builds
// theirs. Nothing is injected and SpringBoard is unchanged.
//
// The helper parses with SBFDisplayToolSwapSettingsFromArguments, Apple's own
// parser, so the settings struct is only ever passed through. A step's position
// is degrees / 180. Each swap takes a 10 s test lock, released when the run ends.
// The angle stays where it landed until DeviceHub moves the hinge. The hinge
// DeviceHub moves (CoreMotion's CMAngle) doesn't follow these sweeps, so a pose
// press after a sweep starts from DeviceHub's last angle, not the app's.

let hingeHelperSource = #"""
#import <Foundation/Foundation.h>
#import <dlfcn.h>
typedef struct { long long w[8]; } Swap;     // SBFDisplayToolSwapSettings, 64 bytes
typedef struct { long long w[15]; } Replay;  // SBFHingeReplaySettings, 120 bytes
@interface CMAngleManager : NSObject
- (void)startAngleUpdatesToQueue:(NSOperationQueue *)q handler:(void (^)(id angle))h;
- (void)stopAngleUpdates;
@end
@interface SBSDisplayToolServiceConnection : NSObject
- (void)swapDisplayWithSettings:(Swap)s completionHandler:(void (^)(NSError *))c;
- (void)replayHingeSamplesWithSettings:(Replay)s samplesPath:(NSString *)p completionHandler:(void (^)(NSError *))c;
- (void)unlockForTestingWithCompletion:(void (^)(void))c;  // its reply isn't an object
@end
static NSError *await(void (^call)(void (^)(NSError *))) {
  __block NSError *result = nil;
  dispatch_semaphore_t done = dispatch_semaphore_create(0);
  call(^(NSError *e) { result = e; dispatch_semaphore_signal(done); });
  if (dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 300 * NSEC_PER_SEC)))
    return [NSError errorWithDomain:@"devicehubctl" code:1 userInfo:@{NSLocalizedDescriptionKey: @"SpringBoard didn't answer"}];
  return result;
}
int main(int argc, char **argv) { @autoreleasepool {
  if (argc == 2 && !strcmp(argv[1], "angle")) {
    // CoreMotion's hinge angle: the one DeviceHub's pose buttons set.
    dlopen("/System/Library/Frameworks/CoreMotion.framework/CoreMotion", RTLD_NOW);
    CMAngleManager *m = [NSClassFromString(@"CMAngleManager") new];
    __block double degrees = -1;
    dispatch_semaphore_t got = dispatch_semaphore_create(0);
    [m startAngleUpdatesToQueue:[NSOperationQueue new] handler:^(id a) {
      degrees = [[a valueForKey:@"angleDegrees"] doubleValue];
      dispatch_semaphore_signal(got);
    }];
    long late = dispatch_semaphore_wait(got, dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC));
    [m stopAngleUpdates];
    if (late) return 1;
    printf("%.1f\n", degrees);
    return 0;
  }
  dlopen("/System/Library/PrivateFrameworks/SpringBoardServices.framework/SpringBoardServices", RTLD_NOW);
  void *foundation = dlopen("/System/Library/PrivateFrameworks/SpringBoardFoundation.framework/SpringBoardFoundation", RTLD_NOW);
  BOOL (*parseSwap)(NSArray *, Swap *, NSError **) = dlsym(foundation, "SBFDisplayToolSwapSettingsFromArguments");
  BOOL (*parseReplay)(NSArray *, Replay *, NSError **) = dlsym(foundation, "SBFHingeReplaySettingsFromArguments");
  Class connection = NSClassFromString(@"SBSDisplayToolServiceConnection");
  if (!parseSwap || !parseReplay || !connection || argc < 3) { fprintf(stderr, "This simulator runtime has no hinge test service.\n"); return 3; }
  SBSDisplayToolServiceConnection *c = [connection new];
  if (!strcmp(argv[1], "replay")) {
    NSMutableArray *args = [NSMutableArray array];
    for (int i = 2; i < argc; i++) [args addObject:@(argv[i])];
    Replay s = {0}; NSError *e = nil;
    if (!parseReplay(args, &s, &e)) { fprintf(stderr, "%s\n", e.localizedDescription.UTF8String); return 2; }
    e = await(^(void (^r)(NSError *)) { [c replayHingeSamplesWithSettings:s samplesPath:nil completionHandler:r]; });
    if (e) { fprintf(stderr, "%s\n", e.localizedDescription.UTF8String); return 1; }
    return 0;
  }
  // sweep <degrees>:<seconds>[:<hold>[:fade|continuous]] ...
  for (int i = 2; i < argc; i++) {
    NSArray *p = [@(argv[i]) componentsSeparatedByString:@":"];
    double degrees = [p[0] doubleValue], seconds = p.count > 1 ? [p[1] doubleValue] : 2, hold = p.count > 2 ? [p[2] doubleValue] : 0;
    NSMutableArray *args = [@[[NSString stringWithFormat:@"-position=%.6f", degrees / 180], [NSString stringWithFormat:@"-duration=%g", seconds], @"-wait"] mutableCopy];
    if (p.count > 3 && [p[3] length]) [args addObject:[@"-" stringByAppendingString:p[3]]];
    Swap s = {0}; NSError *e = nil;
    if (!parseSwap(args, &s, &e)) { fprintf(stderr, "%s\n", e.localizedDescription.UTF8String); return 2; }
    NSDate *start = [NSDate date];
    // Right after a pose press SpringBoard can still be finishing that swap.
    for (int tries = 0; tries < 20; tries++) {
      e = await(^(void (^r)(NSError *)) { [c swapDisplayWithSettings:s completionHandler:r]; });
      if (!e || ![e.localizedDescription containsString:@"in flight"]) break;
      usleep(500000);
    }
    if (e) { fprintf(stderr, "%s: %s\n", argv[i], e.localizedDescription.UTF8String); return 1; }
    printf("%s took %.2f s\n", argv[i], -start.timeIntervalSinceNow); fflush(stdout);
    if (hold > 0) usleep(hold * 1e6);
  }
  // The lock outlives a sweep by up to 10 s and SpringBoard drops DeviceHub's
  // pose presses while it's held. The angle stays where it is without it.
  dispatch_semaphore_t unlocked = dispatch_semaphore_create(0);
  [c unlockForTestingWithCompletion:^{ dispatch_semaphore_signal(unlocked); }];
  dispatch_semaphore_wait(unlocked, dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC));
  return 0;
} }
"""#

// The helper, built on first use and kept per source version.
// MARK: More than two fingers

// dtuhidd's digitizer message carries two points at most. Past two, a helper
// inside the simulator builds the touch itself: one IOHIDEvent per finger under
// a hand event, dispatched as the display's own touchscreen (dtuhidd's
// "CoreDevice touchscreen(<display id>)" service), so backboardd routes and maps
// it exactly as it does dtuhidd's touches. Points are in the same frame.
let touchHelperSource = #"""
#import <Foundation/Foundation.h>
#import <dlfcn.h>
#import <mach/mach_time.h>
typedef void *Ref;
static void *IOKit;
static void *sym(const char *name) {
  void *s = dlsym(IOKit, name);
  if (!s) { fprintf(stderr, "IOKit has no %s\n", name); exit(3); }
  return s;
}
// touch <display name> <steps>: steps are "<seconds> <s|m|e> x y [x y ...]" joined by ";",
// at seconds from the start, s/m/e for down, move and up, points 0-1 in the digitizer's frame.
int main(int argc, char **argv) { @autoreleasepool {
  if (argc != 3) { fprintf(stderr, "usage: touch-helper <display> <steps>\n"); return 2; }
  IOKit = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_NOW);
  dlopen("/System/Library/Frameworks/QuartzCore.framework/QuartzCore", RTLD_NOW);
  NSString *displayID = nil;
  for (id d in [NSClassFromString(@"CADisplay") valueForKey:@"displays"])
    if ([[d valueForKey:@"name"] isEqual:@(argv[1])]) displayID = [d valueForKey:@"uniqueId"];
  if (!displayID) { fprintf(stderr, "No display named %s.\n", argv[1]); return 4; }
  Ref (*createClient)(CFAllocatorRef, int, CFDictionaryRef) = sym("IOHIDEventSystemClientCreateWithType");
  CFArrayRef (*copyServices)(Ref) = sym("IOHIDEventSystemClientCopyServices");
  CFTypeRef (*copyProperty)(Ref, CFStringRef) = sym("IOHIDServiceClientCopyProperty");
  CFTypeRef (*registryID)(Ref) = sym("IOHIDServiceClientGetRegistryID");
  Ref (*hand)(CFAllocatorRef, uint64_t, uint32_t, uint32_t, uint32_t, uint32_t, uint32_t, double, double, double, double, double, Boolean, Boolean, uint32_t) = sym("IOHIDEventCreateDigitizerEvent");
  Ref (*finger)(CFAllocatorRef, uint64_t, uint32_t, uint32_t, uint32_t, double, double, double, double, double, Boolean, Boolean, uint32_t) = sym("IOHIDEventCreateDigitizerFingerEvent");
  void (*append)(Ref, Ref, uint32_t) = sym("IOHIDEventAppendEvent");
  void (*setSender)(Ref, uint64_t) = sym("IOHIDEventSetSenderID");
  void (*setInteger)(Ref, uint32_t, long) = sym("IOHIDEventSetIntegerValue");
  void (*dispatch)(Ref, Ref) = sym("IOHIDEventSystemClientDispatchEvent");
  Ref client = createClient(kCFAllocatorDefault, 1, NULL);  // admin
  if (!client) { fprintf(stderr, "Couldn't open the HID event system.\n"); return 5; }
  NSString *product = [NSString stringWithFormat:@"CoreDevice touchscreen(%@)", displayID];
  uint64_t sender = 0;
  for (id service in CFBridgingRelease(copyServices(client))) {
    NSString *name = CFBridgingRelease(copyProperty((__bridge Ref)service, CFSTR("Product")));
    if ([name isEqual:product]) sender = [(__bridge NSNumber *)registryID((__bridge Ref)service) unsignedLongLongValue];
  }
  if (!sender) { fprintf(stderr, "No touchscreen for display %s (%s).\n", argv[1], displayID.UTF8String); return 4; }
  mach_timebase_info_data_t base; mach_timebase_info(&base);
  uint64_t t0 = mach_absolute_time();
  for (NSString *step in [@(argv[2]) componentsSeparatedByString:@";"]) {
    NSArray<NSString *> *w = [step componentsSeparatedByString:@" "];
    if (w.count < 4) continue;
    uint64_t at = t0 + (uint64_t)([w[0] doubleValue] * 1e9 * base.denom / base.numer);
    mach_wait_until(at);
    char phase = [w[1] characterAtIndex:0];
    Boolean down = phase != 'e';
    uint32_t mask = phase == 'm' ? 4 : 3;  // Position, or Range|Touch
    uint64_t now = mach_absolute_time();
    Ref event = hand(kCFAllocatorDefault, now, 3, 0, 0, mask, 0, 0, 0, 0, 0, 0, down, down, 0);
    setInteger(event, (11 << 16) | 25, 1);  // DisplayIntegrated
    for (NSUInteger i = 2; i + 1 < w.count; i += 2) {
      uint32_t n = (uint32_t)(i / 2);
      Ref f = finger(kCFAllocatorDefault, now, n, n + 1, mask, [w[i] doubleValue], [w[i + 1] doubleValue], 0, down ? 1 : 0, 0, down, down, 0);
      append(event, f, 0);
      CFRelease(f);
    }
    setSender(event, sender);
    dispatch(client, event);
    CFRelease(event);
  }
  usleep(100000);
} return 0; }
"""#

// Plays timed steps of several fingers, each step's points already in the digitizer's frame.
func fingerSteps(_ udid: String, _ d: Display, _ steps: [(at: Double, phase: Phase, points: [Point])]) {
  let helper = simHelper("touch", touchHelperSource, entitlements: ["com.apple.private.hid.client.admin",
                                                                    "com.apple.private.hid.client.event-dispatch"],
                         frameworks: ["QuartzCore"])
  let text = steps.map { s in
    ([String(format: "%.4f", s.at), ["s", "m", "e"][Int(s.phase.rawValue)]]
     + s.points.flatMap { [String(format: "%.5f", min(max($0.x, 0), 1)), String(format: "%.5f", min(max($0.y, 0), 1))] }).joined(separator: " ")
  }.joined(separator: ";")
  let run = output("/usr/bin/xcrun", ["simctl", "spawn", udid, helper, d == .inner ? "LCD-1" : "LCD", text])
  guard run.status == 0 else { fail("The touch helper failed: \(run.text.trimmingCharacters(in: .whitespacesAndNewlines))") }
}

// Helpers that run inside the simulator, built with the simulator SDK on first
// use, signed ad hoc with the entitlements they need, and kept per source version.
func simHelper(_ name: String, _ source: String, entitlements: [String], frameworks: [String] = []) -> String {
  let hash = source.utf8.reduce(UInt64(14695981039346656037)) { ($0 ^ UInt64($1)) &* 1099511628211 }
  let dir = (NSHomeDirectory() as NSString).appendingPathComponent("Library/Caches/devicehubctl")
  let path = (dir as NSString).appendingPathComponent("\(name)-helper-" + String(hash, radix: 16))
  if FileManager.default.isExecutableFile(atPath: path) { return path }
  try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
  let sourceFile = path + ".m", entitlementsFile = path + ".plist", building = path + ".\(getpid())"
  defer { for f in [sourceFile, entitlementsFile, building] { try? FileManager.default.removeItem(atPath: f) } }
  let plist = """
  <?xml version="1.0" encoding="UTF-8"?>
  <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
  <plist version="1.0"><dict>\(entitlements.map { "<key>\($0)</key><true/>" }.joined())</dict></plist>
  """
  try? source.write(toFile: sourceFile, atomically: true, encoding: .utf8)
  try? plist.write(toFile: entitlementsFile, atomically: true, encoding: .utf8)
  let built = output("/usr/bin/xcrun", ["--sdk", "iphonesimulator", "clang", "-fobjc-arc", "-arch", "arm64",
                                        "-mios-simulator-version-min=27.1"] + (["Foundation"] + frameworks).flatMap { ["-framework", $0] }
                                        + ["-Wl,-sectcreate,__TEXT,__entitlements," + entitlementsFile, sourceFile, "-o", building])
  guard built.status == 0 else { fail("Couldn't build the \(name) helper:\n\(built.text)") }
  guard output("/usr/bin/codesign", ["-s", "-", "-f", building]).status == 0 else { fail("Couldn't sign the \(name) helper.") }
  try? FileManager.default.moveItem(atPath: building, toPath: path)
  return path
}

func hingeHelper() -> String {
  simHelper("hinge", hingeHelperSource, entitlements: ["com.apple.springboard.sbdisplay.service"])
}

func runHingeHelper(_ udid: String, _ arguments: [String]) -> Int32 {
  let p = Process()
  p.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
  p.arguments = ["simctl", "spawn", udid, hingeHelper()] + arguments
  try! p.run()
  p.waitUntilExit()
  return p.terminationStatus
}

// The angle the last sweep left the hinge at, kept per simulator. DeviceHub
// doesn't know it: its own angle stays where its last pose button put it, and
// it sends that angle again with every rotation (on a Duo, orientation reaches
// SpringBoard as a device pose that carries the hinge too). So `rotate` puts
// the swept angle back afterwards. A pose press or a replay clears it.
func sweptFile(_ udid: String) -> String {
  (NSTemporaryDirectory() as NSString).appendingPathComponent("devicehubctl-swept-\(udid)")
}
func sweptAngle(_ udid: String) -> Double? {
  (try? String(contentsOfFile: sweptFile(udid), encoding: .utf8)).flatMap { Double($0) }
}
func recordSwept(_ udid: String, _ degrees: Double?) {
  if let degrees {
    try? String(degrees).write(toFile: sweptFile(udid), atomically: true, encoding: .utf8)
  } else {
    try? FileManager.default.removeItem(atPath: sweptFile(udid))
  }
}

// MARK: State

// SpringBoard logs the device pose it is using whenever it holds back or applies
// an orientation change: after every fold, sweep and rotation. The last such
// line is the hinge and orientation apps have, which neither DeviceHub nor
// CoreMotion knows after a sweep.
struct Pose { var degrees: String, status: String, device: String, cover: String?, at: Date }

func springBoardPose(_ udid: String) -> Pose? {
  let log = output("/usr/bin/xcrun", ["simctl", "spawn", udid, "log", "show", "--last", "1h", "--style", "compact",
                                      "--predicate", "process == \"SpringBoard\" AND eventMessage CONTAINS \"currentPose:\""]).text
  guard let line = log.split(separator: "\n").last(where: { $0.contains("currentPose:") }) else { return nil }
  let text = String(line)
  let pattern = #"currentPose: ([0-9.]+)° \([^)]*\): ([A-Za-z]+)[^\[]*\[device:([A-Za-z]+)(?: cover:([A-Za-z]+))?\]"#
  guard let re = try? NSRegularExpression(pattern: pattern),
        let m = re.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) else { return nil }
  func group(_ i: Int) -> String? { Range(m.range(at: i), in: text).map { String(text[$0]) } }
  let stamp = DateFormatter()
  stamp.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
  let at = stamp.date(from: String(text.prefix(23))) ?? Date()
  return Pose(degrees: group(1) ?? "?", status: group(2) ?? "?", device: group(3) ?? "?", cover: group(4), at: at)
}

func orientationName(_ code: String) -> String {
  ["Pu": "portrait", "Pd": "upside down", "Ll": "landscape left", "Lr": "landscape right", "Fu": "face up", "Fd": "face down"][code] ?? code
}

func state(_ udid: String) {
  let duo = isDuo(udid)
  if duo {
    if let p = springBoardPose(udid) {
      let age = Int(Date().timeIntervalSince(p.at))
      let cover = p.cover.map { ", outer display \(orientationName($0))" } ?? ""
      print("hinge: \(p.degrees)° \(p.status), device \(orientationName(p.device))\(cover) (SpringBoard, \(age) s ago)")
    } else {
      print("hinge: SpringBoard hasn't logged a pose in the last hour")
    }
    let own = output("/usr/bin/xcrun", ["simctl", "spawn", udid, hingeHelper(), "angle"])
    let angle = own.status == 0 ? own.text.trimmingCharacters(in: .whitespacesAndNewlines) + "°" : "unknown"
    print("DeviceHub's hinge: \(angle) (pose and rotate move the hinge here)")
    if let swept = sweptAngle(udid) { print("last sweep: \(String(format: "%g", swept))° (rotate sweeps back to it)") }
  }
  for (name, number) in duo ? [("outer", 1), ("inner", 3)] : [("screen", 1)] {
    guard let shot = screenshot(udid, number, fresh: true) else { print("\(name) display: no screenshot"); continue }
    let live = shot.grey.contains { $0 > 8 }
    let shape = shot.size.width > shot.size.height ? "landscape" : "portrait"
    print("\(name) display: \(live ? "live" : "black"), \(shape) (\(Int(shot.size.width))x\(Int(shot.size.height)))")
  }
  print("rotations recorded: \(recordedTurns(udid)) (quarter turns right, for touches)")
}

// degrees:seconds[:hold], checked here so a typo fails before anything moves.
func hingeStep(_ text: String) -> String {
  let n = text.split(separator: ":", omittingEmptySubsequences: false).map { Double($0) }
  guard (1...3).contains(n.count), !n.contains(where: { $0 == nil }), let degrees = n[0], (0...180).contains(degrees),
        n.dropFirst().allSatisfy({ $0! >= 0 }) else {
    fail("A step is <degrees 0-180>[:<seconds>[:<hold seconds>]], not \"\(text)\".")
  }
  return text
}

func hinge(_ udid: String, _ rest: [String]) -> Never {
  guard isDuo(udid) else { fail("Only an iPhone Duo has a hinge.") }
  var rest = rest
  var profile = ""
  for flag in ["fade", "continuous"] {
    if let i = rest.firstIndex(of: "--" + flag) { profile = flag; rest.remove(at: i) }
  }
  switch rest.first {
  case "replay"?:
    guard rest.count >= 2, ["fast", "medium", "slow"].contains(rest[1]) else { fail(usage) }
    let direction = rest.count > 2 ? rest[2] : "both"
    guard ["open", "close", "both"].contains(direction) else { fail(usage) }
    // Where a replay ends isn't known here, so nothing is put back after a rotate.
    recordSwept(udid, nil)
    exit(runHingeHelper(udid, ["replay", "-band=" + rest[1], "-count=1", "-direction=" + direction]))
  case "timeline"?:
    guard rest.count > 1 else { fail(usage) }
    let steps = rest.dropFirst().map(hingeStep)
    let status = runHingeHelper(udid, ["sweep"] + steps)
    if status == 0 { recordSwept(udid, Double(steps.last!.split(separator: ":")[0])) }
    exit(status)
  default:
    guard (1...2).contains(rest.count), Double(rest[0]) != nil, rest.count == 1 || Double(rest[1]) != nil else { fail(usage) }
    _ = hingeStep(rest.joined(separator: ":"))
    let seconds = rest.count > 1 ? rest[1] : "2"
    let status = runHingeHelper(udid, ["sweep", "\(rest[0]):\(seconds):0:\(profile)"])
    if status == 0 { recordSwept(udid, Double(rest[0])) }
    exit(status)
  }
}

let version = "0.9.0"

let usage = """
usage: devicehubctl <udid> controls            list the device's buttons
       devicehubctl <udid> press <label>       press one by its label
       devicehubctl <udid> pose closed|partial|open
       devicehubctl <udid> hinge <degrees> [seconds] [--fade|--continuous]
                                               sweep a Duo's hinge to any angle (2 s).
                                               --fade hands off the display near 85
                                               degrees, --continuous near 20
       devicehubctl <udid> hinge timeline <degrees>[:<seconds>[:<hold>]] ...
       devicehubctl <udid> hinge replay fast|medium|slow [open|close|both]
                                               play a fold recorded from a real Duo
       devicehubctl <udid> rotate [times]      rotate right, 90 degrees each (after a
                                               hinge sweep, sweeps back to its angle)
       devicehubctl <udid> state               hinge angle and status apps have, which
                                               display is live, and its orientation
       devicehubctl <udid> tree                what's on the device's screen
       devicehubctl <udid> tap <label|id>      tap something on the screen
                                               (<label>#2 picks the second of several)
       devicehubctl <udid> type <text>         type with the on-screen keyboard
       devicehubctl <udid> longpress <label|id> [seconds]
                                               touch and hold it (1.2 s)
       devicehubctl <udid> split <icon> [<bundle id>]
                                               open a Home Screen app in Split View,
                                               and launch another app beside it
       devicehubctl <udid> resize <width> <height> [<x> <y>]
                                               the device's DeviceHub window, in points
       devicehubctl <udid> adjust "<label>" up|down [times]
                                               step a slider or adjustable control
       devicehubctl <udid> touch <x> <y> [<x> <y> ...] [seconds]
       devicehubctl <udid> drag <x1> <y1> <x2> <y2> [seconds]
                                               touch or drag at fractions (0-1) of
                                               the display's simctl screenshot.
                                               Several touches go 0.3 s apart
       devicehubctl <udid> pinch <x> <y> <from> <to> [seconds]
                                               two fingers centred on x y, the gap
                                               between them going from one fraction
                                               of the width to another: from < to
                                               zooms in, from > to zooms out (0.6 s)
       devicehubctl <udid> twofinger <ax> <ay> <bx> <by> <ax2> <ay2> <bx2> <by2> [seconds]
                                               two fingers each moving from a to a2
                                               and b to b2: a rotation or a pan
       devicehubctl <udid> fingers <n> tap <x> <y> [times]
       devicehubctl <udid> fingers <n> swipe <x1> <y1> <x2> <y2> [seconds]
       devicehubctl <udid> fingers <n> pinch <x> <y> <from> <to> [seconds [degrees]]
       devicehubctl <udid> fingers <n> rotate <x> <y> <width> <degrees> [seconds]
                                               1 to 10 fingers at once: a row 60
                                               points apart for tap and swipe, a
                                               circle (widths are fractions of the
                                               width) for pinch and rotate; degrees
                                               turn it clockwise along the circle
       devicehubctl <udid> fingers path "<x,y x,y ...>" ["<x,y ...>" ...] [seconds]
                                               each quoted list is one finger's
                                               waypoints; it follows a smooth curve
                                               through them at an even speed (0.8 s)
       devicehubctl <udid> fingers script <file|->
                                               lines "<seconds> x y [x y ...]": down
                                               at the first line, up at the last
       devicehubctl <udid> play <file|-> [--t0 <epoch>]  a timed script over one connection:
                                               lines "<at> <x> <y> [hold]" or
                                               "<at> drag <x1> <y1> <x2> <y2> [seconds [rest]]",
                                               at in seconds after the first line's
                                               clock starts; prints when each one lands

<udid> may be "booted" when exactly one simulator is booted.
On an iPhone Duo, touches go to the live display. --display outer|inner
picks one instead.
"""

let started = Date()
var args = Array(CommandLine.arguments.dropFirst())
if args.first == "--version" { print(version); exit(0) }
if args.first == "-h" || args.first == "--help" { print(usage); exit(0) }
var displayOverride: Display?
if let i = args.firstIndex(of: "--display") {
  guard i + 1 < args.count, let d = ["outer": Display.outer, "inner": .inner][args[i + 1]] else { fail(usage) }
  displayOverride = d
  args.removeSubrange(i...(i + 1))
}
guard args.count >= 2 else { fail(usage) }
let udid = args[0]

// touch, drag, state and hinge don't need DeviceHub's window, only a booted simulator.
func numbers(_ from: ArraySlice<String>) -> [Double] {
  let n = from.compactMap(Double.init)
  guard n.count == from.count else { fail(usage) }
  return n
}
// play: every touch of a recorded take on one clock, instead of 3-4 s per run.
if args[1] == "play" && (args.count == 3 || (args.count == 5 && args[3] == "--t0")) {
  let device = simDevice(udid)
  guard device.state == "Booted" else { fail("\(device.name) is \(device.state). Boot it first: xcrun simctl boot \(device.udid)") }
  let text = args[2] == "-" ? String(decoding: FileHandle.standardInput.readDataToEndOfFile(), as: UTF8.self)
                            : ((try? String(contentsOfFile: args[2], encoding: .utf8)) ?? { fail("Can't read \(args[2]).") }())
  enum Step { case tap(Double, Point, Double), drag(Double, Point, Point, Double, Double) }
  let d = liveDisplay(device.udid, override: displayOverride)
  func pt(_ x: Double, _ y: Double) -> Point {
    guard (0...1).contains(x), (0...1).contains(y) else { fail("x and y are fractions of the screenshot, from 0 to 1.") }
    return touchPoint((x, y), device.udid, on: d)
  }
  var steps: [Step] = []
  for raw in text.split(separator: "\n") {
    let w = raw.split(separator: " ").map(String.init)
    if w.isEmpty || w[0].hasPrefix("#") { continue }
    if w.count >= 6, w[1] == "drag" {
      let n = numbers(w[2...].prefix(6)[...])
      steps.append(.drag(Double(w[0]) ?? { fail("Bad time: \(raw)") }(), pt(n[0], n[1]), pt(n[2], n[3]), n.count > 4 ? n[4] : 0.5, n.count > 5 ? n[5] : 0))
    } else {
      let n = numbers(w[...])
      guard n.count == 3 || n.count == 4 else { fail("Bad line: \(raw)") }
      steps.append(.tap(n[0], pt(n[1], n[2]), n.count > 3 ? n[3] : 0.1))
    }
  }
  // --t0 <epoch>: run on an earlier clock, so a take can be split around other commands.
  let given = args.count == 5 ? Double(args[4]) : nil
  touches(device.udid, display: digitizerTarget(d)) { send in
    let t0 = given.map { Date(timeIntervalSince1970: $0) } ?? Date()
    print(String(format: "start %.3f", t0.timeIntervalSince1970)); fflush(stdout)
    func wait(_ at: Double) {
      let gap = at - Date().timeIntervalSince(t0)
      if gap > 0 { usleep(useconds_t(gap * 1_000_000)) }
    }
    for s in steps {
      switch s {
      case let .tap(at, p, hold):
        wait(at)
        print(String(format: "%.3f tap", Date().timeIntervalSince(t0))); fflush(stdout)
        send(.start, p); usleep(useconds_t(hold * 1_000_000)); send(.end, p)
      case let .drag(at, a, b, seconds, rest):
        wait(at)
        print(String(format: "%.3f drag", Date().timeIntervalSince(t0))); fflush(stdout)
        let n = max(2, Int(seconds / 0.016))
        send(.start, a)
        for i in 1...n {
          usleep(useconds_t(seconds / Double(n) * 1_000_000))
          let t = Double(i) / Double(n)
          send(.move, (a.x + (b.x - a.x) * t, a.y + (b.y - a.y) * t))
        }
        // Resting before the lift leaves no fling, so a scroll lands where it was dragged to.
        if rest > 0 { usleep(useconds_t(rest * 1_000_000)); send(.move, b) }
        send(.end, b)
      }
    }
  }
  exit(0)
}
if args[1] == "touch" || args[1] == "drag" {
  let device = simDevice(udid)
  guard device.state == "Booted" else { fail("\(device.name) is \(device.state). Boot it first: xcrun simctl boot \(device.udid)") }
  let n = numbers(args[2...])
  let points = args[1] == "touch" ? max(2, n.count / 2 * 2) : 4
  guard n.count == points || n.count == points + 1 else { fail(usage) }
  guard n.prefix(points).allSatisfy({ (0...1).contains($0) }) else {
    fail("x and y are fractions of the screenshot, from 0 to 1.")
  }
  let d = liveDisplay(device.udid, override: displayOverride)
  if args[1] == "touch" {
    // Several points go over one connection, 0.3 s apart, so they land inside
    // whatever window an app gives (a menu that fades, a double tap) instead of
    // 3 to 4 s apart as separate runs.
    let seconds = n.count > points ? n[points] : 0.1
    let at = stride(from: 0, to: points, by: 2).map { touchPoint((n[$0], n[$0 + 1]), device.udid, on: d) }
    touches(device.udid, display: digitizerTarget(d)) { send in
      for (i, p) in at.enumerated() {
        if i > 0 { usleep(300_000) }
        send(.start, p)
        usleep(useconds_t(seconds * 1_000_000))
        send(.end, p)
      }
    }
  } else {
    drag(device.udid, display: digitizerTarget(d), from: touchPoint((n[0], n[1]), device.udid, on: d),
         to: touchPoint((n[2], n[3]), device.udid, on: d), seconds: n.count > 4 ? n[4] : 0.5)
  }
  exit(0)
}

// pinch: two fingers level with each other, centred on x y, going from one gap
// to another (fractions of the screenshot's width). twofinger: any two-finger
// move, for a rotation or a two-finger pan.
if args[1] == "pinch" || args[1] == "twofinger" {
  let device = simDevice(udid)
  guard device.state == "Booted" else { fail("\(device.name) is \(device.state). Boot it first: xcrun simctl boot \(device.udid)") }
  let n = numbers(args[2...])
  let count = args[1] == "pinch" ? 4 : 8
  guard n.count == count || n.count == count + 1 else { fail(usage) }
  let seconds = n.count > count ? n[count] : 0.6
  var shot: [Double]
  if args[1] == "pinch" {
    let (x, y, from, to) = (n[0], n[1], n[2], n[3])
    guard from > 0, to > 0 else { fail("The gaps between the fingers have to be above 0.") }
    shot = [x - from / 2, y, x + from / 2, y, x - to / 2, y, x + to / 2, y]
  } else {
    shot = Array(n.prefix(8))
  }
  guard shot.allSatisfy({ (0...1).contains($0) }) else {
    fail(args[1] == "pinch" ? "Both fingers have to stay on the screen: x plus or minus half a gap has to be between 0 and 1."
                            : "x and y are fractions of the screenshot, from 0 to 1.")
  }
  let d = liveDisplay(device.udid, override: displayOverride)
  let p = stride(from: 0, to: 8, by: 2).map { touchPoint((shot[$0], shot[$0 + 1]), device.udid, on: d) }
  twoFinger(device.udid, display: digitizerTarget(d), from: (p[0], p[1]), to: (p[2], p[3]), seconds: seconds)
  exit(0)
}

// fingers <n> tap|swipe|pinch: three or more fingers at once, through the touch helper.
// A smooth curve through waypoints (Catmull-Rom), walked at an even speed:
// position by distance travelled in pixels, so a short hop and a long sweep
// in one path aren't drawn at the same pace.
func curve(_ waypoints: [Point], pixels: CGSize) -> (Double) -> Point {
  guard waypoints.count > 1 else { return { _ in waypoints[0] } }
  let w = Double(pixels.width), h = Double(pixels.height)
  let p = [waypoints[0]] + waypoints + [waypoints[waypoints.count - 1]]
  var dense: [Point] = []
  for i in 1..<(p.count - 2) {
    for k in 0..<40 {
      let t = Double(k) / 40, t2 = t * t, t3 = t2 * t
      func c(_ a: Double, _ b: Double, _ e: Double, _ f: Double) -> Double {
        0.5 * (2 * b + (e - a) * t + (2 * a - 5 * b + 4 * e - f) * t2 + (3 * b - a - 3 * e + f) * t3)
      }
      dense.append((c(p[i - 1].x, p[i].x, p[i + 1].x, p[i + 2].x), c(p[i - 1].y, p[i].y, p[i + 1].y, p[i + 2].y)))
    }
  }
  dense.append(waypoints[waypoints.count - 1])
  var walked = [0.0]
  for i in 1..<dense.count {
    walked.append(walked[i - 1] + hypot((dense[i].x - dense[i - 1].x) * w, (dense[i].y - dense[i - 1].y) * h))
  }
  let total = max(walked[walked.count - 1], 1e-9)
  return { t in
    let want = min(max(t, 0), 1) * total
    var i = 1
    while i < walked.count - 1 && walked[i] < want { i += 1 }
    let span = walked[i] - walked[i - 1]
    let f = span > 0 ? (want - walked[i - 1]) / span : 0
    return (dense[i - 1].x + (dense[i].x - dense[i - 1].x) * f, dense[i - 1].y + (dense[i].y - dense[i - 1].y) * f)
  }
}

// fingers <n> tap|swipe|pinch|rotate, fingers path, fingers script: any number of
// fingers along any path, through the touch helper.
if args[1] == "fingers" && args.count >= 4 {
  let device = simDevice(udid)
  guard device.state == "Booted" else { fail("\(device.name) is \(device.state). Boot it first: xcrun simctl boot \(device.udid)") }
  let named = args[2] == "path" || args[2] == "script"
  let count = named ? 0 : (Int(args[2]) ?? 0)
  guard named || (1...10).contains(count) else { fail("fingers takes 1 to 10 fingers.") }
  let kind = named ? args[2] : args[3]
  let d = liveDisplay(device.udid, override: displayOverride)
  guard let size = screenshot(device.udid, screenshotNumber(d))?.size else { fail("Couldn't take a screenshot of the display.") }
  // Fingers 60 points apart (180 pixels at 3x), as fractions of the screenshot.
  let gap = 180 / Double(size.width)
  let aspect = Double(size.width) / Double(size.height)
  func row(_ x: Double, _ y: Double) -> [Point] {
    (0..<count).map { (x + (Double($0) - Double(count - 1) / 2) * gap, y) }
  }
  // Evenly round a circle `across` wide (a fraction of the width), the first finger
  // on the left, turned `degrees` clockwise: two unturned make a level pinch.
  func ring(_ x: Double, _ y: Double, _ across: Double, turned degrees: Double = 0) -> [Point] {
    (0..<count).map { i in
      let a = Double.pi + 2 * Double.pi * Double(i) / Double(count) + degrees * Double.pi / 180
      return (x + across / 2 * cos(a), y + across / 2 * sin(a) * aspect)
    }
  }
  var steps: [(at: Double, phase: Phase, points: [Point])] = []
  // Down at where(0), 60 moves a second along where(t), up at where(1).
  func motion(seconds: Double, _ where_: (Double) -> [Point]) {
    let frames = max(2, Int(seconds / 0.016))
    steps.append((0, .start, where_(0)))
    for i in 1...frames { steps.append((seconds * Double(i) / Double(frames), .move, where_(Double(i) / Double(frames)))) }
    steps.append((seconds + 0.016, .end, where_(1)))
  }
  func lerp(_ a: Double, _ b: Double, _ t: Double) -> Double { a + (b - a) * t }
  switch kind {
  case "tap":
    let n = numbers(args[4...])
    guard n.count == 2 || n.count == 3 else { fail(usage) }
    let times = n.count > 2 ? Int(n[2]) : 1
    guard (1...5).contains(times) else { fail("tap takes 1 to 5 taps.") }
    let at = row(n[0], n[1])
    for i in 0..<times {
      let t = Double(i) * 0.25
      steps += [(t, .start, at), (t + 0.08, .end, at)]
    }
  case "swipe":
    let n = numbers(args[4...])
    guard n.count == 4 || n.count == 5 else { fail(usage) }
    motion(seconds: n.count > 4 ? n[4] : 0.4) { t in row(lerp(n[0], n[2], t), lerp(n[1], n[3], t)) }
  case "pinch":
    // x y from to [seconds [degrees]]: with degrees, the circle turns as it grows, a spiral.
    let n = numbers(args[4...])
    guard (4...6).contains(n.count) else { fail(usage) }
    guard n[2] > 0, n[3] > 0 else { fail("The circle's sizes have to be above 0.") }
    let degrees = n.count > 5 ? n[5] : 0
    motion(seconds: n.count > 4 ? n[4] : 0.6) { t in ring(n[0], n[1], lerp(n[2], n[3], t), turned: degrees * t) }
  case "rotate":
    // x y width degrees [seconds]: the fingers go round the circle itself, so their gap holds.
    let n = numbers(args[4...])
    guard n.count == 4 || n.count == 5 else { fail(usage) }
    guard n[2] > 0 else { fail("The circle's size has to be above 0.") }
    motion(seconds: n.count > 4 ? n[4] : 0.8) { t in ring(n[0], n[1], n[2], turned: n[3] * t) }
  case "path":
    // path "<x,y x,y ...>" ["<x,y ...>" ...] [seconds]: one quoted list per finger.
    var lists = Array(args[3...])
    let seconds = lists.last.flatMap(Double.init).map { s -> Double in lists.removeLast(); return s } ?? 0.8
    guard (1...10).contains(lists.count) else { fail("path takes 1 to 10 fingers, one quoted list of x,y points each.") }
    let paths = lists.map { list -> (Double) -> Point in
      let pts = list.split(separator: " ").map { pair -> Point in
        let xy = pair.split(separator: ",").compactMap { Double($0) }
        guard xy.count == 2 else { fail("Bad point \"\(pair)\": write each as x,y, like 0.2,0.5") }
        return (xy[0], xy[1])
      }
      guard !pts.isEmpty else { fail("Each finger needs at least one point.") }
      return curve(pts, pixels: size)
    }
    motion(seconds: seconds) { t in paths.map { $0(t) } }
  case "script":
    // script <file|->: lines "<seconds> x y [x y ...]", the same number of fingers on
    // every line; down at the first, up at the last.
    guard args.count == 4 else { fail(usage) }
    let text = args[3] == "-" ? String(decoding: FileHandle.standardInput.readDataToEndOfFile(), as: UTF8.self)
                              : ((try? String(contentsOfFile: args[3], encoding: .utf8)) ?? { fail("Can't read \(args[3]).") }())
    let frames = text.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
      .filter { !$0.isEmpty && !$0.hasPrefix("#") }
      .map { line -> [Double] in
        let v = line.split(separator: " ").compactMap { Double($0) }
        guard v.count >= 3, v.count % 2 == 1 else { fail("Bad line: \(line)") }
        return v
      }
    guard frames.count >= 2 else { fail("A script needs at least two lines: where the fingers go down and where they lift.") }
    guard Set(frames.map(\.count)).count == 1 else { fail("Every line needs the same number of fingers.") }
    guard frames.count * frames[0].count < 60_000 else { fail("That script is too long for one run. Split it.") }
    guard zip(frames, frames.dropFirst()).allSatisfy({ $0[0] <= $1[0] }) else { fail("Times have to go up line by line.") }
    for (i, f) in frames.enumerated() {
      let pts = stride(from: 1, to: f.count, by: 2).map { (f[$0], f[$0 + 1]) }
      steps.append((f[0] - frames[0][0], i == 0 ? .start : (i == frames.count - 1 ? .end : .move), pts))
    }
  default:
    fail(usage)
  }
  guard steps.flatMap(\.points).allSatisfy({ (0...1).contains($0.x) && (0...1).contains($0.y) }) else {
    fail("Every finger has to stay on the screen. Move the centre in, or make the gesture smaller.")
  }
  let toDigitizer = touchPoints(device.udid, on: d)
  fingerSteps(device.udid, d, steps.map { ($0.at, $0.phase, $0.points.map(toDigitizer)) })
  exit(0)
}

if args[1] == "state" {
  let device = simDevice(udid)
  guard device.state == "Booted" else { fail("\(device.name) is \(device.state). Boot it first: xcrun simctl boot \(device.udid)") }
  state(device.udid)
  exit(0)
}

if args[1] == "hinge" {
  let device = simDevice(udid)
  guard device.state == "Booted" else { fail("\(device.name) is \(device.state). Boot it first: xcrun simctl boot \(device.udid)") }
  hinge(device.udid, Array(args[2...]))
}

let app = deviceHub()
let w = window(for: udid, app)
let target = selectedUDID(w) ?? simDevice(udid).udid

switch args[1] {
case "controls":
  for b in controls(w) { print(str(b, "AXDescription")) }
case "press" where args.count == 3:
  press(w, args[2])
  // Keep the turn count true for touches when rotating by hand.
  switch args[2].lowercased() {
  case "rotate right": recordTurns(target, recordedTurns(target) + 1)
  case "rotate left": recordTurns(target, recordedTurns(target) - 1)
  default: break
  }
case "pose" where args.count == 3:
  let labels = ["closed": "Closed", "partial": "Partially Open", "open": "Open"]
  guard let label = labels[args[2]] else { fail(usage) }
  // Once (12-01) the window showed an ordinary iPhone's controls (Home,
  // Screenshot, Record, Rotate Left) for a booted Duo, and it didn't come
  // back. Not reproduced since; showing the device again is what reattach
  // does for an empty screen tree.
  let hasPose = { controls(w).contains { str($0, "AXDescription").caseInsensitiveCompare(label) == .orderedSame } ? true : nil }
  if waitFor(5, hasPose) == nil {
    reattach(w, target)
    if waitFor(5, hasPose) == nil {
      let have = controls(w).map { str($0, "AXDescription") }.joined(separator: ", ")
      fail("No \"\(label)\" control in the window \"\(str(w, "AXTitle"))\", even after showing the device again. It has: \(have)")
    }
  }
  press(w, label)
  recordSwept(target, nil)
  settle(w, target, live: args[2] == "closed" ? .outer : .inner, since: started, label)
case "rotate":
  let times = args.count > 2 ? Int(args[2]) ?? 1 : 1
  // Some devices (the iPhone SE) only offer Rotate Left; three of those turn
  // the device right once.
  let hasRight = controls(w).contains { str($0, "AXDescription").caseInsensitiveCompare("Rotate Right") == .orderedSame }
  for _ in 0..<times {
    for _ in 0..<(hasRight ? 1 : 3) {
      press(w, hasRight ? "Rotate Right" : "Rotate Left")
      usleep(700_000)
    }
  }
  recordTurns(target, recordedTurns(target) + times)
  if let degrees = sweptAngle(target) {
    // DeviceHub's rotation carried its own hinge angle; sweep back.
    usleep(700_000)
    let back = String(format: "%g", degrees)
    // Below 85 degrees the fade profile, which hands the display off near 85,
    // so a sweep back from DeviceHub's closed pose doesn't light the inner display.
    if runHingeHelper(target, ["sweep", "\(back):0:0:\(degrees < 85 ? "fade" : "")"]) == 0 {
      print("DeviceHub's rotate moved the hinge to its own pose; swept it back to \(back)°.")
    } else {
      FileHandle.standardError.write("DeviceHub's rotate moved the hinge to its own pose, and sweeping back to \(back)° failed.\n".data(using: .utf8)!)
    }
  }
case "tree":
  let elements = screenElements(w, target)
  guard !elements.isEmpty else { fail("DeviceHub isn't showing anything on this device's screen yet.") }
  for e in elements {
    let role = str(e, "AXRole").replacingOccurrences(of: "AX", with: "")
    var line = "\(role) \"\(label(e))\""
    if !value(e).isEmpty { line += " value=\"\(value(e))\"" }
    if !str(e, "AXIdentifier").isEmpty { line += " id=\(str(e, "AXIdentifier"))" }
    print(line)
  }
case "type" where args.count == 3:
  type(w, target, args[2])
case "tap" where args.count == 3:
  tap(w, target, args[2])
case "resize" where args.count == 4 || args.count == 6:
  // The device's window, in points (and where, with x y): a bigger window records
  // the device at more pixels with ScreenCaptureKit.
  guard let width = Double(args[2]), let height = Double(args[3]) else { fail(usage) }
  if args.count == 6, let x = Double(args[4]), let y = Double(args[5]) {
    var p = CGPoint(x: x, y: y)
    AXUIElementSetAttributeValue(w, kAXPositionAttribute as CFString, AXValueCreate(.cgPoint, &p)!)
  }
  var size = CGSize(width: width, height: height)
  let err = AXUIElementSetAttributeValue(w, kAXSizeAttribute as CFString, AXValueCreate(.cgSize, &size)!)
  if err != .success { fail("DeviceHub didn't resize the window (\(err.rawValue)).") }
case "adjust" where args.count == 4 || args.count == 5:
  // A slider or adjustable picker, one VoiceOver step at a time (no position needed).
  guard ["up", "down"].contains(args[3]), let times = args.count == 5 ? Int(args[4]) : 1, times > 0 else { fail(usage) }
  let e = onScreenOrFail(w, target, args[2])
  for i in 0..<times {
    if i > 0 { usleep(150_000) }
    let err = AXUIElementPerformAction(e, (args[3] == "up" ? "AXIncrement" : "AXDecrement") as CFString)
    if err != .success && err != .cannotComplete { fail("Couldn't adjust \"\(args[2])\" (\(err.rawValue)).") }
  }
case "longpress" where args.count == 3 || args.count == 4:
  let seconds = args.count == 4 ? Double(args[3]) ?? -1 : 1.2
  guard seconds > 0 else { fail(usage) }
  longPress(w, target, args[2], seconds: seconds, display: displayOverride)
case "split" where args.count == 3 || args.count == 4:
  split(w, target, args[2], bundleID: args.count == 4 ? args[3] : nil, display: displayOverride)
default:
  fail(usage)
}
