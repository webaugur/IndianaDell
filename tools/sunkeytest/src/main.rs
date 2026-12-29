//! sunkeytest: fast-and-dirty key logger for Sun Type 5/6/7 USB keyboards.
use evdev::{Device, EventType, InputEvent, KeyCode, LedCode, LedEvent};
use std::collections::{BTreeMap, BTreeSet, HashMap};
use std::fs::{self, File, OpenOptions};
use std::io::{Read, Write};
use std::os::fd::{AsRawFd, RawFd};
use std::os::unix::fs::OpenOptionsExt;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::{SystemTime, UNIX_EPOCH};

static STOP: AtomicBool = AtomicBool::new(false);
extern "C" fn on_signal(_: libc::c_int) {
    STOP.store(true, Ordering::SeqCst);
}

const EV_SYN: u16 = 0;
const EV_KEY: u16 = 1;
const EV_MSC: u16 = 4;
const EV_LED: u16 = 0x11;
const MSC_SCAN: u16 = 4;
const SYN_DROPPED: u16 = 3;
const CHATTER_MS: f64 = 15.0;

fn mono_ms() -> f64 {
    let mut ts = libc::timespec { tv_sec: 0, tv_nsec: 0 };
    unsafe { libc::clock_gettime(libc::CLOCK_MONOTONIC, &mut ts) };
    ts.tv_sec as f64 * 1000.0 + ts.tv_nsec as f64 / 1e6
}

fn key_name(code: u16) -> String {
    format!("{:?}", KeyCode(code))
}

fn rd(p: impl AsRef<Path>) -> String {
    fs::read_to_string(p).map(|s| s.trim().to_string()).unwrap_or_default()
}

// ---------------------------------------------------------------- logging
struct SudoUser {
    home: PathBuf,
    uid: libc::uid_t,
    gid: libc::gid_t,
}

// Ubuntu's sudo resets HOME to /root; use the invoking user's passwd entry.
fn lookup_sudo_user(user: Option<&str>, uid: Option<&str>, gid: Option<&str>) -> Option<SudoUser> {
    use std::ffi::{CStr, CString};
    use std::os::unix::ffi::OsStrExt;

    let uid: Option<libc::uid_t> = uid.and_then(|v| v.parse().ok());
    let gid: Option<libc::gid_t> = gid.and_then(|v| v.parse().ok());
    let name = user.filter(|v| !v.is_empty()).and_then(|v| CString::new(v).ok());
    unsafe {
        let mut pw: *mut libc::passwd = std::ptr::null_mut();
        if let Some(name) = &name {
            pw = libc::getpwnam(name.as_ptr());
        }
        if pw.is_null() {
            if let Some(id) = uid {
                pw = libc::getpwuid(id);
            }
        }
        if pw.is_null() || (*pw).pw_dir.is_null() {
            return None;
        }
        let home = CStr::from_ptr((*pw).pw_dir).to_bytes();
        if home.is_empty() {
            return None;
        }
        Some(SudoUser {
            home: PathBuf::from(std::ffi::OsStr::from_bytes(home)),
            uid: uid.unwrap_or((*pw).pw_uid),
            gid: gid.unwrap_or((*pw).pw_gid),
        })
    }
}

fn resolve_log_dir(home: Option<String>, sudo: Option<&SudoUser>) -> PathBuf {
    let base = match sudo {
        Some(s) => s.home.clone(),
        None => PathBuf::from(home.unwrap_or_else(|| ".".into())),
    };
    base.join("Documents/sunkeytest-logs")
}

fn chown_fd(file: &File, s: &SudoUser) -> std::io::Result<()> {
    if unsafe { libc::fchown(file.as_raw_fd(), s.uid, s.gid) } != 0 {
        return Err(std::io::Error::last_os_error());
    }
    Ok(())
}

struct Log {
    file: Option<File>,
    pub path: Option<PathBuf>,
}
impl Log {
    fn new() -> Self {
        Log { file: None, path: None }
    }
    fn open(&mut self, vid: u16, pid: u16) -> std::io::Result<PathBuf> {
        let sudo = lookup_sudo_user(
            std::env::var("SUDO_USER").ok().as_deref(),
            std::env::var("SUDO_UID").ok().as_deref(),
            std::env::var("SUDO_GID").ok().as_deref(),
        );
        let dir = std::path::absolute(resolve_log_dir(std::env::var("HOME").ok(), sudo.as_ref()))?;
        let owner = sudo.as_ref().filter(|_| unsafe { libc::geteuid() } == 0);
        let missing: Vec<PathBuf> = dir.ancestors()
            .take_while(|p| fs::symlink_metadata(p).is_err())
            .map(Path::to_path_buf)
            .collect();
        fs::create_dir_all(&dir)?;
        let warn = |p: &Path, e: std::io::Error| {
            eprintln!("warning: cannot change owner of {}: {}", p.display(), e);
        };
        if let Some(s) = owner {
            for d in missing.iter().rev() {
                let result = OpenOptions::new()
                    .read(true)
                    .custom_flags(libc::O_DIRECTORY | libc::O_NOFOLLOW)
                    .open(d)
                    .and_then(|f| chown_fd(&f, s));
                if let Err(e) = result {
                    warn(d, e);
                }
            }
        }
        let secs = SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_secs() as libc::time_t;
        let mut tm: libc::tm = unsafe { std::mem::zeroed() };
        unsafe { libc::localtime_r(&secs, &mut tm) };
        let stamp = format!(
            "{:04}{:02}{:02}-{:02}{:02}{:02}",
            tm.tm_year + 1900, tm.tm_mon + 1, tm.tm_mday, tm.tm_hour, tm.tm_min, tm.tm_sec
        );
        let path = dir.join(format!("sunkeytest-{:04x}:{:04x}-{}.log", vid, pid, stamp));
        let file = if owner.is_some() {
            OpenOptions::new().write(true).create(true).truncate(true)
                .custom_flags(libc::O_NOFOLLOW).open(&path)?
        } else {
            File::create(&path)?
        };
        if let Some(s) = owner {
            if let Err(e) = chown_fd(&file, s) {
                warn(&path, e);
            }
        }
        self.file = Some(file);
        self.path = Some(path.clone());
        Ok(path)
    }
    fn line(&mut self, s: &str) {
        println!("{}", s);
        if let Some(f) = self.file.as_mut() {
            let _ = writeln!(f, "{}", s);
            let _ = f.flush();
        }
    }
}

// ---------------------------------------------------------------- discovery
#[derive(Clone, Debug)]
struct Node {
    path: String,      // /dev/input/eventN or /dev/hidrawN
    kind: &'static str, // "evdev" | "hidraw"
    name: String,
    vid: u16,
    pid: u16,
    bus: u16,
    phys: String,
    uniq: String,
    usbdev: String,    // sysfs path of the USB device (groups interfaces)
    iface: String,     // USB interface number, or "-"
    hiddev: String,    // sysfs path of the HID device (report_descriptor lives here)
}

fn walk_usb(start: &Path) -> (String, String, String) {
    let mut p = start.to_path_buf();
    let mut iface = "-".to_string();
    let mut hiddev = String::new();
    loop {
        if hiddev.is_empty() && p.join("report_descriptor").exists() {
            hiddev = p.display().to_string();
        }
        if iface == "-" && p.join("bInterfaceNumber").exists() {
            iface = rd(p.join("bInterfaceNumber"));
        }
        if p.join("idVendor").exists() && p.join("bDeviceClass").exists() {
            return (p.display().to_string(), iface, hiddev);
        }
        match p.parent() {
            Some(par) if par != p => p = par.to_path_buf(),
            _ => return (start.display().to_string(), iface, hiddev),
        }
    }
}

fn enumerate() -> Vec<Node> {
    let mut out = Vec::new();
    if let Ok(dir) = fs::read_dir("/sys/class/input") {
        let mut names: Vec<String> = dir
            .filter_map(|e| e.ok().map(|e| e.file_name().to_string_lossy().to_string()))
            .filter(|n| n.starts_with("event"))
            .collect();
        names.sort_by_key(|n| n[5..].parse::<u32>().unwrap_or(0));
        for n in names {
            let d = PathBuf::from("/sys/class/input").join(&n).join("device");
            let real = fs::canonicalize(&d).unwrap_or(d);
            let (usbdev, iface, hiddev) = walk_usb(&real);
            let id = real.join("id");
            let hex = |f: &str| u16::from_str_radix(&rd(id.join(f)), 16).unwrap_or(0);
            out.push(Node {
                path: format!("/dev/input/{}", n),
                kind: "evdev",
                name: rd(real.join("name")),
                vid: hex("vendor"),
                pid: hex("product"),
                bus: hex("bustype"),
                phys: rd(real.join("phys")),
                uniq: rd(real.join("uniq")),
                usbdev,
                iface,
                hiddev,
            });
        }
    }
    if let Ok(dir) = fs::read_dir("/sys/class/hidraw") {
        let mut names: Vec<String> = dir
            .filter_map(|e| e.ok().map(|e| e.file_name().to_string_lossy().to_string()))
            .collect();
        names.sort_by_key(|n| n[6..].parse::<u32>().unwrap_or(0));
        for n in names {
            let d = PathBuf::from("/sys/class/hidraw").join(&n).join("device");
            let real = fs::canonicalize(&d).unwrap_or(d);
            let (usbdev, iface, hiddev) = walk_usb(&real);
            let ue: HashMap<String, String> = rd(real.join("uevent"))
                .lines()
                .filter_map(|l| l.split_once('=').map(|(a, b)| (a.to_string(), b.to_string())))
                .collect();
            let ids: Vec<u32> = ue
                .get("HID_ID")
                .map(|s| s.split(':').map(|x| u32::from_str_radix(x, 16).unwrap_or(0)).collect())
                .unwrap_or_default();
            out.push(Node {
                path: format!("/dev/{}", n),
                kind: "hidraw",
                name: ue.get("HID_NAME").cloned().unwrap_or_default(),
                bus: ids.first().copied().unwrap_or(0) as u16,
                vid: ids.get(1).copied().unwrap_or(0) as u16,
                pid: ids.get(2).copied().unwrap_or(0) as u16,
                phys: ue.get("HID_PHYS").cloned().unwrap_or_default(),
                uniq: ue.get("HID_UNIQ").cloned().unwrap_or_default(),
                usbdev,
                iface,
                hiddev,
            });
        }
    }
    out
}

fn list(nodes: &[Node], vid: u16, log: &mut Log) {
    log.line("NODE                  KIND    BUS  VID:PID    IFACE  USB DEVICE  NAME | phys | uniq");
    let mut groups: BTreeMap<String, Vec<&Node>> = BTreeMap::new();
    for n in nodes {
        groups.entry(n.usbdev.clone()).or_default().push(n);
    }
    // Sun devices first, then the rest.
    let mut keys: Vec<&String> = groups.keys().collect();
    keys.sort_by_key(|k| (!groups[*k].iter().any(|n| n.vid == vid), (*k).clone()));
    for k in keys {
        let g = &groups[k];
        let sun = g.iter().any(|n| n.vid == vid);
        let tag = if sun { " <== SUN" } else { "" };
        log.line(&format!("--- usb device {}{}", k, tag));
        for n in g {
            let mark = if n.vid == vid { "*" } else { " " };
            log.line(&format!(
                "{}{:<21} {:<7} {:04x} {:04x}:{:04x}  {:<5}  {:<10}  {} | {} | {}",
                mark,
                n.path,
                n.kind,
                n.bus,
                n.vid,
                n.pid,
                n.iface,
                Path::new(k).file_name().map(|s| s.to_string_lossy().to_string()).unwrap_or_default(),
                n.name,
                n.phys,
                n.uniq
            ));
        }
        let ifaces: BTreeSet<&str> = g.iter().map(|n| n.iface.as_str()).collect();
        if sun {
            log.line(&format!("  USB interfaces seen: {}", ifaces.into_iter().collect::<Vec<_>>().join(", ")));
        }
    }
}

fn hexdump(b: &[u8]) -> String {
    b.iter().map(|x| format!("{:02x}", x)).collect::<Vec<_>>().join(" ")
}

// ---------------------------------------------------------------- analysis (pure, unit tested)
#[derive(Default, Debug)]
struct KeyStat {
    name: String,
    press: u32,
    release: u32,
    repeat: u32,
    held: bool,
    last_event_ms: Option<f64>,
    last_press_ms: Option<f64>,
    chatter: u32,
    scans: BTreeSet<u32>,
    nodes: BTreeSet<String>,
}

#[derive(Default, Debug)]
struct Analyzer {
    keys: BTreeMap<u16, KeyStat>,
    held_now: BTreeSet<u16>,
    max_held: usize,
    max_held_set: Vec<u16>,
    rollover_reports: u32,
    hid_reports: u32,
    dropped: u32,
}

#[derive(Debug, PartialEq)]
struct KeyLine {
    dt: Option<f64>,
    held: usize,
}

impl Analyzer {
    /// Feed one EV_KEY event. value: 0 up, 1 down, 2 repeat.
    fn key(&mut self, node: &str, t: f64, code: u16, value: i32, scan: Option<u32>) -> KeyLine {
        let st = self.keys.entry(code).or_default();
        if st.name.is_empty() {
            st.name = key_name(code);
        }
        let dt = st.last_event_ms.map(|p| t - p);
        st.last_event_ms = Some(t);
        st.nodes.insert(node.to_string());
        if let Some(s) = scan {
            st.scans.insert(s);
        }
        match value {
            1 => {
                st.press += 1;
                if let Some(lp) = st.last_press_ms {
                    if t - lp < CHATTER_MS {
                        st.chatter += 1;
                    }
                }
                st.last_press_ms = Some(t);
                st.held = true;
                self.held_now.insert(code);
            }
            0 => {
                st.release += 1;
                st.held = false;
                self.held_now.remove(&code);
            }
            2 => st.repeat += 1,
            _ => {}
        }
        if self.held_now.len() > self.max_held {
            self.max_held = self.held_now.len();
            self.max_held_set = self.held_now.iter().copied().collect();
        }
        KeyLine { dt, held: self.held_now.len() }
    }

    /// Feed a raw HID report. Boot-keyboard layout: [mods, reserved, k1..k6];
    /// a leading report ID shifts it by one. Rollover error = 0x01 in the key array.
    fn hid(&mut self, rep: &[u8], has_report_id: bool) -> bool {
        self.hid_reports += 1;
        let off = if has_report_id { 1 } else { 0 };
        if rep.len() < off + 3 {
            return false;
        }
        let keys = &rep[off + 2..];
        let roll = keys.iter().any(|&b| b == 0x01);
        if roll {
            self.rollover_reports += 1;
        }
        roll
    }

    fn summary(&self) -> String {
        let mut s = String::new();
        s.push_str("===== SUMMARY =====\n");
        s.push_str(&format!("hidraw reports: {}   rollover-error reports: {}   SYN_DROPPED: {}\n", self.hid_reports, self.rollover_reports, self.dropped));
        s.push_str(&format!(
            "max simultaneous keys held: {} ({})\n",
            self.max_held,
            self.max_held_set.iter().map(|c| key_name(*c)).collect::<Vec<_>>().join(" ")
        ));
        s.push_str("-- keys seen (code name: press/release/repeat, MSC_SCAN values, nodes) --\n");
        for (c, k) in &self.keys {
            s.push_str(&format!(
                "  {:>3} {:<20} {}/{}/{}  scan={}  {}\n",
                c,
                k.name,
                k.press,
                k.release,
                k.repeat,
                k.scans.iter().map(|s| format!("0x{:x}", s)).collect::<Vec<_>>().join(","),
                k.nodes.iter().cloned().collect::<Vec<_>>().join(",")
            ));
        }
        let stuck: Vec<String> = self.keys.iter().filter(|(_, k)| k.held || k.press > k.release).map(|(c, k)| format!("{} {} (press {} release {})", c, k.name, k.press, k.release)).collect();
        s.push_str(&format!("-- pressed but never released (stuck): {} --\n", stuck.len()));
        for x in &stuck {
            s.push_str(&format!("  {}\n", x));
        }
        let chat: Vec<String> = self.keys.iter().filter(|(_, k)| k.chatter > 0).map(|(c, k)| format!("{} {} ({} re-presses < {} ms)", c, k.name, k.chatter, CHATTER_MS)).collect();
        s.push_str(&format!("-- chatter (repeat presses under {} ms): {} --\n", CHATTER_MS, chat.len()));
        for x in &chat {
            s.push_str(&format!("  {}\n", x));
        }
        let mism: Vec<String> = self.keys.iter().filter(|(_, k)| k.press != k.release && !k.held).map(|(c, k)| format!("{} {} (press {} release {})", c, k.name, k.press, k.release)).collect();
        if !mism.is_empty() {
            s.push_str("-- press/release count mismatch --\n");
            for x in &mism {
                s.push_str(&format!("  {}\n", x));
            }
        }
        s
    }
}

/// Does the HID report descriptor declare report IDs (global item 0x85)?
fn descriptor_has_report_id(d: &[u8]) -> bool {
    let mut i = 0;
    while i < d.len() {
        let p = d[i];
        if p == 0xfe {
            // long item: [0xfe, size, tag, data...]
            let sz = *d.get(i + 1).unwrap_or(&0) as usize;
            i += 3 + sz;
            continue;
        }
        if p & 0xfc == 0x84 {
            return true;
        }
        let sz = match p & 3 { 3 => 4, x => x as usize };
        i += 1 + sz;
    }
    false
}

// ---------------------------------------------------------------- LED test
fn led_test(devs: &mut [(String, Device)], log: &mut Log) {
    let leds = [
        (LedCode::LED_NUML, "NUMLOCK"),
        (LedCode::LED_CAPSL, "CAPSLOCK"),
        (LedCode::LED_SCROLLL, "SCROLLLOCK"),
        (LedCode::LED_COMPOSE, "COMPOSE"),
        (LedCode::LED_KANA, "KANA"),
    ];
    for (path, d) in devs.iter_mut() {
        let supported = d.supported_leds().map(|s| s.iter().collect::<Vec<_>>());
        let orig = d.get_led_state().ok();
        log.line(&format!("LEDS {} supported: {}", path, supported.as_ref().map(|s| s.iter().map(|l| format!("{:?}", l)).collect::<Vec<_>>().join(",")).unwrap_or_else(|| "none".into())));
        for (code, name) in leds {
            let sup = supported.as_ref().map(|s| s.contains(&code)).unwrap_or(false);
            let r1 = d.send_events(&[*LedEvent::new(code, 1)]);
            std::thread::sleep(std::time::Duration::from_millis(600));
            let on = d.get_led_state().map(|s| s.contains(code)).ok();
            let _ = d.send_events(&[*LedEvent::new(code, 0)]);
            std::thread::sleep(std::time::Duration::from_millis(300));
            let off = d.get_led_state().map(|s| s.contains(code)).ok();
            log.line(&format!(
                "LEDS {} {:<10} listed={} write={} readback_on={:?} readback_off={:?}",
                path, name, sup, r1.map(|_| "ok".to_string()).unwrap_or_else(|e| format!("ERR {}", e)), on, off
            ));
        }
        if let Some(o) = orig {
            for (code, _) in leds {
                let _ = d.send_events(&[*LedEvent::new(code, if o.contains(code) { 1 } else { 0 })]);
            }
            log.line(&format!("LEDS {} restored original state: {}", path, o.iter().map(|l| format!("{:?}", l)).collect::<Vec<_>>().join(",")));
        }
    }
}

// ---------------------------------------------------------------- main
fn usage() {
    println!(
        "sunkeytest - log keycodes and raw HID reports from a Sun USB keyboard\n\n\
Usage: sunkeytest [--list] [--device PATH] [--vid VID] [--grab] [--leds]\n\
  --list          list input and hidraw nodes grouped by USB device\n\
  --device PATH   use this evdev or hidraw node (all nodes of its USB device are watched)\n\
  --vid VID       USB vendor to auto-pick (hex, default 0430 = Sun)\n\
  --grab          EVIOCGRAB the evdev nodes so test keys do not reach the desktop\n\
  --leds          cycle Num/Caps/Scroll/Compose/Kana LEDs once, then restore\n\
Stop with Ctrl-C to print the summary."
    );
}

fn main() {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let mut do_list = false;
    let mut device: Option<String> = None;
    let mut vid: u16 = 0x0430;
    let mut grab = false;
    let mut leds = false;
    let mut i = 0;
    while i < args.len() {
        match args[i].as_str() {
            "--list" => do_list = true,
            "--grab" => grab = true,
            "--leds" => leds = true,
            "--device" => {
                i += 1;
                device = args.get(i).cloned();
                if device.is_none() {
                    eprintln!("--device needs a path");
                    std::process::exit(2);
                }
            }
            "--vid" => {
                i += 1;
                vid = args.get(i).and_then(|v| u16::from_str_radix(v.trim_start_matches("0x"), 16).ok()).unwrap_or_else(|| {
                    eprintln!("--vid needs a hex vendor id");
                    std::process::exit(2);
                });
            }
            "-h" | "--help" => {
                usage();
                return;
            }
            other => {
                eprintln!("unknown argument: {}", other);
                usage();
                std::process::exit(2);
            }
        }
        i += 1;
    }

    let nodes = enumerate();
    let mut log = Log::new();

    if do_list {
        list(&nodes, vid, &mut log);
        return;
    }

    // Choose the USB device.
    let chosen: Option<String> = if let Some(dev) = &device {
        let dev = dev.trim_end_matches('/').to_string();
        let base = Path::new(&dev).file_name().map(|s| s.to_string_lossy().to_string()).unwrap_or_default();
        nodes.iter().find(|n| n.path == dev || Path::new(&n.path).file_name().map(|s| s.to_string_lossy() == base).unwrap_or(false)).map(|n| n.usbdev.clone())
    } else {
        nodes.iter().find(|n| n.vid == vid && n.bus == 3).or_else(|| nodes.iter().find(|n| n.vid == vid)).map(|n| n.usbdev.clone())
    };
    let chosen = match chosen {
        Some(c) => c,
        None => {
            eprintln!("No matching keyboard found (vid {:04x}). Run --list to see devices.", vid);
            std::process::exit(1);
        }
    };
    let sel: Vec<Node> = nodes.iter().filter(|n| n.usbdev == chosen).cloned().collect();
    let kvid = sel.first().map(|n| n.vid).unwrap_or(vid);
    let kpid = sel.first().map(|n| n.pid).unwrap_or(0);

    match log.open(kvid, kpid) {
        Ok(p) => println!("Logging to {}", p.display()),
        Err(e) => eprintln!("warning: cannot create log file: {} (continuing with stdout only)", e),
    }

    // header
    log.line(&format!("===== sunkeytest start {} =====", chrono_local()));
    log.line(&format!("kernel: {}", rd("/proc/sys/kernel/osrelease")));
    log.line(&format!("cmdline: {}", std::env::args().collect::<Vec<_>>().join(" ")));
    log.line(&format!("uid: {}", unsafe { libc::geteuid() }));
    log.line(&format!("usb device: {}", chosen));
    for n in &sel {
        log.line(&format!(
            "  {} {} name=\"{}\" {:04x}:{:04x} bus {:04x} iface {} phys={} uniq={}",
            n.kind, n.path, n.name, n.vid, n.pid, n.bus, n.iface, n.phys, n.uniq
        ));
    }
    let mut hid_ids: BTreeMap<String, bool> = BTreeMap::new();
    let hids: BTreeSet<String> = sel.iter().map(|n| n.hiddev.clone()).filter(|s| !s.is_empty()).collect();
    for h in &hids {
        match fs::read(Path::new(h).join("report_descriptor")) {
            Ok(d) => {
                let has = descriptor_has_report_id(&d);
                hid_ids.insert(h.clone(), has);
                log.line(&format!("report descriptor {} ({} bytes, report IDs: {}):", h, d.len(), has));
                for chunk in d.chunks(16) {
                    log.line(&format!("  {}", hexdump(chunk)));
                }
            }
            Err(e) => log.line(&format!("report descriptor {}: unreadable ({})", h, e)),
        }
    }
    let ifaces: BTreeSet<String> = sel.iter().map(|n| n.iface.clone()).collect();
    log.line(&format!("USB interfaces with input/hidraw nodes: {}", ifaces.into_iter().collect::<Vec<_>>().join(", ")));
    if let Ok(out) = std::process::Command::new("lsusb").arg("-v").arg("-d").arg(format!("{:04x}:", kvid)).output() {
        log.line(&format!("----- lsusb -v -d {:04x}: -----", kvid));
        for l in String::from_utf8_lossy(&out.stdout).lines() {
            log.line(l);
        }
        let err = String::from_utf8_lossy(&out.stderr);
        if !err.trim().is_empty() {
            log.line(&format!("lsusb stderr: {}", err.trim()));
        }
    } else {
        log.line("lsusb not available");
    }

    log.line("");
    log.line("===== TEST PLAN =====");
    log.line(" 1. Press every key once, left to right, row by row (Esc row, number row, Q row, ... bottom row, then keypad).");
    log.line(" 2. Hold 6 or more keys together (e.g. A S D F G H) to test rollover/ghosting.");
    log.line(" 3. Test the Sun extra keys: Stop Again Props Undo Front Copy Open Paste Find Cut, Help, and mute/volume/power.");
    log.line(" 4. Watch the LEDs if --leds was given. Press Ctrl-C to stop and get the summary.");
    log.line("");

    // open devices
    let mut evdevs: Vec<(String, Device)> = Vec::new();
    let mut hidraws: Vec<(String, File, bool)> = Vec::new();
    for n in sel.iter().filter(|n| n.kind == "evdev") {
        let flags = if leds { libc::O_RDWR } else { libc::O_RDONLY };
        match OpenOptions::new().read(true).write(leds).custom_flags(flags | libc::O_NONBLOCK).open(&n.path) {
            Ok(f) => match Device::from_fd(f.into()) {
                Ok(d) => evdevs.push((n.path.clone(), d)),
                Err(e) => log.line(&format!("cannot use {}: {}", n.path, e)),
            },
            Err(e) => log.line(&format!("cannot open {}: {}{}", n.path, e, if e.kind() == std::io::ErrorKind::PermissionDenied { " (need root: run with sudo)" } else { "" })),
        }
    }
    for n in sel.iter().filter(|n| n.kind == "hidraw") {
        match OpenOptions::new().read(true).custom_flags(libc::O_NONBLOCK).open(&n.path) {
            Ok(f) => {
                let has = hid_ids.get(&n.hiddev).copied().unwrap_or(false);
                hidraws.push((n.path.clone(), f, has));
            }
            Err(e) => log.line(&format!("cannot open {}: {}{}", n.path, e, if e.kind() == std::io::ErrorKind::PermissionDenied { " (need root: run with sudo)" } else { "" })),
        }
    }
    if evdevs.is_empty() && hidraws.is_empty() {
        log.line("No device node could be opened; nothing to watch.");
        if let Some(p) = &log.path {
            println!("Log saved: {}", p.display());
        }
        std::process::exit(1);
    }

    unsafe {
        libc::signal(libc::SIGINT, on_signal as *const () as usize);
        libc::signal(libc::SIGTERM, on_signal as *const () as usize);
        libc::signal(libc::SIGHUP, on_signal as *const () as usize);
    }

    if grab {
        for (p, d) in evdevs.iter_mut() {
            match d.grab() {
                Ok(()) => log.line(&format!("grabbed {} (keys will not reach the desktop)", p)),
                Err(e) => log.line(&format!("grab {} failed: {}", p, e)),
            }
        }
    } else {
        log.line("WARNING: not grabbing. Every key you press also reaches the desktop (use --grab to prevent that).");
    }

    if leds {
        led_test(&mut evdevs, &mut log);
    }

    log.line("Watching. Press keys; Ctrl-C to stop.");
    log.line("TIME(ms)        DT(ms)     NODE                  SCAN        CODE NAME                 VALUE   HELD");

    let mut an = Analyzer::default();
    let mut pending_scan: HashMap<String, u32> = HashMap::new();
    let mut buf = [0u8; 4096];
    while !STOP.load(Ordering::SeqCst) {
        let mut pfds: Vec<libc::pollfd> = Vec::new();
        for (_, d) in &evdevs {
            pfds.push(libc::pollfd { fd: d.as_raw_fd(), events: libc::POLLIN, revents: 0 });
        }
        for (_, f, _) in &hidraws {
            pfds.push(libc::pollfd { fd: f.as_raw_fd(), events: libc::POLLIN, revents: 0 });
        }
        let r = unsafe { libc::poll(pfds.as_mut_ptr(), pfds.len() as libc::nfds_t, 250) };
        if r < 0 {
            continue; // EINTR from the signal
        }
        let nev = evdevs.len();
        for idx in 0..nev {
            if pfds[idx].revents & (libc::POLLIN | libc::POLLERR | libc::POLLHUP) == 0 {
                continue;
            }
            let (path, d) = &mut evdevs[idx];
            let evs: Vec<InputEvent> = match d.fetch_events() {
                Ok(it) => it.collect(),
                Err(e) if e.kind() == std::io::ErrorKind::WouldBlock => continue,
                Err(e) => {
                    log.line(&format!("{} read error: {} (device unplugged?)", path, e));
                    STOP.store(true, Ordering::SeqCst);
                    continue;
                }
            };
            for ev in evs {
                let t = mono_ms();
                let et = ev.event_type().0;
                let code = ev.code();
                let val = ev.value();
                if et == EV_MSC && code == MSC_SCAN {
                    pending_scan.insert(path.clone(), val as u32);
                } else if et == EV_KEY {
                    let scan = pending_scan.remove(path);
                    let kl = an.key(path, t, code, val, scan);
                    let vs = match val { 0 => "up", 1 => "down", 2 => "repeat", _ => "?" };
                    log.line(&format!(
                        "{:>14.3}  {:>9}  {:<21} {:<11} {:>4} {:<20} {:<6}  {}",
                        t,
                        kl.dt.map(|d| format!("{:.3}", d)).unwrap_or_else(|| "-".into()),
                        path,
                        scan.map(|s| format!("0x{:08x}", s)).unwrap_or_else(|| "-".into()),
                        code,
                        key_name(code),
                        vs,
                        kl.held
                    ));
                } else if et == EV_SYN && code == SYN_DROPPED {
                    an.dropped += 1;
                    log.line(&format!("{:>14.3}  {:<21} SYN_DROPPED (kernel dropped events)", t, path));
                } else if et == EV_LED {
                    log.line(&format!("{:>14.3}  {:<21} EV_LED code {} value {}", t, path, code, val));
                } else if et != EV_SYN && et != EV_MSC {
                    log.line(&format!("{:>14.3}  {:<21} type {} code {} value {}", t, path, et, code, val));
                }
            }
            let _ = EventType::KEY;
        }
        for j in 0..hidraws.len() {
            if pfds[nev + j].revents & (libc::POLLIN | libc::POLLERR | libc::POLLHUP) == 0 {
                continue;
            }
            loop {
                let (path, f, has) = &mut hidraws[j];
                match f.read(&mut buf) {
                    Ok(0) => break,
                    Ok(n) => {
                        let t = mono_ms();
                        let rep = &buf[..n];
                        let roll = an.hid(rep, *has);
                        log.line(&format!("{:>14.3}  {:<21} HID[{}] {}{}", t, path, n, hexdump(rep), if roll { "  <== ROLLOVER ERROR (0x01)" } else { "" }));
                    }
                    Err(e) if e.kind() == std::io::ErrorKind::WouldBlock => break,
                    Err(e) => {
                        log.line(&format!("{} hidraw read error: {}", path, e));
                        break;
                    }
                }
            }
        }
        let _ = RawFd::default;
    }

    // release grabs
    for (p, d) in evdevs.iter_mut() {
        if d.is_grabbed() {
            let _ = d.ungrab();
            log.line(&format!("ungrabbed {}", p));
        }
    }
    log.line("");
    for l in an.summary().lines() {
        log.line(l);
    }
    if let Some(p) = &log.path {
        println!("Log saved: {}", p.display());
    }
}

fn chrono_local() -> String {
    let secs = SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_secs() as libc::time_t;
    let mut tm: libc::tm = unsafe { std::mem::zeroed() };
    unsafe { libc::localtime_r(&secs, &mut tm) };
    format!("{:04}-{:02}-{:02} {:02}:{:02}:{:02}", tm.tm_year + 1900, tm.tm_mon + 1, tm.tm_mday, tm.tm_hour, tm.tm_min, tm.tm_sec)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn log_path_resolution() {
        let root = lookup_sudo_user(Some("root"), Some("0"), Some("0")).unwrap();
        assert_eq!(
            resolve_log_dir(Some("/fallback".into()), Some(&root)),
            root.home.join("Documents/sunkeytest-logs")
        );
        let by_uid = lookup_sudo_user(None, Some("0"), None).unwrap();
        assert_eq!(by_uid.home, root.home);
        assert_eq!((by_uid.uid, by_uid.gid), (root.uid, root.gid));

        let current = unsafe { libc::getuid() };
        let current_user = lookup_sudo_user(None, Some(&current.to_string()), Some("42")).unwrap();
        assert_eq!((current_user.uid, current_user.gid), (current, 42));

        assert_eq!(
            resolve_log_dir(Some("/fallback".into()), None),
            PathBuf::from("/fallback/Documents/sunkeytest-logs")
        );
        assert!(lookup_sudo_user(None, None, None).is_none());
        let missing = lookup_sudo_user(Some("sunkeytest-no-such-user-7f3a"), None, None);
        assert!(missing.is_none());
        assert_eq!(
            resolve_log_dir(Some("/fallback".into()), missing.as_ref()),
            PathBuf::from("/fallback/Documents/sunkeytest-logs")
        );
        assert_eq!(resolve_log_dir(None, None), PathBuf::from("./Documents/sunkeytest-logs"));
    }


    #[test]
    fn counts_and_held() {
        let mut a = Analyzer::default();
        a.key("e", 0.0, 30, 1, Some(0x70004));
        a.key("e", 100.0, 31, 1, None);
        let l = a.key("e", 150.0, 32, 1, None);
        assert_eq!(l.held, 3);
        a.key("e", 200.0, 31, 0, None);
        let l = a.key("e", 300.0, 30, 0, None);
        assert_eq!(l.held, 1);
        assert_eq!(l.dt, Some(300.0));
        assert_eq!(a.max_held, 3);
        let s = a.summary();
        assert!(s.contains("max simultaneous keys held: 3"));
        assert!(s.contains("pressed but never released (stuck): 1"));
        assert!(s.contains("KEY_D"));
    }

    #[test]
    fn chatter_detection() {
        let mut a = Analyzer::default();
        a.key("e", 0.0, 30, 1, None);
        a.key("e", 5.0, 30, 0, None);
        a.key("e", 9.0, 30, 1, None); // re-press 9 ms after first press
        a.key("e", 50.0, 30, 0, None);
        a.key("e", 500.0, 30, 1, None);
        a.key("e", 600.0, 30, 0, None);
        assert_eq!(a.keys[&30].chatter, 1);
        assert_eq!(a.keys[&30].press, 3);
        assert_eq!(a.keys[&30].release, 3);
        assert!(a.summary().contains("chatter (repeat presses under 15 ms): 1"));
    }

    #[test]
    fn rollover() {
        let mut a = Analyzer::default();
        assert!(!a.hid(&[0, 0, 4, 0, 0, 0, 0, 0], false));
        assert!(a.hid(&[0, 0, 1, 1, 1, 1, 1, 1], false));
        assert!(!a.hid(&[2, 0, 0, 4, 0, 0, 0, 0, 0], true));
        assert!(a.hid(&[2, 0, 0, 1, 1, 1, 1, 1, 1], true));
        // modifier byte 0x01 (LeftCtrl) is not a rollover error
        assert!(!a.hid(&[1, 0, 4, 0, 0, 0, 0, 0], false));
        assert_eq!(a.rollover_reports, 2);
    }

    #[test]
    fn report_ids() {
        let boot = [0x05, 0x01, 0x09, 0x06, 0xa1, 0x01, 0x05, 0x07, 0x19, 0xe0, 0x29, 0xe7, 0x15, 0x00, 0x25, 0x01, 0x75, 0x01, 0x95, 0x08, 0x81, 0x02];
        assert!(!descriptor_has_report_id(&boot));
        let with_id = [0x05, 0x01, 0x85, 0x02, 0x09, 0x06];
        assert!(descriptor_has_report_id(&with_id));
    }
}
