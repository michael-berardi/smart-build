// Tickets: one locked file plus a JSON record per live invocation. The record's fields and spelling are the ones
// Smart Build 0.4 and earlier wrote, so both versions can share one queue while a machine is being updated.

pub struct Ticket {
    id: String, pid: i64, created: f64, state: String, project: String, cwd: String, command: Vec<String>,
    weight: i64, limit: i64, slots: Vec<i64>, started: f64, coalesce_key: String, leader: String, keys: Vec<String>,
}

pub fn optional(text: String) -> String { if text == "" { return "null"; } os::quote(text) }

pub fn encode(t: &Ticket) -> String {
    let mut slots: Vec<String> = Vec::new();
    let mut i: usize = 0;
    while i < t.slots.len() { slots.push(format!("{}", t.slots[i])); i = i + 1; }
    let started = if t.started < 0.0 { "null" } else { os::fixed(t.started, 6) };
    let head = format!("{{\"id\": {}, \"pid\": {}, \"created\": {}, \"state\": {}, \"project\": {}, \"cwd\": {}, \"command\": {}",
        os::quote(t.id.clone()), t.pid, os::fixed(t.created, 6), os::quote(t.state.clone()), os::quote(t.project.clone()),
        os::quote(t.cwd.clone()), os::quote_all(t.command.clone()));
    format!("{}, \"weight\": {}, \"limit\": {}, \"slots\": [{}], \"started\": {}, \"coalesce_key\": {}, \"leader\": {}, \"keys\": {}, \"note\": \"\"}}",
        head, t.weight, t.limit, slots.join(", "), started, optional(t.coalesce_key.clone()), optional(t.leader.clone()),
        os::quote_all(t.keys.clone()))
}

pub fn text(o: &Json, k: String) -> String {
    if !o.has(k.clone()) { return ""; }
    let v = o.get(k);
    if v.is_str() { return v.as_str(); }
    ""
}
fn whole(o: &Json, k: String) -> i64 {
    if !o.has(k.clone()) { return 0; }
    let v = o.get(k);
    if v.is_int() { return v.as_i64(); }
    0
}
pub fn real(o: &Json, k: String, missing: f64) -> f64 {
    if !o.has(k.clone()) { return missing; }
    let v = o.get(k);
    if v.is_int() || v.is_float() { return v.as_f64(); }
    missing
}
fn texts(o: &Json, k: String) -> Vec<String> {
    let mut out: Vec<String> = Vec::new();
    if !o.has(k.clone()) { return out; }
    let v = o.get(k);
    if !v.is_array() { return out; }
    let mut i: usize = 0;
    while i < v.len() { let item = v.at(i); if item.is_str() { out.push(item.as_str()); } i = i + 1; }
    out
}

pub fn decode(raw: String) -> Option<Ticket> {
    let parsed = std::json::parse(os::json_readable(raw));
    if !parsed.is_ok() { return None; }
    let o: Json = parsed.unwrap();
    if !o.is_object() || text(&o, "id") == "" { return None; }
    let mut slots: Vec<i64> = Vec::new();
    if o.has("slots") {
        let v = o.get("slots");
        let mut i: usize = 0;
        while v.is_array() && i < v.len() { let item = v.at(i); if item.is_int() { slots.push(item.as_i64()); } i = i + 1; }
    }
    Some(Ticket {
        id: text(&o, "id"), pid: whole(&o, "pid"), created: real(&o, "created", 0.0), state: text(&o, "state"),
        project: text(&o, "project"), cwd: text(&o, "cwd"), command: texts(&o, "command"), weight: whole(&o, "weight"),
        limit: whole(&o, "limit"), slots: slots, started: real(&o, "started", -1.0), coalesce_key: text(&o, "coalesce_key"),
        leader: text(&o, "leader"), keys: texts(&o, "keys"),
    })
}

/// 20 digits, a pid and six hex digits: the only names that are ever turned back into a path.
pub fn valid_id(id: String) -> bool {
    let parts = id.split("-");
    if parts.len() != 3 || parts[0].len() != 20 || parts[1].len() == 0 || parts[2].len() != 6 { return false; }
    only(parts[0].clone(), "0123456789") && only(parts[1].clone(), "0123456789") && only(parts[2].clone(), "0123456789abcdef")
}
fn only(text: String, allowed: String) -> bool {
    let mut i: usize = 0;
    while i < text.len() { if !allowed.contains(text.slice(i, i + 1)) { return false; } i = i + 1; }
    true
}

pub fn read(state: String, id: String) -> Option<Ticket> {
    if !valid_id(id.clone()) { return None; }
    let raw = std::fs::read_to_string(format!("{}/tickets/{}.json", state, id));
    if raw.is_err() { return None; }
    decode(raw.unwrap())
}

/// Remove a dead owner's ticket while holding its lock, so one being created right now is never touched.
fn reap(base: String) {
    let fd = os::try_lock(format!("{}.lock", base));
    if fd < 0 { return; }
    os::unlink(format!("{}.json", base));
    os::unlink(format!("{}.lock", base));
    os::unlock(fd);
}

/// Every ticket whose owner is alive, oldest first.
pub fn live(state: String) -> Vec<Ticket> {
    let mut out: Vec<Ticket> = Vec::new();
    let folder = format!("{}/tickets", state);
    let listed = std::fs::read_dir(folder.clone());
    if listed.is_err() { return out; }
    let names = listed.unwrap();
    let mut ids: Vec<String> = Vec::new();
    let mut i: usize = 0;
    while i < names.len() {
        let name = std::path::file_name(names[i].clone());
        if name.ends_with(".json") && !name.starts_with(".") {
            let id = name.slice(0, name.len() - 5);
            ids.push(id.clone());
            let mut k = ids.len() - 1;  // insertion sort: ids are nearly sorted and few
            while k > 0 && os::before(id.clone(), ids[k - 1].clone()) { ids.set(k, ids[k - 1].clone()); k = k - 1; }
            ids.set(k, id);
        }
        i = i + 1;
    }
    i = 0;
    while i < ids.len() {
        let base = format!("{}/{}", folder, ids[i]);
        if !os::is_locked(format!("{}.lock", base)) { reap(base); }
        else {
            let raw = std::fs::read_to_string(format!("{}.json", base));
            if raw.is_ok() { match decode(raw.unwrap()) { Some(t) => { out.push(t); }, None => {} } }
        }
        i = i + 1;
    }
    out
}

pub fn preview(command: Vec<String>, width: i64) -> String { os::clip(command.join(" "), width) }

fn secret_option(arg: String) -> bool {
    std::regex::is_match("^--?[^=]*(token|secret|password|passwd|api-key|api_key|apikey|auth|credential)", arg.to_lower())
}
fn secret_name(name: String) -> bool {
    std::regex::is_match("(^|_)(api_key|apikey|token|secret|password|passwd|auth|credential)(_|$)", name.to_lower())
}
/// Every user:password@ after "://" keeps the user and loses the password.
fn hide_url_password(arg: String) -> String {
    let mut out = String::new();
    let mut rest = arg;
    while true {
        let at_scheme = rest.find("://");
        if at_scheme < 0 { break; }
        let start = (at_scheme as usize) + 3;
        out.push_str(rest.slice(0, start));
        rest = rest.slice(start, rest.len());
        let user = until(rest.clone(), ":/@");
        if user == rest.len() || rest.slice(user, user + 1) != ":" { continue; }
        let after = rest.slice(user + 1, rest.len());
        // The host starts after the last "@": a password may have one itself.
        let part = after.slice(0, until(after.clone(), "/?#"));
        let pieces = part.split("@");
        if pieces.len() < 2 { continue; }
        let password = part.len() - pieces[pieces.len() - 1].len() - 1;
        out.push_str(format!("{}:***", rest.slice(0, user)));
        rest = after.slice(password, after.len());
    }
    format!("{}{}", out, rest)
}
/// How many bytes come before the first of `stops` or white space.
fn until(text: String, stops: String) -> usize {
    let mut i: usize = 0;
    while i < text.len() && !stops.contains(text.slice(i, i + 1)) && !" \t\n\r".contains(text.slice(i, i + 1)) { i = i + 1; }
    i
}

/// Mask arguments that look like secrets before anything is written to disk; the command itself gets the originals.
pub fn redact(command: Vec<String>) -> Vec<String> {
    let mut out: Vec<String> = Vec::new();
    let mut hide_next = false;
    let mut i: usize = 0;
    while i < command.len() {
        let arg = command[i].clone();
        let eq = arg.find("=");
        let name = if eq >= 0 { arg.slice(0, eq as usize) } else { arg.clone() };
        let mut shown = arg.clone();
        let value = hide_next && !arg.starts_with("-");  // another option is not the previous one's value
        hide_next = false;
        if value { shown = "***"; }
        else if eq >= 0 && secret_name(name.clone()) { shown = format!("{}=***", name); }
        else if secret_option(name.clone()) {
            if eq >= 0 { shown = format!("{}=***", name); } else { hide_next = true; }
        }
        out.push(hide_url_password(shown));
        i = i + 1;
    }
    out
}
