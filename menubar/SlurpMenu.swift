// Menu bar item for slurp-to-s3. It only READS the small status file that
// scripts/backup.sh writes; it never touches the backup, AWS or your files.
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

func clock(_ epoch: Double) -> String {
  let f = DateFormatter()
  f.dateFormat = "EEE HH:mm"
  return f.string(from: Date(timeIntervalSince1970: epoch))
}

func num(_ v: Any?) -> Double { (v as? NSNumber)?.doubleValue ?? 0 }
func count(_ v: Any?) -> String { Int(num(v)).formatted() }

final class App: NSObject, NSApplicationDelegate {
  let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
  let menu = NSMenu()
  var shown = Data()
  var shownAt = Date.distantPast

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
    let i = NSMenuItem(title: text, action: nil, keyEquivalent: "")
    i.isEnabled = false
    menu.addItem(i)
  }

  func action(_ text: String, _ sel: Selector, key: String = "") {
    let i = NSMenuItem(title: text, action: sel, keyEquivalent: key)
    i.target = self
    menu.addItem(i)
  }

  func draw(_ s: [String: Any]) {
    var phase = s["phase"] as? String ?? "none"
    let recent = s["recent"] as? [[String: Any]] ?? []
    let last = recent.first
    let lastStatus = last?["status"] as? String ?? ""

    // A run that was killed (or the Mac restarted) can't mark itself idle.
    var interrupted = false
    if phase != "idle" && phase != "none" {
      let pid = pid_t(num(s["pid"]))
      if pid <= 0 || kill(pid, 0) != 0 { interrupted = true; phase = "idle" }
    }
    let running = phase != "idle" && phase != "none"

    let done = num(s["bytes_done"]), total = num(s["bytes_total"])
    let estimated = s["total_estimated"] as? Bool ?? true

    // ---- the menu bar itself ----
    let symbol: String
    if running { symbol = "arrow.up.circle" }
    else if phase == "none" { symbol = "questionmark.circle" }
    else if interrupted || lastStatus == "failed" { symbol = "exclamationmark.triangle" }
    else { symbol = "checkmark.circle" }
    item.button?.image = NSImage(systemSymbolName: symbol, accessibilityDescription: "slurp-to-s3")
    item.button?.imagePosition = .imageLeading
    // Percentage only once the AWS CLI knows the real total.
    item.button?.title = (phase == "uploading" && total > 0 && !estimated)
      ? " \(Int(min(done / total, 1) * 100))%" : ""

    // ---- the menu ----
    menu.removeAllItems()
    let mode = (s["mode"] as? String ?? "").isEmpty ? "" : " (\(s["mode"] as! String))"
    switch phase {
    case "listing": info("Backing up\(mode): finding files…")
    case "staging": info("Backing up\(mode): preparing \(count(s["files_total"])) files…")
    case "uploading":
      info("Backing up\(mode): uploading")
      let speed = s["speed"] as? String ?? ""
      let of = total > 0 ? " of \(estimated ? "~" : "")\(size(total))" : ""
      if total > 0 {
        menu.addItem(progressRow(min(done / total, 1), "\(size(done))\(of)\(speed.isEmpty ? "" : "  ·  \(speed)")"))
      }
      let left = s["files_left_estimated"] as? Bool ?? true ? "~" : ""
      info("\(count(s["files_uploaded"])) files uploaded  ·  \(left)\(count(s["files_left"])) to go")
      if num(s["files_total"]) > 0 { info("\(count(s["files_total"])) files in this backup") }
    case "idle":
      if interrupted { info("Last backup was interrupted") }
      else if lastStatus == "failed" { info("Last backup failed") }
      else if lastStatus == "partial" { info("Backed up, with some files skipped") }
      else { info("Up to date") }
    default: info("No status yet: it appears with the next backup run")
    }

    if !running, let l = last {
      info("Last backup \(ago(num(l["time"]))): \(l["mode"] as? String ?? ""), \(count(l["files"])) files uploaded")
    }

    if let full = s["last_full"] as? [String: Any] {
      menu.addItem(.separator())
      info("\(count(full["files"])) files checked in last full sync (\(clock(num(full["time"]))))")
      if num(full["cloud_only"]) > 0 { info("\(count(full["cloud_only"])) cloud-only files not backed up") }
    }

    if !recent.isEmpty {
      menu.addItem(.separator())
      info("Recent activity")
      for r in recent.prefix(6) {
        let mark = (r["status"] as? String ?? "") == "ok" ? "✓" : "⚠︎"
        info("  \(mark)  \(clock(num(r["time"])))   \(r["mode"] as? String ?? "")   "
           + "\(count(r["files"])) files   \(r["duration"] as? String ?? "")")
      }
    }

    menu.addItem(.separator())
    action("Show Log", #selector(showLog), key: "l")
    action("Quit", #selector(quit), key: "q")
  }

  // A menu row holding a caption and a thin progress bar.
  func progressRow(_ fraction: Double, _ caption: String) -> NSMenuItem {
    let view = NSView(frame: NSRect(x: 0, y: 0, width: 280, height: 36))
    let label = NSTextField(labelWithString: caption)
    label.font = .menuFont(ofSize: 11)
    label.textColor = .secondaryLabelColor
    label.frame = NSRect(x: 14, y: 16, width: 252, height: 15)
    let bar = NSProgressIndicator(frame: NSRect(x: 14, y: 2, width: 252, height: 12))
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

  @objc func showLog() {
    let f = DateFormatter()
    f.dateFormat = "yyyy-MM-dd"
    let today = "\(logDir)/backup-\(f.string(from: Date())).log"
    let target = FileManager.default.fileExists(atPath: today) ? today : logDir
    NSWorkspace.shared.open(URL(fileURLWithPath: target))
  }

  @objc func quit() { NSApp.terminate(nil) }
}

let app = NSApplication.shared
let delegate = App()
app.delegate = delegate
app.setActivationPolicy(.accessory)   // menu bar only: no Dock icon, no window
app.run()
