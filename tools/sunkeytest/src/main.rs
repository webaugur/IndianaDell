//! sunkeytest: fast-and-dirty key logger for Sun Type 5/6/7 USB keyboards.
use evdev::{Device, EventType, InputEvent, KeyCode, LedCode, LedEvent};
use std::collections::{BTreeMap, BTreeSet, HashMap};
use std::fs::{self, File, OpenOptions};
use std::io::{Read, Write};
use std::os::fd::{AsRawFd, RawFd};
use std::os::unix::fs::OpenOptionsExt;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicI32, Ordering};
use std::time::{SystemTime, UNIX_EPOCH};

static STOP: AtomicBool = AtomicBool::new(false);
static STOP_SIGNAL: AtomicI32 = AtomicI32::new(0);
extern "C" fn on_signal(sig: libc::c_int) {
    let _ = STOP_SIGNAL.compare_exchange(0, sig, Ordering::SeqCst, Ordering::SeqCst);
    STOP.store(true, Ordering::SeqCst);
}

fn signal_name(sig: libc::c_int) -> &'static str {
    match sig {
        libc::SIGINT => "SIGINT",
        libc::SIGTERM => "SIGTERM",
        libc::SIGHUP => "SIGHUP",
        _ => "device or other error",
    }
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
    stdout_gone: bool,
}
impl Log {
    fn new() -> Self {
        Log { file: None, path: None, stdout_gone: false }
    }
    // The terminal may disappear on SIGHUP; the log file must still be written.
    fn show(&mut self, s: &str) {
        if !self.stdout_gone {
            let mut o = std::io::stdout();
            if writeln!(o, "{}", s).and_then(|_| o.flush()).is_err() {
                self.stdout_gone = true;
            }
        }
    }
    fn saved(&mut self) {
        if let Some(p) = self.path.clone() {
            self.show(&format!("Log saved: {}", p.display()));
        }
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
            let _ = writeln!(std::io::stderr(), "warning: cannot change owner of {}: {}", p.display(), e);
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
        // Write and flush every line first so kill -9 still leaves the events.
        if let Some(f) = self.file.as_mut() {
            let _ = writeln!(f, "{}", s);
            let _ = f.flush();
        }
        self.show(s);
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

// ---------------------------------------------------------------- exit detection
const ESC_HOLD_MS: f64 = 2000.0;

#[derive(Debug, Clone, Copy, PartialEq)]
enum ExitChord {
    CtrlC,
    HoldEsc,
}
impl ExitChord {
    fn describe(self) -> &'static str {
        match self {
            ExitChord::CtrlC => "Ctrl-C",
            ExitChord::HoldEsc => "Esc held for 2 seconds",
        }
    }
}

#[derive(Default, Debug)]
struct ExitDetector {
    held: BTreeSet<(String, u16)>,
    esc: BTreeMap<String, f64>,
    exit: Option<ExitChord>,
}
impl ExitDetector {
    fn event(&mut self, node: &str, t: f64, ev: &InputEvent, grabbed: bool) -> Option<ExitChord> {
        if !grabbed || self.exit.is_some() {
            return self.exit;
        }
        let ty = ev.event_type().0;
        let code = ev.code();
        if ty == EV_SYN && code == SYN_DROPPED {
            self.held.retain(|(n, _)| n != node);
            self.esc.remove(node);
            return None;
        }
        if ty != EV_KEY {
            return None;
        }
        let ctrl_l = KeyCode::KEY_LEFTCTRL.0;
        let ctrl_r = KeyCode::KEY_RIGHTCTRL.0;
        let c = KeyCode::KEY_C.0;
        let esc = KeyCode::KEY_ESC.0;
        if code != ctrl_l && code != ctrl_r && code != c && code != esc {
            return None;
        }
        let id = (node.to_string(), code);
        match ev.value() {
            1 => {
                self.held.insert(id);
                if code == esc {
                    self.esc.entry(node.to_string()).or_insert(t);
                }
                let has = |k: u16| self.held.contains(&(node.to_string(), k));
                if (code == c || code == ctrl_l || code == ctrl_r)
                    && has(c) && (has(ctrl_l) || has(ctrl_r)) {
                    self.exit = Some(ExitChord::CtrlC);
                }
            }
            0 => {
                self.tick(t);
                self.held.remove(&id);
                if code == esc {
                    self.esc.remove(node);
                }
            }
            // Autorepeat neither starts nor restarts the Esc timer.
            _ => {
                self.tick(t);
            }
        }
        self.exit
    }
    fn tick(&mut self, t: f64) -> Option<ExitChord> {
        if self.exit.is_none() && self.esc.values().any(|start| t - start >= ESC_HOLD_MS) {
            self.exit = Some(ExitChord::HoldEsc);
        }
        self.exit
    }
}

#[derive(Default)]
struct Capture {
    an: Analyzer,
    pending_scan: HashMap<String, u32>,
    exit: ExitDetector,
}
impl Capture {
    fn stopped(&mut self) -> bool {
        STOP.load(Ordering::SeqCst) || self.exit.tick(mono_ms()).is_some()
    }

    // During the LED test, check every evdev node without waiting.
    fn read_evdevs(&mut self, evdevs: &mut [(String, Device)], pfds: Option<&[libc::pollfd]>, log: &mut Log) {
        for idx in 0..evdevs.len() {
            if self.stopped() {
                break;
            }
            if let Some(p) = pfds {
                if p[idx].revents & (libc::POLLIN | libc::POLLERR | libc::POLLHUP) == 0 {
                    continue;
                }
            }
            let (path, d) = &mut evdevs[idx];
            let evs: Vec<InputEvent> = match d.fetch_events() {
                Ok(it) => it.collect(),
                Err(e) if e.kind() == std::io::ErrorKind::WouldBlock => continue,
                Err(e) if e.kind() == std::io::ErrorKind::Interrupted => continue,
                Err(e) => {
                    log.line(&format!("{} read error: {} (device unplugged?)", path, e));
                    STOP.store(true, Ordering::SeqCst);
                    continue;
                }
            };
            let grabbed = d.is_grabbed();
            for ev in evs {
                self.event(path, mono_ms(), &ev, grabbed, log);
                if self.exit.exit.is_some() || STOP.load(Ordering::SeqCst) {
                    break;
                }
            }
        }
    }

    fn event(&mut self, path: &str, t: f64, ev: &InputEvent, grabbed: bool, log: &mut Log) {
        let et = ev.event_type().0;
        let code = ev.code();
        let val = ev.value();
        if et == EV_MSC && code == MSC_SCAN {
            self.pending_scan.insert(path.to_string(), val as u32);
        } else if et == EV_KEY {
            let scan = self.pending_scan.remove(path);
            let kl = self.an.key(path, t, code, val, scan);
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
            // Record the chord keys before acting on them so they count in the test.
            self.exit.event(path, t, ev, grabbed);
        } else if et == EV_SYN && code == SYN_DROPPED {
            self.an.dropped += 1;
            self.exit.event(path, t, ev, grabbed);
            log.line(&format!("{:>14.3}  {:<21} SYN_DROPPED (kernel dropped events)", t, path));
        } else if et == EV_LED {
            log.line(&format!("{:>14.3}  {:<21} EV_LED code {} value {}", t, path, code, val));
        } else if et != EV_SYN && et != EV_MSC {
            log.line(&format!("{:>14.3}  {:<21} type {} code {} value {}", t, path, et, code, val));
        }
    }
}

// ---------------------------------------------------------------- LED test
const LEDS: [(LedCode, &str); 5] = [
    (LedCode::LED_NUML, "NUMLOCK"),
    (LedCode::LED_CAPSL, "CAPSLOCK"),
    (LedCode::LED_SCROLLL, "SCROLLLOCK"),
    (LedCode::LED_COMPOSE, "COMPOSE"),
    (LedCode::LED_KANA, "KANA"),
];

type LedStates = Vec<(usize, evdev::AttributeSet<LedCode>)>;

fn write_leds(d: &mut Device, o: &evdev::AttributeSet<LedCode>) {
    for (code, _) in LEDS {
        let _ = d.send_events(&[*LedEvent::new(code, if o.contains(code) { 1 } else { 0 })]);
    }
}

fn led_wait(devs: &mut [(String, Device)], ms: u64, cap: &mut Capture, log: &mut Log) -> bool {
    let end = mono_ms() + ms as f64;
    loop {
        cap.read_evdevs(devs, None, log);
        if cap.stopped() {
            return false;
        }
        let left = end - mono_ms();
        if left <= 0.0 {
            return true;
        }
        std::thread::sleep(std::time::Duration::from_millis((left.ceil() as u64).min(50)));
    }
}

fn led_test(devs: &mut [(String, Device)], log: &mut Log, cap: &mut Capture) -> LedStates {
    let mut pending: LedStates = Vec::new();
    for i in 0..devs.len() {
        if cap.stopped() {
            break;
        }
        let (path, d) = &mut devs[i];
        let path = path.clone();
        let supported = d.supported_leds().map(|s| s.iter().collect::<Vec<_>>());
        if let Ok(o) = d.get_led_state() {
            pending.push((i, o));
        }
        log.line(&format!("LEDS {} supported: {}", path, supported.as_ref().map(|s| s.iter().map(|l| format!("{:?}", l)).collect::<Vec<_>>().join(",")).unwrap_or_else(|| "none".into())));
        for (code, name) in LEDS {
            if cap.stopped() {
                return pending;
            }
            let sup = supported.as_ref().map(|s| s.contains(&code)).unwrap_or(false);
            let r1 = devs[i].1.send_events(&[*LedEvent::new(code, 1)]);
            if !led_wait(devs, 600, cap, log) {
                return pending;
            }
            let on = devs[i].1.get_led_state().map(|s| s.contains(code)).ok();
            let _ = devs[i].1.send_events(&[*LedEvent::new(code, 0)]);
            if !led_wait(devs, 300, cap, log) {
                return pending;
            }
            let off = devs[i].1.get_led_state().map(|s| s.contains(code)).ok();
            log.line(&format!(
                "LEDS {} {:<10} listed={} write={} readback_on={:?} readback_off={:?}",
                path, name, sup, r1.map(|_| "ok".to_string()).unwrap_or_else(|e| format!("ERR {}", e)), on, off
            ));
        }
        for (j, o) in pending.drain(..) {
            write_leds(&mut devs[j].1, &o);
            log.line(&format!("LEDS {} restored original state: {}", devs[j].0, o.iter().map(|l| format!("{:?}", l)).collect::<Vec<_>>().join(",")));
        }
    }
    pending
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
Stop with Ctrl-C, or hold Esc for 2 seconds with --grab, to print the summary."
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
        Ok(p) => log.show(&format!("Logging to {}", p.display())),
        Err(e) => eprintln!("warning: cannot create log file: {} (continuing with stdout only)", e),
    }

    // Handle signals from the start of logging, including while writing the header.
    unsafe {
        libc::signal(libc::SIGINT, on_signal as *const () as usize);
        libc::signal(libc::SIGTERM, on_signal as *const () as usize);
        libc::signal(libc::SIGHUP, on_signal as *const () as usize);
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
    if grab {
        log.line(" 4. Watch the LEDs if --leds was given.");
        log.line(" 5. To stop with --grab: press Ctrl-C (left or right Ctrl) on this keyboard, or hold Esc for 2 seconds.");
        log.line("    Tap keys individually to test them; the exit keys are logged too.");
    } else {
        log.line(" 4. Watch the LEDs if --leds was given. Press Ctrl-C to stop and get the summary.");
    }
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
    let mut cap = Capture::default();
    let mut pending_leds: LedStates = Vec::new();
    let mut failed = false;
    if evdevs.is_empty() && hidraws.is_empty() {
        log.line("No device node could be opened; nothing to watch.");
        failed = true;
        STOP.store(true, Ordering::SeqCst);
    }

    if !STOP.load(Ordering::SeqCst) {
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
            pending_leds = led_test(&mut evdevs, &mut log, &mut cap);
        }
    }

    if evdevs.iter().any(|(_, d)| d.is_grabbed()) {
        log.line("Watching. Press keys; Ctrl-C on this keyboard or hold Esc for 2 seconds to stop.");
    } else {
        log.line("Watching. Press keys; Ctrl-C to stop.");
    }
    log.line("TIME(ms)        DT(ms)     NODE                  SCAN        CODE NAME                 VALUE   HELD");

    let mut buf = [0u8; 4096];
    while !STOP.load(Ordering::SeqCst) && cap.exit.exit.is_none() {
        let mut pfds: Vec<libc::pollfd> = Vec::new();
        for (_, d) in &evdevs {
            pfds.push(libc::pollfd { fd: d.as_raw_fd(), events: libc::POLLIN, revents: 0 });
        }
        for (_, f, _) in &hidraws {
            pfds.push(libc::pollfd { fd: f.as_raw_fd(), events: libc::POLLIN, revents: 0 });
        }
        let r = unsafe { libc::poll(pfds.as_mut_ptr(), pfds.len() as libc::nfds_t, 250) };
        if r < 0 {
            if cap.stopped() {
                break;
            }
            continue; // EINTR from the signal
        }
        let nev = evdevs.len();
        cap.read_evdevs(&mut evdevs, Some(&pfds), &mut log);
        let _ = EventType::KEY;
        for j in 0..hidraws.len() {
            if STOP_SIGNAL.load(Ordering::SeqCst) != 0 {
                break;
            }
            if pfds[nev + j].revents & (libc::POLLIN | libc::POLLERR | libc::POLLHUP) == 0 {
                continue;
            }
            // Read a bounded batch so a busy device cannot delay shutdown.
            for _ in 0..64 {
                let (path, f, has) = &mut hidraws[j];
                match f.read(&mut buf) {
                    Ok(0) => break,
                    Ok(n) => {
                        let t = mono_ms();
                        let rep = &buf[..n];
                        let roll = cap.an.hid(rep, *has);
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
        // Check elapsed time even when no repeat events arrive while Esc is held.
        cap.exit.tick(mono_ms());
        let _ = RawFd::default;
    }

    // Release every grab and restore changed LEDs before reporting shutdown.
    let mut released = Vec::new();
    for (p, d) in evdevs.iter_mut() {
        if d.is_grabbed() {
            let _ = d.ungrab();
            released.push(p.clone());
        }
    }
    // A completed LED test has already restored the LEDs.
    for (i, o) in &pending_leds {
        write_leds(&mut evdevs[*i].1, o);
    }
    for p in released {
        log.line(&format!("ungrabbed {}", p));
    }
    for (i, o) in &pending_leds {
        log.line(&format!("LEDS {} restored original state on exit: {}", evdevs[*i].0, o.iter().map(|l| format!("{:?}", l)).collect::<Vec<_>>().join(",")));
    }
    let sig = STOP_SIGNAL.load(Ordering::SeqCst);
    if let Some(chord) = cap.exit.exit {
        log.line(&format!("Stopped by {}. Any keys used to stop that are still held will appear below as pressed but never released.", chord.describe()));
    } else if sig != 0 {
        log.line(&format!("Stopped by {}.", signal_name(sig)));
    } else if !failed {
        log.line("Stopped because an input device could not be read.");
    }
    log.line("");
    for l in cap.an.summary().lines() {
        log.line(l);
    }
    log.saved();
    if failed {
        drop(evdevs);
        std::process::exit(1);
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

    fn synth(code: KeyCode, value: i32) -> InputEvent {
        InputEvent::new(EV_KEY, code.0, value)
    }

    #[test]
    fn ctrl_c_exits_with_either_control() {
        for ctrl in [KeyCode::KEY_LEFTCTRL, KeyCode::KEY_RIGHTCTRL] {
            let mut x = ExitDetector::default();
            assert_eq!(x.event("e", 0.0, &synth(ctrl, 1), true), None);
            assert_eq!(x.event("e", 10.0, &synth(KeyCode::KEY_C, 1), true), Some(ExitChord::CtrlC));

            let mut reverse = ExitDetector::default();
            assert_eq!(reverse.event("e", 0.0, &synth(KeyCode::KEY_C, 1), true), None);
            assert_eq!(reverse.event("e", 10.0, &synth(ctrl, 1), true), Some(ExitChord::CtrlC));
        }
    }

    #[test]
    fn separate_keys_and_ungrabbed_chords_do_not_exit() {
        let mut x = ExitDetector::default();
        let events = [
            (KeyCode::KEY_LEFTCTRL, 1), (KeyCode::KEY_LEFTCTRL, 0),
            (KeyCode::KEY_C, 1), (KeyCode::KEY_C, 0),
            (KeyCode::KEY_RIGHTCTRL, 1), (KeyCode::KEY_A, 1),
            (KeyCode::KEY_RIGHTCTRL, 0), (KeyCode::KEY_C, 1),
        ];
        for (i, (k, v)) in events.iter().enumerate() {
            assert_eq!(x.event("e", i as f64 * 100.0, &synth(*k, *v), true), None);
        }
        let mut ungrabbed = ExitDetector::default();
        assert_eq!(ungrabbed.event("e", 0.0, &synth(KeyCode::KEY_LEFTCTRL, 1), false), None);
        assert_eq!(ungrabbed.event("e", 10.0, &synth(KeyCode::KEY_C, 1), false), None);
        assert_eq!(ungrabbed.event("e", 20.0, &synth(KeyCode::KEY_ESC, 1), false), None);
        assert_eq!(ungrabbed.tick(3000.0), None);
    }

    #[test]
    fn chord_keys_are_recorded_first() {
        let mut cap = Capture::default();
        let path = std::env::temp_dir().join(format!("sunkeytest-unit-{}.log", std::process::id()));
        let mut log = Log::new();
        log.stdout_gone = true;
        log.file = Some(File::create(&path).unwrap());
        let ctrl = KeyCode::KEY_LEFTCTRL;
        let c = KeyCode::KEY_C;
        cap.event("e", 0.0, &synth(ctrl, 1), true, &mut log);
        cap.event("e", 100.0, &synth(c, 1), true, &mut log);
        assert_eq!(cap.exit.exit, Some(ExitChord::CtrlC));
        assert_eq!(cap.an.keys[&ctrl.0].press, 1);
        assert_eq!(cap.an.keys[&c.0].press, 1);
        // The file is still open: both lines must already have been flushed.
        let content = fs::read_to_string(&path).unwrap();
        let _ = fs::remove_file(&path);
        assert_eq!(content.lines().count(), 2);
        assert!(content.contains("KEY_LEFTCTRL"));
        assert!(content.contains("KEY_C"));
    }

    #[test]
    fn hold_escape_two_seconds_without_repeats() {
        let mut x = ExitDetector::default();
        assert_eq!(x.event("e", 100.0, &synth(KeyCode::KEY_ESC, 1), true), None);
        assert_eq!(x.tick(2099.0), None);
        assert_eq!(x.tick(2100.0), Some(ExitChord::HoldEsc));
    }

    #[test]
    fn escape_repeats_do_not_reset_timer() {
        let mut x = ExitDetector::default();
        assert_eq!(x.event("e", 0.0, &synth(KeyCode::KEY_ESC, 1), true), None);
        for t in [500.0, 1000.0, 1500.0] {
            assert_eq!(x.event("e", t, &synth(KeyCode::KEY_ESC, 2), true), None);
        }
        assert_eq!(x.event("e", 2000.0, &synth(KeyCode::KEY_ESC, 2), true), Some(ExitChord::HoldEsc));
    }

    #[test]
    fn short_escape_presses_do_not_exit() {
        let mut x = ExitDetector::default();
        assert_eq!(x.event("e", 0.0, &synth(KeyCode::KEY_ESC, 1), true), None);
        assert_eq!(x.event("e", 1900.0, &synth(KeyCode::KEY_ESC, 0), true), None);
        assert_eq!(x.tick(5000.0), None);
        assert_eq!(x.event("e", 6000.0, &synth(KeyCode::KEY_ESC, 1), true), None);
        assert_eq!(x.tick(7999.0), None);
        assert_eq!(x.event("e", 7999.0, &synth(KeyCode::KEY_ESC, 0), true), None);
        assert_eq!(x.tick(10000.0), None);
    }

    #[test]
    fn dropped_events_clear_exit_detector() {
        let mut x = ExitDetector::default();
        x.event("e", 0.0, &synth(KeyCode::KEY_LEFTCTRL, 1), true);
        x.event("e", 1.0, &synth(KeyCode::KEY_ESC, 1), true);
        x.event("e", 2.0, &InputEvent::new(EV_SYN, SYN_DROPPED, 0), true);
        assert_eq!(x.event("e", 10.0, &synth(KeyCode::KEY_C, 1), true), None);
        assert_eq!(x.tick(3000.0), None);
    }

}
