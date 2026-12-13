// Menu bar item for slurp-to-s3. It READS the small status file that
// scripts/backup.sh writes, and asks macOS which file the running upload has
// open. Its only actions: start the backup agent now (launchctl kickstart) or
// stop a running backup (SIGTERM, which the script handles as "interrupted").
// It never touches AWS or your files.
//
//   slurp-to-s3-menu [path/to/status.json]
//
// Installed and kept running by `make install` (launchd agent com.slurp-to-s3.menu).
import AppKit

let home = NSHomeDirectory()
let statusPath = CommandLine.arguments.count > 1
  ? CommandLine.arguments[1]
  : home + "/Library/Application Support/slurp-to-s3/status.json"
let logDir = home + "/Library/Logs/slurp-to-s3"
let backupAgent = "gui/\(getuid())/com.slurp-to-s3.backup"

func size(_ bytes: Double) -> String {
  let f = ByteCountFormatter()
  f.countStyle = .binary
  return f.string(fromByteCount: Int64(bytes))
}

func ago(_ epoch: Double) -> String {
  let f = RelativeDateTimeFormatter()
  f.unitsStyle = .short
  return f.localizedString(for: Date(timeIntervalSince1970: epoch), relativeTo: Date())
}

func num(_ v: Any?) -> Double { (v as? NSNumber)?.doubleValue ?? 0 }

// The menu is at most 15% of the screen wide. Lines that would be wider
// are cut in the middle, so a path keeps its top folder and its file name.
func maxMenuWidth() -> CGFloat {
  max(200, (NSScreen.main?.frame.width ?? 1440) * 0.15)
}

func fit(_ text: String, _ width: CGFloat, font: NSFont = .menuFont(ofSize: 0)) -> String {
  func w(_ s: String) -> CGFloat { (s as NSString).size(withAttributes: [.font: font]).width }
  if w(text) <= width { return text }
  let chars = Array(text)
  var lo = 0, hi = chars.count   // how many characters to keep, split around the "…"
  while lo < hi {
    let mid = (lo + hi + 1) / 2
    let candidate = String(chars.prefix(mid / 2)) + "…" + String(chars.suffix(mid - mid / 2))
    if w(candidate) <= width { lo = mid } else { hi = mid - 1 }
  }
  return String(chars.prefix(lo / 2)) + "…" + String(chars.suffix(lo - lo / 2))
}

// ---- which file is uploading right now ----
// The AWS CLI only reports a file once it's done, so look at what the backup's
// processes (backup.sh → caffeinate → aws) have open instead.
func childPids(_ pid: pid_t) -> [pid_t] {
  let size = proc_listpids(UInt32(PROC_PPID_ONLY), UInt32(pid), nil, 0)
  if size <= 0 { return [] }
  var pids = [pid_t](repeating: 0, count: Int(size) / MemoryLayout<pid_t>.size + 16)
  let got = proc_listpids(UInt32(PROC_PPID_ONLY), UInt32(pid), &pids, Int32(pids.count * MemoryLayout<pid_t>.size))
  return pids.prefix(max(0, Int(got)) / MemoryLayout<pid_t>.size).filter { $0 > 0 }
}

func openFiles(_ pid: pid_t) -> [(path: String, size: Int64)] {
  let size = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
  if size <= 0 { return [] }
  var fds = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(size) / MemoryLayout<proc_fdinfo>.stride)
  let got = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, &fds, size)
  var out: [(path: String, size: Int64)] = []
  for fd in fds.prefix(max(0, Int(got)) / MemoryLayout<proc_fdinfo>.stride)
  where fd.proc_fdtype == UInt32(PROX_FDTYPE_VNODE) {
    var info = vnode_fdinfowithpath()
    let n = proc_pidfdinfo(pid, fd.proc_fd, PROC_PIDFDVNODEPATHINFO, &info, Int32(MemoryLayout<vnode_fdinfowithpath>.size))
    guard n == MemoryLayout<vnode_fdinfowithpath>.size,
          info.pvip.vip_vi.vi_stat.vst_mode & S_IFMT == S_IFREG else { continue }
    let path = withUnsafeBytes(of: &info.pvip.vip_path) { String(cString: $0.bindMemory(to: CChar.self).baseAddress!) }
    out.append((path, info.pvip.vip_vi.vi_stat.vst_size))
  }
  return out
}

// The largest of your files the backup has open, relative to the home folder.
func fileInProgress(_ backupPid: pid_t) -> String? {
  var pids = [backupPid], all: [pid_t] = []
  for _ in 0..<5 where !pids.isEmpty { all += pids; pids = pids.flatMap(childPids) }
  let state = home + "/Library/Application Support/slurp-to-s3/"
  var best: (path: String, size: Int64)?
  for f in all.flatMap(openFiles) {
    var rel: String
    if f.path.hasPrefix(state + "staging/") { rel = String(f.path.dropFirst((state + "staging/").count)) }
    else if f.path.hasPrefix(state) || f.path.hasPrefix(logDir + "/") || !f.path.hasPrefix(home + "/") { continue }
    else { rel = String(f.path.dropFirst(home.count + 1)) }
    if rel.hasSuffix(".aws-backup-config") { continue }
    if best == nil || f.size > best!.size { best = (rel, f.size) }
  }
  return best?.path
}

final class App: NSObject, NSApplicationDelegate {
  let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
  let menu = NSMenu()
  var shown = Data()
  var shownAt = Date.distantPast
  var runningPid: pid_t = 0      // the backup script, while one is running
  var cancelling: pid_t = 0      // set from "Cancel Backup" until that run exits

  func applicationDidFinishLaunching(_ note: Notification) {
    menu.autoenablesItems = false
    item.menu = menu
    let timer = Timer(timeInterval: 2, repeats: true) { [weak self] _ in self?.refresh() }
    RunLoop.main.add(timer, forMode: .common)   // keeps updating while the menu is open
    refresh()
  }

  func refresh() {
    let raw = (try? Data(contentsOf: URL(fileURLWithPath: statusPath))) ?? Data()
    // Redraw when the file changes, or every 30 s so "5 min ago" stays right
    // and a backup that died without saying so is noticed.
    if raw == shown && Date().timeIntervalSince(shownAt) < 30 { return }
    shown = raw
    shownAt = Date()
    let s = (try? JSONSerialization.jsonObject(with: raw)) as? [String: Any] ?? [:]
    draw(s)
  }

  func info(_ text: String) {
    // Leave room for the menu's own padding on both sides.
    let i = NSMenuItem(title: fit(text, maxMenuWidth() - 40), action: nil, keyEquivalent: "")
    i.isEnabled = false
    menu.addItem(i)
  }

  // A file row: just the name; hover shows the full path, click shows it in Finder.
  // The icon says its state: uploading now, or uploaded.
  func fileRow(uploading: Bool, _ rel: String) {
    let name = (rel as NSString).lastPathComponent
    let i = NSMenuItem(title: fit(name, maxMenuWidth() - 60), action: #selector(reveal(_:)), keyEquivalent: "")
    i.image = NSImage(systemSymbolName: uploading ? "arrow.triangle.2.circlepath" : "checkmark.circle",
                      accessibilityDescription: uploading ? "Uploading" : "Uploaded")
    // macOS 27+ hides menu item images unless asked to show them.
    if #available(macOS 27, *) { i.preferredImageVisibility = .visible }
    i.target = self
    i.representedObject = home + "/" + rel
    i.toolTip = "~/" + rel
    menu.addItem(i)
  }

  func action(_ text: String, _ sel: Selector, key: String = "") {
    let i = NSMenuItem(title: text, action: sel, keyEquivalent: key)
    i.target = self
    menu.addItem(i)
  }

  func draw(_ s: [String: Any]) {
    let phase = s["phase"] as? String ?? "none"
    let last = s["last"] as? [String: Any]
    let lastStatus = last?["status"] as? String ?? ""

    // A run that was killed (or the Mac restarted) can't mark itself idle.
    var running = phase != "idle" && phase != "none"
    var interrupted = false
    if running {
      let pid = pid_t(num(s["pid"]))
      if pid <= 0 || kill(pid, 0) != 0 { running = false; interrupted = true }
    }
    if lastStatus == "interrupted" { interrupted = true }
    runningPid = running ? pid_t(num(s["pid"])) : 0
    if cancelling != 0 && cancelling != runningPid { cancelling = 0 }
    let failed = !interrupted && lastStatus == "failed"
    let resuming = s["resuming"] as? Bool ?? false

    let done = num(s["bytes_done"]), total = num(s["bytes_total"])
    let estimated = s["total_estimated"] as? Bool ?? true

    // ---- the menu bar itself ----
    let symbol: String
    if running { symbol = "arrow.up.circle" }
    else if failed { symbol = "exclamationmark.triangle" }
    else if interrupted { symbol = "pause.circle" }
    else if phase == "none" { symbol = "questionmark.circle" }
    else { symbol = "checkmark.circle" }
    item.button?.image = NSImage(systemSymbolName: symbol, accessibilityDescription: "slurp-to-s3")
    item.button?.imagePosition = .imageLeading
    // Percentage only once the AWS CLI knows the real total.
    item.button?.title = (running && phase == "uploading" && total > 0 && !estimated)
      ? " \(Int(min(done / total, 1) * 100))%" : ""

    // ---- the menu: status line, progress, two files, then last/next backup ----
    menu.removeAllItems()
    // launchd starts a run every `interval` seconds; runs missed while asleep happen on wake.
    let interval = num(s["interval"])
    let mins = Int(((num(s["started"]) + interval - Date().timeIntervalSince1970) / 60).rounded(.up))
    let when = mins <= 0 ? "soon" : "in \(mins) minute\(mins == 1 ? "" : "s")"

    if running {
      if resuming { info("Slurp: resuming…") }
      else if phase == "listing" { info("Slurp: finding files…") }
      else if phase == "staging" { info("Slurp: preparing…") }
      else { info("Slurp: uploading…") }
      if phase == "uploading" && total > 0 {
        let speed = s["speed"] as? String ?? ""
        let caption = "\(size(done)) of \(estimated ? "~" : "")\(size(total))" + (speed.isEmpty ? "" : "  ·  \(speed)")
        menu.addItem(progressRow(min(done / total, 1), caption))
      }
    } else if phase == "none" { info("Slurp: no backup yet") }
    else if failed { info("Slurp: error") }
    else if interrupted { info("Slurp: interrupted") }
    else if interval > 0 { info("Slurp: next backup \(when)") }
    else { info("Slurp: idle") }

    // Two files: the one uploading now (if any) and the last one finished,
    // or the last two finished when nothing is uploading.
    let finished = s["files"] as? [String] ?? []
    if let c = running && phase == "uploading" ? fileInProgress(pid_t(num(s["pid"]))) : nil {
      fileRow(uploading: true, c)
      if let f = finished.first { fileRow(uploading: false, f) }
    } else {
      for f in finished.prefix(2) { fileRow(uploading: false, f) }
    }

    if !running {
      if let l = last { info("Last backup: \(ago(num(l["time"])))") }
      if (failed || interrupted) && interval > 0 { info("Next try \(when)") }
    }

    menu.addItem(.separator())
    if cancelling != 0 { info("Cancelling…") }
    else if running { action("Cancel Backup", #selector(cancelBackup)) }
    else { action("Back Up Now", #selector(backupNow), key: "b") }
    action("Show Log", #selector(showLog), key: "l")
    action("Quit", #selector(quit), key: "q")
  }

  // A menu row holding a caption and a thin progress bar.
  func progressRow(_ fraction: Double, _ caption: String) -> NSMenuItem {
    let width = min(280, maxMenuWidth())
    let view = NSView(frame: NSRect(x: 0, y: 0, width: width, height: 36))
    let label = NSTextField(labelWithString: caption)
    label.font = .menuFont(ofSize: 11)
    label.textColor = .secondaryLabelColor
    label.frame = NSRect(x: 14, y: 16, width: width - 28, height: 15)
    let bar = NSProgressIndicator(frame: NSRect(x: 14, y: 2, width: width - 28, height: 12))
    bar.isIndeterminate = false
    bar.minValue = 0
    bar.maxValue = 1
    bar.doubleValue = fraction
    view.addSubview(label)
    view.addSubview(bar)
    let row = NSMenuItem()
    row.view = view
    return row
  }

  // Start the scheduled job now, through launchd, so it runs exactly as the
  // hourly run does (via the launcher that has Full Disk Access).
  @objc func backupNow() {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/bin/launchctl")
    p.arguments = ["kickstart", backupAgent]
    try? p.run()
    shownAt = .distantPast   // redraw on the next tick
  }

  // Stop the running backup: SIGTERM to its whole process group (launcher,
  // script, aws), the same as a shutdown. The script records "interrupted",
  // and the next run picks up where this one left off.
  @objc func cancelBackup() {
    let pid = runningPid
    guard pid > 0 else { return }
    let group = getpgid(pid)
    if group > 1 && group != getpgrp() { kill(-group, SIGTERM) } else { kill(pid, SIGTERM) }
    cancelling = pid
    shownAt = .distantPast
    refresh()
  }

  @objc func showLog() {
    let f = DateFormatter()
    f.dateFormat = "yyyy-MM-dd"
    let today = "\(logDir)/backup-\(f.string(from: Date())).log"
    let target = FileManager.default.fileExists(atPath: today) ? today : logDir
    NSWorkspace.shared.open(URL(fileURLWithPath: target))
  }

  // Select the file in Finder; if it's gone since, open the nearest folder that still exists.
  @objc func reveal(_ sender: NSMenuItem) {
    guard var path = sender.representedObject as? String else { return }
    if FileManager.default.fileExists(atPath: path) {
      NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
      return
    }
    while path.count > home.count, !FileManager.default.fileExists(atPath: path) {
      path = (path as NSString).deletingLastPathComponent
    }
    NSWorkspace.shared.open(URL(fileURLWithPath: path))
  }

  @objc func quit() { NSApp.terminate(nil) }
}

let app = NSApplication.shared
let delegate = App()
app.delegate = delegate
app.setActivationPolicy(.accessory)   // menu bar only: no Dock icon, no window
app.run()
