// Release checks and verified updates for Smart Build itself. A wrapped build never checks and never prints a notice.
// The check is one anonymous GET of the public latest-release record; curl makes it, with a fixed User-Agent.

const DAY: f64 = 86400.0;

fn repository() -> String { "https://github.com/michael-berardi/smart-build" }
fn release_url() -> String {
    let local = os::env("SMART_BUILD_UPDATE_API").trim();  // a local release server, for tests
    if local != "" { return local; }
    format!("{}/releases/latest", repository().replace("https://github.com/", "https://api.github.com/repos/"))
}

struct Release { version: String, notes: String, script: String, sums: String }

/// "1.2.3" from "1.2.3" or "v1.2.3"; "" for prereleases and anything else.
fn stable(raw: String) -> String {
    let t = raw.trim();
    let v = if t.starts_with("v") { t.slice(1, t.len()) } else { t };
    if v.len() <= 40 && std::regex::is_match("^[0-9]+\\.[0-9]+\\.[0-9]+$", v.clone()) { v } else { "" }
}
fn newer(current: String, latest: String) -> bool {
    let a = stable(current);
    let b = stable(latest);
    if a == "" || b == "" { return false; }
    let x = a.split(".");
    let y = b.split(".");
    let mut i: usize = 0;
    while i < 3 {
        let m: i64 = x[i].parse_i64().unwrap_or(0);
        let n: i64 = y[i].parse_i64().unwrap_or(0);
        if n != m { return n > m; }
        i = i + 1;
    }
    false
}

// ---------------------------------------------------------------- the one cache file

struct Saved {
    checked: f64, claimed: f64, latest: String, error: String, skipped: String, shown: String, shown_at: f64,
    auto_check: bool, auto_install: bool, asked: bool, auto_error: String,
}
fn cache_dir() -> String {
    let xdg = os::env("XDG_CACHE_HOME").trim();
    if xdg != "" { return std::path::join(queue::expand(xdg), "smart-build"); }
    std::path::join(std::env::home_dir(), if std::env::os() == "macos" { "Library/Caches/smart-build" } else { ".cache/smart-build" })
}
fn log_path() -> String { std::path::join(cache_dir(), "update.log") }
fn yes(o: &Json, k: String, missing: bool) -> bool { if o.has(k.clone()) && o.get(k.clone()).is_bool() { o.get(k).as_bool() } else { missing } }

fn load() -> Saved {
    let raw = std::fs::read_to_string(std::path::join(cache_dir(), "update.json"));
    let mut o = std::Json::object();
    if raw.is_ok() { let parsed = std::json::parse(raw.unwrap()); if parsed.is_ok() { let v: Json = parsed.unwrap(); if v.is_object() { o = v; } } }
    Saved { checked: tickets::real(&o, "checkedAt", 0.0), claimed: tickets::real(&o, "claimedAt", 0.0), latest: tickets::text(&o, "latest"), error: tickets::text(&o, "error"),
        skipped: tickets::text(&o, "skipped"), shown: tickets::text(&o, "shownVersion"), shown_at: tickets::real(&o, "shownAt", 0.0), auto_check: yes(&o, "autoCheck", true),
        auto_install: yes(&o, "autoInstall", false), asked: yes(&o, "asked", false), auto_error: tickets::text(&o, "autoError") }
}
fn store(s: &Saved) -> bool {
    if os::mkdir_private(cache_dir()) != 0 { return false; }
    os::write_private(std::path::join(cache_dir(), "update.json"), format!("{{\"asked\": {}, \"autoCheck\": {}, \"autoError\": {}, \"autoInstall\": {}, \"checkedAt\": {}, \"claimedAt\": {}, \"error\": {}, \"latest\": {}, \"shownAt\": {}, \"shownVersion\": {}, \"skipped\": {}}}",
        s.asked, s.auto_check, tickets::optional(s.auto_error.clone()), s.auto_install, os::fixed(s.checked, 3), os::fixed(s.claimed, 3), tickets::optional(s.error.clone()),
        tickets::optional(s.latest.clone()), os::fixed(s.shown_at, 3), tickets::optional(s.shown.clone()), tickets::optional(s.skipped.clone())))
}
fn recent(at: f64, seconds: f64) -> bool { let age = os::now() - at; age >= 0.0 && age < seconds }

/// Off in CI, in agent hosts, inside a wrapped build and when opted out.
fn enabled(s: &Saved) -> bool {
    let off = os::env("SMART_BUILD_NO_UPDATE_CHECK").trim();
    if off != "" && off != "0" { return false; }
    let hosts = ["CI", "SMART_BUILD_TICKET", "CLAUDECODE", "CODEX_SANDBOX", "PI_AGENT", "ANTIGRAVITY", "DSH_AGENT", "SMART_BUILD_AGENT"];
    let mut i: usize = 0;
    while i < hosts.len() { if os::env(hosts[i]).trim() != "" { return false; } i = i + 1; }
    s.auto_check
}

// ---------------------------------------------------------------- the check

/// The body at url, or why there is none. Only https, except for the local test server.
fn get(url: String, seconds: i64) -> Result<String, String> {
    let mut a: Vec<String> = Vec::new();
    a.push("-fsSL"); a.push("--proto"); a.push(if os::env("SMART_BUILD_UPDATE_API").trim() != "" { "=http,https" } else { "=https" });
    a.push("--max-time"); a.push(format!("{}", seconds)); a.push("--max-filesize"); a.push("1048576");
    a.push("-A"); a.push("smart-build-update-check"); a.push("-H"); a.push("Accept: application/vnd.github+json, */*"); a.push("--"); a.push(url);
    let done = std::process::run_timeout("curl", a, "/", (seconds + 2) * 1000);
    if done.exit_code == 0 { return Ok(done.stdout); }
    if done.exit_code < 0 && done.stderr.contains("No such file") { return Err("curl is not installed; install it with your package manager"); }
    let said = done.stderr.trim().split("\n");
    let why = said[0].replace("curl: ", "").trim();
    Err(if why == "" { format!("curl exited with status {}", done.exit_code) } else { os::clip(why, 160) })
}

/// The latest stable release. An empty version means there is nothing to offer.
fn fetch() -> Result<Release, String> {
    let none = Release { version: "", notes: "", script: "", sums: "" };
    let body = get(release_url(), 4);
    if body.is_err() { return Err(body.unwrap_err()); }
    let parsed = std::json::parse(body.unwrap());
    if !parsed.is_ok() { return Err("the release record is not JSON"); }
    let o: Json = parsed.unwrap();
    if !o.is_object() { return Err("the release record is not a JSON object"); }
    let version = stable(tickets::text(&o, "tag_name"));
    if yes(&o, "draft", false) || yes(&o, "prerelease", false) || version == "" { return Ok(none); }
    let mut script = String::new();
    let mut sums = String::new();
    if o.has("assets") && o.get("assets").is_array() {
        let list = o.get("assets");
        let mut i: usize = 0;
        while i < list.len() {
            let one: Json = list.at(i);
            if one.is_object() {
                let name = tickets::text(&one, "name");
                if name == "install.sh" { script = tickets::text(&one, "browser_download_url"); }
                if name == "SHA256SUMS" { sums = tickets::text(&one, "browser_download_url"); }
            }
            i = i + 1;
        }
    }
    Ok(Release { version: version, notes: tickets::text(&o, "body"), script: script, sums: sums })
}
/// Fetch now and record the outcome, a failure with its cause.
fn check() -> Result<Release, String> {
    let got = fetch();
    let mut s = load();
    s.checked = os::now();
    s.claimed = 0.0;
    if got.is_err() {
        let why = got.unwrap_err();
        s.error = why.clone();
        let _kept = store(&s);
        return Err(format!("update check failed: {}", why));
    }
    let r: Release = got.unwrap();
    s.error = "";
    s.latest = r.version.clone();
    let _kept = store(&s);
    Ok(r)
}

/// After status or --version on a terminal: start the daily check in the background, then show a known newer release.
pub fn after_command() {
    if !os::is_tty(1) || !os::is_tty(2) { return; }
    let mut s = load();
    if !enabled(&s) { return; }
    if !recent(s.checked, DAY) && !recent(s.claimed, 60.0) {
        s.claimed = os::now();
        let me = os::self_path();
        if store(&s) && me != "" { os::detach(me, "__update-check"); }
    }
    let latest = s.latest.clone();
    if !newer(cli::version(), latest.clone()) || s.skipped == latest || (s.shown == latest && recent(s.shown_at, DAY)) { return; }
    s.shown = latest.clone();
    s.shown_at = os::now();
    if !store(&s) { return; }
    std::io::eprintln(format!("smart-build {} available (you have {}) · run: smart-build update", latest, cli::version()));
    let more = if s.auto_install { "skip: smart-build update --skip" } else { "turn on automatic updates: smart-build update --auto on · skip: smart-build update --skip" };
    let term = os::env("TERM");
    if term != "" && term != "dumb" && os::env("NO_COLOR") == "" { std::io::eprintln(format!("\x1b[2m{}\x1b[0m", more)); } else { std::io::eprintln(more); }
}

/// The detached check: record the result, then install quietly when automatic updates are on.
pub fn worker() {
    let got = check();
    if got.is_err() { return; }
    let r: Release = got.unwrap();
    let mut s = load();
    if !newer(cli::version(), r.version.clone()) || !s.auto_install || s.skipped == r.version { return; }
    let _noted = os::append_private(log_path(), format!("{} installing {} over {}\n", os::fixed(os::now(), 0), r.version, cli::version()));
    let why = install(&r, log_path());
    s = load();
    s.auto_error = if why == "" { "" } else { format!("{}: {}", r.version, why) };  // the notice falls back to asking
    let _kept = store(&s);
    os::trim_file(log_path(), 262144);
}

// ---------------------------------------------------------------- install and rollback

/// The install.sh home when this program runs from it (<home>/bin/smart-build), else "". The bin folder may be a link.
fn installer_home() -> String {
    let chosen = os::env("SMART_BUILD_HOME");
    let home = os::real_directory(if chosen != "" { queue::expand(chosen) } else { std::path::join(std::env::home_dir(), ".smart-build") });
    if home != "" && os::self_path() == format!("{}/smart-build", os::real_directory(format!("{}/bin", home))) { home } else { "" }
}
fn unmanaged() -> String {
    format!("this copy was not installed by install.sh, so it is not replaced; update it the way you installed it, or run: curl -fsSL {}/releases/latest/download/install.sh | sh", repository())
}
fn checksum_for(name: String, sums: String) -> String {
    let lines = sums.split("\n");
    let mut i: usize = 0;
    while i < lines.len() {
        let line = lines[i].trim();
        if line.len() > 66 && line.slice(64, 65) == " " {
            let file = line.slice(65, line.len()).trim();
            if (file == name || file == format!("*{}", name)) && std::regex::is_match("^[0-9a-fA-F]+$", line.slice(0, 64)) { return line.slice(0, 64).to_lower(); }
        }
        i = i + 1;
    }
    ""
}
/// Run the release's own installer once its SHA-256 matches the release's SHA256SUMS. "" or why nothing was installed.
fn install(r: &Release, log: String) -> String {
    let home = installer_home();
    if home == "" { return unmanaged(); }
    if r.script == "" || r.sums == "" { return format!("release {} has no install.sh or SHA256SUMS asset", r.version); }
    if !r.script.ends_with("/install.sh") { return format!("release {} names an unexpected address for install.sh: {}", r.version, os::clip(r.script.clone(), 100)); }
    let sums = get(r.sums.clone(), 60);
    if sums.is_err() { return format!("download failed: {}", sums.unwrap_err()); }
    let script = get(r.script.clone(), 60);
    if script.is_err() { return format!("download failed: {}", script.unwrap_err()); }
    let text = script.unwrap();
    let want = checksum_for("install.sh", sums.unwrap());
    if want == "" || std::crypto::sha256::str(text.clone()) != want { return "install.sh does not match the release's SHA256SUMS; nothing was installed"; }
    let folder = std::path::join(std::env::temp_dir(), format!("smart-build-update-{}-{}", os::pid(), os::random_hex()));
    os::hold_signals(true);  // from here a stop signal waits until the installer has put things back and the folder is gone
    if !os::mkdir_new(folder.clone()) { os::hold_signals(false); return format!("no temporary folder: {}", os::last_error()); }
    let path = format!("{}/install.sh", folder);
    let mut code: i64 = 1;
    if os::write_private(path.clone(), text) {
        let cut = r.script.len() - "/install.sh".len();
        os::setenv("SMART_BUILD_HOME", home, true);
        os::setenv("SMART_BUILD_VERSION", r.version.clone(), true);  // the installer refuses any other version
        os::setenv("SMART_BUILD_RELEASE_BASE", r.script.slice(0, cut), true);
        os::setenv("SMART_BUILD_NO_UPDATE_CHECK", "1", true);
        code = os::run_script(path, log);
    }
    let _gone = std::fs::remove_dir_all(folder);
    if os::interrupted() != 0 { os::die_by(os::interrupted()); }
    os::hold_signals(false);
    if code != 0 { return format!("the installer failed with exit status {}", code); }
    ""
}
/// Once a new version has run a build or status, the copy kept for --rollback can go. A build that was already running
/// when the update came is the old version: it must leave the copy alone.
pub fn settle() {
    let home = installer_home();
    if home == "" || !os::unreplaced() { return; }
    let kept = format!("{}/bin/smart-build.previous", home);
    if std::fs::is_file(kept.clone()) { os::unlink(kept); }
    let venv = format!("{}/venv.previous", home);  // what the 0.4 installer kept
    if std::fs::is_dir(venv.clone()) { let _gone = std::fs::remove_dir_all(venv); }
}
/// Bring back the Python copy a 0.x install kept as venv.previous; bin/smart-build then leads to it. "" or why not.
fn restore_venv(home: String) -> String {
    let venv = format!("{}/venv", home);
    let failed = format!("{}/venv.failed", home);
    if std::fs::is_dir(failed.clone()) { let _gone = std::fs::remove_dir_all(failed.clone()); }
    let had = std::fs::is_dir(venv.clone());  // the link folder the installer left for old launchers
    if had && !os::rename_file(venv.clone(), failed.clone()) { return os::last_error(); }
    let moved = os::rename_file(format!("{}/venv.previous", home), venv.clone());
    let linked = moved && os::relink(format!("{}/venv/bin/smart-build", home), format!("{}/bin/smart-build", home));
    if linked {
        if had { let _gone = std::fs::remove_dir_all(failed); }
        return "";
    }
    let why = os::last_error();
    if moved { let _back = os::rename_file(venv.clone(), format!("{}/venv.previous", home)); }
    if had { let _back = os::rename_file(failed, venv); }
    why
}
fn version_of(program: String, first: String) -> String {
    let mut a: Vec<String> = Vec::new();
    if first != "" { a.push("-I"); a.push(first); }
    a.push("--version");
    let was = std::process::run_timeout(program, a, "/", 10000);
    if was.exit_code == 0 { was.stdout.trim().replace("smart-build ", "") } else { "" }
}
fn rollback() -> i32 {
    let home = installer_home();
    if home == "" { std::io::eprintln("smart-build: --rollback works only for copies installed by install.sh"); return 2; }
    let mine = format!("{}/bin/smart-build", home);
    let kept = format!("{}.previous", mine);
    let venv = format!("{}/venv.previous", home);
    let native = std::fs::is_file(kept.clone());
    if !native && !std::fs::is_dir(venv.clone()) { std::io::eprintln("smart-build: no previous version is kept; it is removed once a new version has run"); return 2; }
    let was = if native { version_of(kept.clone(), "") } else { version_of(format!("{}/bin/python3", venv), format!("{}/bin/smart-build", venv)) };
    if was == "" { std::io::eprintln("smart-build: the previous version does not run; nothing was changed"); return 2; }
    let why = if !native { restore_venv(home) } else if os::rename_file(kept, mine) { "" } else { os::last_error() };
    if why != "" { std::io::eprintln(format!("smart-build: {}", why)); return 2; }
    let mut s = load();
    s.skipped = cli::version();  // neither offer nor auto-install the version just rolled back
    let _kept = store(&s);
    println!("smart-build: restored {}", was);
    0
}

// ---------------------------------------------------------------- `smart-build update`

fn show_notes(notes: String) {
    let lines = notes.split("\n");
    let mut shown: i64 = 0;
    let mut i: usize = 0;
    while i < lines.len() && shown < 6 {
        let line = lines[i].trim();
        if line != "" { println!("  {}", os::clip(line, 100)); shown = shown + 1; }
        i = i + 1;
    }
}
fn ask(question: String, otherwise: bool) -> bool {
    print!("{}", question);
    std::io::flush();
    let answer = std::io::read_line();
    if answer.is_err() { return false; }
    let a = answer.unwrap().trim().to_lower();
    if a == "" { otherwise } else { a == "y" || a == "yes" }
}
fn refuse(why: String) -> i32 { std::io::eprintln(format!("smart-build: {}", why)); 2 }
fn update_usage(why: String) -> i32 {
    std::io::eprintln("usage: smart-build update [--check | --skip | --auto on|off|status | --checks on|off | --rollback]");
    std::io::eprintln(format!("smart-build update: error: {}", why));
    2
}

pub fn command(words: Vec<String>) -> i32 {
    let mut list: Vec<String> = Vec::new();
    let mut i: usize = 0;
    while i < words.len() {  // --auto=on is --auto on
        let eq = words[i].find("=");
        if eq > 0 && words[i].starts_with("--") { list.push(words[i].slice(0, eq as usize)); list.push(words[i].slice((eq as usize) + 1, words[i].len())); }
        else { list.push(words[i].clone()); }
        i = i + 1;
    }
    let typed: String = if list.len() > 0 { list[0].clone() } else { "" };
    let verb = if typed == "" { "" } else { cli::report_option("update", typed.clone()) };
    let value = if list.len() > 1 { list[1].clone() } else { "" };
    let takes = verb == "--auto" || verb == "--checks";
    if verb == "?" { return update_usage(format!("ambiguous option: {}", typed)); }
    if verb == "--help" { print!("{}", cli::command_help("update")); return 0; }
    if verb == "" && list.len() > 0 { return update_usage(format!("unrecognized arguments: {}", typed)); }
    if list.len() > (if takes { 2 } else { 1 }) { return update_usage("only one action at a time"); }
    if takes && value != "on" && value != "off" && !(verb == "--auto" && value == "status") { return update_usage(format!("argument {}: invalid choice: '{}'", verb, value)); }
    let current = cli::version();
    let mut s = load();
    if verb == "--rollback" { return rollback(); }
    if verb == "--checks" {
        s.auto_check = value == "on";
        if !store(&s) { return refuse(os::last_error()); }
        println!("automatic checks {}", value);
        return 0;
    }
    if verb == "--auto" {
        if value == "status" {
            println!("automatic updates: {}", if s.auto_install { "on" } else { "off" });
            println!("automatic checks: {}", if enabled(&s) { "on" } else { "off" });
            if s.auto_error != "" { println!("last automatic install failed: {}", s.auto_error); }
            if s.error != "" { println!("last check failed: {}", s.error); }
            return 0;
        }
        s.auto_install = value == "on";
        s.asked = true;
        s.auto_error = "";
        if !store(&s) { return refuse(os::last_error()); }
        if value == "off" { os::unlink(log_path()); }
        println!("automatic updates {}", value);
        return 0;
    }
    if verb == "--skip" && newer(current.clone(), s.latest.clone()) {
        s.skipped = s.latest.clone();
        if !store(&s) { return refuse(os::last_error()); }
        println!("skipped {}; a newer release will show again", s.latest);
        return 0;
    }
    let got = check();
    if got.is_err() { let why = got.unwrap_err(); let _said = refuse(why); return if verb == "--check" { 1 } else { 2 }; }
    let r: Release = got.unwrap();
    if !newer(current.clone(), r.version.clone()) {
        println!("smart-build {} is current{}", current, if verb == "--skip" { "; nothing to skip" } else { "" });
        return 0;
    }
    if verb == "--skip" {
        s = load();
        s.skipped = r.version.clone();
        if !store(&s) { return refuse(os::last_error()); }
        println!("skipped {}; a newer release will show again", r.version);
        return 0;
    }
    if verb == "--check" {
        println!("smart-build {} available (you have {})", r.version, current);
        show_notes(r.notes.clone());
        return 10;
    }
    println!("smart-build {} → {}", current, r.version);
    show_notes(r.notes.clone());
    if installer_home() == "" { return refuse(unmanaged()); }
    let interactive = os::is_tty(0) && os::is_tty(1);
    if interactive && !ask(format!("Install {} now? [Y/n] ", r.version), true) { return 0; }
    std::io::flush();
    let why = install(&r, "");
    if why != "" { return refuse(why); }
    println!("smart-build {} is installed; your next command uses it", r.version);
    s = load();
    if interactive && !s.auto_install && !s.asked {
        s.auto_install = ask("Install future updates automatically? [y/N] ", false);
        s.asked = true;
        let _kept = store(&s);
    }
    0
}

#[test]
fn test_versions_and_checksums() {
    assert!(newer("1.0.0", "1.0.1") && newer("1.9.0", "v1.10.0") && newer("0.4.0", "1.0.0"));
    assert!(!newer("1.0.0", "1.0.0") && !newer("1.0.1", "1.0.0") && !newer("1.0.0", "2.0.0-rc1") && !newer("1.0.0", "latest") && !newer("1.0.0", ""));
    let sum = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad";
    assert_eq!(checksum_for("install.sh", format!("{}  other\n{}  install.sh\n", sum, sum)), sum);
    assert_eq!(checksum_for("install.sh", format!("{}  not-install.sh\n", sum)), "");
    assert_eq!(checksum_for("install.sh", "zz  install.sh"), "");
}
