// The lease: one build's place in the queue, from arrival to release. Every wait ends early on a signal or a deadline.

pub struct Keys { cwd: String, label: String, explicit: String, keys: Vec<String> }

pub struct Lease {
    state: String, keys: Keys, slots: i64, weight: i64, floor: i64, quiet: bool,
    max_wait: f64, deadline: f64, waited: f64,
    ticket: Ticket, ticket_fd: i64, project_fds: Vec<i64>, slot_fds: Vec<i64>,
    cache: Vec<Ticket>, seen: i64, read_at: i64, scanned: f64, memory_at: f64, memory: i64,
}

pub fn say(quiet: bool, message: String) { if !quiet { os::note(format!("smart-build: {}", message)); } }

// ---------------------------------------------------------------- state directory

pub fn expand(path: String) -> String {
    if path == "~" { return std::env::home_dir(); }
    if path.starts_with("~/") { return std::path::join(std::env::home_dir(), path.slice(2, path.len())); }
    path
}

pub fn default_state() -> String {
    let chosen = os::env("SMART_BUILD_STATE_DIR");
    if chosen != "" { return tidy(expand(chosen)); }
    let base = os::env("XDG_STATE_HOME");
    if base != "" { return tidy(expand(std::path::join(base, "smart-build"))); }
    tidy(std::path::join(std::env::home_dir(), ".local/state/smart-build"))
}
/// One spelling per path, the one 0.x used: no trailing or doubled "/" and no "." parts. A nested build recognizes the
/// queue it already is in by comparing spellings.
fn tidy(path: String) -> String {
    let parts = path.split("/");
    let mut kept: Vec<String> = Vec::new();
    let mut i: usize = 0;
    while i < parts.len() { if parts[i] != "" && parts[i] != "." { kept.push(parts[i].clone()); } i = i + 1; }
    let root = if !path.starts_with("/") { "" } else if path.starts_with("//") && !path.starts_with("///") { "//" } else { "/" };
    let out = format!("{}{}", root, kept.join("/"));
    if out == "" { "." } else { out }
}

/// "" when the directory is ready, else why it is refused.
pub fn prepare(path: String) -> String {
    let parts = ["", "/slots", "/projects", "/tickets", "/runs"];
    let mut i: usize = 0;
    while i < parts.len() {
        if os::mkdir_private(format!("{}{}", path, parts[i])) != 0 { return format!("state directory unusable: {}: {}", path, os::last_error()); }
        i = i + 1;
    }
    let trust = os::dir_trust(path.clone());
    if trust == 1 { return format!("state directory belongs to another user: {}", path); }
    if trust == 2 { return format!("state directory is writable by others (mode {}): {}; chmod 700 it", octal(os::mode(path.clone())), path); }
    if trust == 3 { return format!("state directory not writable: {}", path); }
    if trust == 4 { return format!("state directory unusable: {}: {}", path, os::last_error()); }
    ""
}
fn octal(mode: i64) -> String { format!("{}{}{}", (mode / 64) % 8, (mode / 8) % 8, mode % 8) }

// ---------------------------------------------------------------- project keys

fn git_top(directory: String) -> String {
    let mut at = directory;
    while true {
        let marker = std::path::join(at.clone(), ".git");
        if std::fs::is_dir(marker.clone()) || std::fs::is_file(marker) { return at; }
        let up = std::path::parent(at.clone());
        if up == at || up == "" { return ""; }
        at = up;
    }
    ""
}

/// The name 0.x gives the same lock, so the two versions exclude each other. The hash carries the identity.
pub fn lock_name(key: String) -> String {
    // The last part that says something: an empty one or a "." is none.
    let parts = key.split("/");
    let mut i = parts.len();
    let mut last = "";
    while i > 0 && last == "" { i = i - 1; if parts[i] != "." { last = parts[i].clone(); } }
    format!("{}-{}.lock", os::lock_stem(last), std::crypto::sha256::str(key).slice(0, 16))
}

/// Everything one build serializes on. The second value is "" or why the directory is refused.
pub fn resolve(cwd: String, project: String) -> Result<Keys, String> {
    let what = if cwd != "" { "--cwd" } else { "working directory" };
    let raw = if cwd != "" { expand(cwd) } else { std::env::current_dir() };
    if !std::fs::exists(raw.clone()) { return Err(format!("{} does not exist: {}", what, raw)); }
    if !std::fs::is_dir(raw.clone()) { return Err(format!("{} is not a directory: {}", what, raw)); }
    let directory = os::real_directory(raw.clone());
    if directory == "" { return Err(format!("{} cannot be resolved: {}: {}", what, raw, os::last_error())); }
    let top = git_top(directory.clone());
    let mut keys: Vec<String> = Vec::new();
    keys.push(format!("dir:{}", directory));
    if top != "" && top != directory { keys.push(format!("dir:{}", top)); }
    if project != "" { keys.push(format!("label:{}", project)); }
    // One global order, by lock file name, rules out deadlock between builds that share some of their keys.
    let mut i: usize = 1;
    while i < keys.len() {
        let mut k = i;
        while k > 0 && os::before(lock_name(keys[k].clone()), lock_name(keys[k - 1].clone())) {
            let held = keys[k].clone(); keys.set(k, keys[k - 1].clone()); keys.set(k - 1, held); k = k - 1;
        }
        i = i + 1;
    }
    let label = if project != "" { project.clone() } else if top != "" { top } else { directory.clone() };
    Ok(Keys { cwd: directory, label: label, explicit: project, keys: keys })
}

// ---------------------------------------------------------------- events and shared runs

pub fn event(state: String, name: String, fields: String) {
    let path = format!("{}/events.jsonl", state);
    if std::fs::exists(path.clone()) && std::fs::file_size(path.clone()) > 8388608 {
        let _moved = std::fs::rename(path.clone(), format!("{}/events.1.jsonl", state));
    }
    let tail = if fields == "" { "" } else { format!(", {}", fields) };
    let line = format!("{{\"time\": {}, \"event\": {}, \"pid\": {}{}}}\n", os::fixed(os::now(), 3), os::quote(name), os::pid(), tail);
    if !os::append_private(path.clone(), line) { os::note(format!("smart-build: event log not written ({}): {}", path, os::last_error())); }
}

pub fn run_path(state: String, id: String, kind: String) -> String { format!("{}/runs/{}.{}", state, id, kind) }

/// The exit status a shared build left, or -1 while there is none.
pub fn run_result(state: String, id: String) -> i64 {
    let raw = std::fs::read_to_string(run_path(state, id, "result"));
    if raw.is_err() { return -1; }
    let parsed = std::json::parse(raw.unwrap());
    if !parsed.is_ok() { return -1; }
    let o: Json = parsed.unwrap();
    if !o.is_object() || !o.has("exit") { return -1; }
    let code = o.get("exit");
    if code.is_int() { return code.as_i64(); }
    -1
}

/// Shared output is removed an hour after its last change, unless its build still runs or somebody still reads it.
pub fn prune_runs(state: String) {
    let listed = std::fs::read_dir(format!("{}/runs", state));
    if listed.is_err() { return; }
    let names = listed.unwrap();
    let cutoff = os::now_ns() - 3600000000000;
    let mut used: Vec<String> = Vec::new();
    let mut asked = false;
    let mut i: usize = 0;
    while i < names.len() {
        let name = std::path::file_name(names[i].clone());
        let path = format!("{}/runs/{}", state, name);
        let at = os::mtime_ns(path.clone());
        if at >= 0 && at < cutoff {
            if !asked {
                asked = true;
                let alive = tickets::live(state.clone());
                let mut k: usize = 0;
                while k < alive.len() { used.push(alive[k].id.clone()); used.push(alive[k].leader.clone()); k = k + 1; }
            }
            let dot = name.find(".");
            if dot < 0 || !holds(used.clone(), name.slice(0, dot as usize)) { os::unlink(path); }
        }
        i = i + 1;
    }
}

// ---------------------------------------------------------------- lifecycle

fn save(l: &mut Lease) -> bool { os::write_private(format!("{}/tickets/{}.json", l.state, l.ticket.id), tickets::encode(&l.ticket)) }

/// The highest arrival number among the tickets there are, also abandoned ones: those only make it higher.
fn newest(state: String) -> i64 {
    let mut top: i64 = 0;
    let listed = std::fs::read_dir(format!("{}/tickets", state));
    if listed.is_err() { return top; }
    let names = listed.unwrap();
    let mut i: usize = 0;
    while i < names.len() {
        let name = std::path::file_name(names[i].clone());
        let dot = name.find(".");
        if dot > 20 && name.starts_with("00") && tickets::valid_id(name.slice(0, dot as usize)) {
            let n: i64 = name.slice(0, 20).parse_i64().unwrap_or(0);
            if n > top { top = n; }
        }
        i = i + 1;
    }
    top
}

/// The next arrival number. A lost, damaged or reset counter resumes after the newest ticket, so nobody sorts ahead of a waiter.
fn next_id(state: String) -> String {
    let fd = os::seq_open(format!("{}/sequence", state));
    if fd < 0 { return ""; }
    let mut current = os::seq_read(fd);
    let top = newest(state);
    if current < top { current = top; }
    if !os::seq_write_close(fd, current + 1) { return ""; }
    let digits = format!("{}", current + 1);
    format!("{}{}-{}-{}", "00000000000000000000".slice(0, 20 - digits.len()), digits, os::pid(), os::random_hex())
}

/// Take a ticket. "" or why it could not be taken.
pub fn open_ticket(l: &mut Lease, command: Vec<String>, coalesce: bool) -> String {
    let id = next_id(l.state.clone());
    if id == "" { return format!("ticket counter unusable: {}/sequence: {}", l.state, os::last_error()); }
    let fd = os::try_lock(format!("{}/tickets/{}.lock", l.state, id));
    if fd < 0 { return format!("ticket {} cannot be locked: {}", id, os::last_error()); }
    l.ticket_fd = fd;
    l.ticket.id = id;
    l.ticket.pid = os::pid();
    l.ticket.created = os::now();
    l.ticket.state = "waiting-project";
    if coalesce {
        l.ticket.coalesce_key = std::crypto::sha256::str(format!("[{}, {}]", os::quote(l.keys.cwd.clone()), os::quote_all(command.clone())));
    }
    l.ticket.command = tickets::redact(command);
    if !save(&mut *l) { let why = os::last_error(); release(&mut *l); return format!("ticket not written: {}", why); }
    ""
}

fn drop_projects(l: &mut Lease) {
    let mut i: usize = 0;
    while i < l.project_fds.len() { os::unlock(l.project_fds[i]); i = i + 1; }
    l.project_fds = Vec::new();
}

pub fn release(l: &mut Lease) {
    let mut i: usize = 0;
    while i < l.slot_fds.len() { os::unlock(l.slot_fds[i]); i = i + 1; }
    l.slot_fds = Vec::new();
    drop_projects(&mut *l);
    if l.ticket_fd >= 0 {
        os::unlink(format!("{}/tickets/{}.json", l.state, l.ticket.id));
        os::unlink(format!("{}/tickets/{}.lock", l.state, l.ticket.id));
        os::unlock(l.ticket_fd);
        l.ticket_fd = -1;
    }
}

/// Re-read tickets only when their folder changed, was read within its clock's granularity, or a second passed.
fn refresh(l: &mut Lease) {
    let stamp = os::mtime_ns(format!("{}/tickets", l.state));
    let racy = l.seen < 0 || l.read_at - l.seen < 1100000000;
    if racy || stamp != l.seen || os::mono() - l.scanned >= 1.0 {
        l.read_at = os::now_ns();
        l.cache = tickets::live(l.state.clone());
        l.seen = stamp;
        l.scanned = os::mono();
    }
}

fn holds(keys: Vec<String>, key: String) -> bool {
    let mut i: usize = 0;
    while i < keys.len() { if keys[i] == key { return true; } i = i + 1; }
    false
}

/// An earlier build is still waiting for one of our keys numbered from..to.
fn earlier_wants(l: &Lease, from: usize, to: usize) -> bool {
    let mut i: usize = 0;
    while i < l.cache.len() {
        if l.cache[i].state == "waiting-project" && os::before(l.cache[i].id.clone(), l.ticket.id.clone()) {
            let mut k = from;
            while k < to { if holds(l.cache[i].keys.clone(), os::readable(l.keys.keys[k].clone())) { return true; } k = k + 1; }
        }
        i = i + 1;
    }
    false
}

fn expired(l: &Lease) -> bool { l.deadline >= 0.0 && os::mono() >= l.deadline }

/// Outcomes of a wait: "" got it, "signal", "wait:<message>" gave up (exit 75), else an error message.
fn take_projects(l: &mut Lease) -> String {
    let began = os::mono();
    let mut last = began;
    let mut waited = false;
    let mut announced = "";
    let mut index: usize = 0;
    while index < l.keys.keys.len() {
        if os::interrupted() != 0 { return "signal"; }
        let key = l.keys.keys[index].clone();
        let colon = key.find(":") as usize;
        let subject = key.slice(colon + 1, key.len());
        refresh(&mut *l);
        let ahead = earlier_wants(&*l, index, index + 1);
        let mut fd: i64 = -1;
        if !ahead {
            let path = format!("{}/projects/{}", l.state, lock_name(key));
            fd = os::try_lock(path.clone());
            if fd < -1 { return format!("lock file unusable: {}: {}", path, os::last_error()); }
        }
        if fd >= 0 { l.project_fds.push(fd); index = index + 1; }
        else {
            waited = true;
            if index > 0 && earlier_wants(&*l, 0, index) { drop_projects(&mut *l); index = 0; }
            if !announced.contains(format!("\n{}\n", subject)) {
                announced = format!("{}\n{}\n", announced, subject);
                say(l.quiet, format!("waiting for project {}{}", subject, busy_with(&*l)));
            } else if os::mono() - last >= 30.0 {
                last = os::mono();
                say(l.quiet, format!("still waiting for project {} [{}s]", subject, (last - began) as i64));
            }
            if expired(&*l) { return format!("wait:gave up after {}s waiting for project {}", os::general(l.max_wait), subject); }
            os::sleep_ms(if ahead { 200 } else { 50 });
        }
    }
    if waited {  // the directory may have moved or been re-pointed meanwhile: lock what is there now
        match resolve(l.keys.cwd.clone(), l.keys.explicit.clone()) {
            Ok(current) => {
                let now_keys: Keys = current;
                let mut i: usize = 0;
                while i < now_keys.keys.len() {
                    let mut known = false;
                    let mut k: usize = 0;
                    while k < l.keys.keys.len() { if l.keys.keys[k] == now_keys.keys[i] { known = true; } k = k + 1; }
                    if !known { return "the project directory or its Git work tree changed while waiting for its lock"; }
                    i = i + 1;
                }
            },
            Err(why) => { return why; }
        }
    }
    ""
}

fn busy_with(l: &Lease) -> String {
    let mut i: usize = 0;
    while i < l.cache.len() {
        if l.cache[i].state == "running" && (l.cache[i].cwd == l.keys.cwd || l.cache[i].project == l.keys.label) {
            return format!(" (busy: {}, pid {})", tickets::preview(l.cache[i].command.clone(), 60), l.cache[i].pid);
        }
        i = i + 1;
    }
    ""
}

/// "" when memory allows a start. Never holds a build when no other one is running.
fn memory_hold(l: &mut Lease, running: i64) -> String {
    if l.floor <= 0 || running == 0 { return ""; }
    if l.memory_at < 0.0 || os::mono() - l.memory_at >= 1.0 { l.memory = os::available_memory(); l.memory_at = os::mono(); }
    if l.memory < 0 || l.memory >= l.floor { return ""; }
    format!("memory low ({} GiB free, need {} GiB)", gib(l.memory), gib(l.floor))
}
pub fn gib(bytes: i64) -> String { os::fixed((bytes as f64) / 1073741824.0, 1) }
pub fn short_name(project: String) -> String {
    let mut p = project;
    while p.len() > 1 && p.ends_with("/") { p = p.slice(0, p.len() - 1); }
    std::path::file_name(p)
}

/// "" with the slots taken, "busy", or why a slot cannot be used.
fn take_slots(l: &mut Lease) -> String {
    let mut fds: Vec<i64> = Vec::new();
    let mut numbers: Vec<i64> = Vec::new();
    let mut n: i64 = 0;
    while n < l.slots && (fds.len() as i64) < l.weight {
        let digits = format!("{}", n);
        let pad = if digits.len() < 3 { "000".slice(0, 3 - digits.len()) } else { "" };
        let path = format!("{}/slots/slot-{}{}.lock", l.state, pad, digits);
        let fd = os::try_lock(path.clone());
        if fd >= 0 { fds.push(fd); numbers.push(n); }
        else if fd < -1 {
            let why = format!("lock file unusable: {}: {}", path, os::last_error());
            unlock_all(fds);
            return why;
        }
        n = n + 1;
    }
    if (fds.len() as i64) < l.weight { unlock_all(fds); return "busy"; }
    l.slot_fds = fds;
    l.ticket.slots = numbers;
    ""
}
fn unlock_all(fds: Vec<i64>) { let mut i: usize = 0; while i < fds.len() { os::unlock(fds[i]); i = i + 1; } }

fn wait_for_slots(l: &mut Lease) -> String {
    let began = os::mono();
    let mut last = began;
    let mut announced = "";
    while true {
        if os::interrupted() != 0 { return "signal"; }
        refresh(&mut *l);
        let mut ahead: i64 = 0;
        let mut running: i64 = 0;
        let mut names: Vec<String> = Vec::new();
        let mut i: usize = 0;
        while i < l.cache.len() {
            if l.cache[i].state == "queued" && os::before(l.cache[i].id.clone(), l.ticket.id.clone()) { ahead = ahead + 1; }
            if l.cache[i].state == "running" { running = running + 1; if names.len() < 4 { names.push(short_name(l.cache[i].project.clone())); } }
            i = i + 1;
        }
        let mut reason = format!("position {} in queue", ahead + 1);
        if ahead == 0 {
            // Memory is only worth reading once slots are free.
            let taken = take_slots(&mut *l);
            if taken != "" && taken != "busy" { return taken; }
            if taken == "" {
                reason = memory_hold(&mut *l, running);
                if reason == "" { return ""; }
                let mut k: usize = 0;
                while k < l.slot_fds.len() { os::unlock(l.slot_fds[k]); k = k + 1; }
                l.slot_fds = Vec::new();
                l.ticket.slots = Vec::new();
            } else { reason = format!("all {} slots busy", l.slots); }
        }
        let now = os::mono();
        if reason != announced || now - last >= 30.0 {
            let since = if reason != announced { "" } else { format!(" [{}s]", (now - began) as i64) };
            let busy = if names.len() == 0 { "" } else { format!(" (running: {})", names.join(", ")) };
            say(l.quiet, format!("waiting: {}{}{}", reason, since, busy));
            announced = reason;
            last = now;
        }
        if expired(&*l) { return format!("wait:gave up after {}s waiting for a build slot", os::general(l.max_wait)); }
        os::sleep_ms(if ahead == 0 { 50 } else { 200 });
    }
    ""
}

/// Wait for the project locks, then for this build's turn and its slots. Same outcomes as take_projects.
pub fn acquire(l: &mut Lease) -> String {
    let began = os::mono();
    let mut why = take_projects(&mut *l);
    if why == "" {
        l.ticket.state = "queued";
        if !save(&mut *l) { why = format!("ticket not written: {}", os::last_error()); }
    }
    if why == "" { why = wait_for_slots(&mut *l); }
    if why == "" {
        l.ticket.state = "running";
        l.ticket.started = os::now();
        if !save(&mut *l) { why = format!("ticket not written: {}", os::last_error()); }
    }
    l.waited = os::mono() - began;
    if why != "" { release(&mut *l); }
    why
}

// ---------------------------------------------------------------- shared builds

/// An identical build that has not started yet, so it will see every change this caller can see. "" when none.
pub fn find_leader(l: &Lease) -> String {
    if l.ticket.coalesce_key == "" { return ""; }
    let alive = tickets::live(l.state.clone());
    let mut i: usize = 0;
    while i < alive.len() {
        let open = alive[i].state == "waiting-project" || alive[i].state == "queued";
        if open && alive[i].coalesce_key == l.ticket.coalesce_key && tickets::valid_id(alive[i].id.clone()) && os::before(alive[i].id.clone(), l.ticket.id.clone()) {
            return alive[i].id.clone();
        }
        i = i + 1;
    }
    ""
}
pub fn follow(l: &mut Lease, leader: String) { l.ticket.state = "following"; l.ticket.leader = leader; let _saved = save(&mut *l); }
/// Never lead others after a leader vanished; it keeps fallbacks simple.
pub fn unfollow(l: &mut Lease) { l.ticket.state = "waiting-project"; l.ticket.leader = ""; l.ticket.coalesce_key = ""; let _saved = save(&mut *l); }
