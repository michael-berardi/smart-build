// smart-build — run heavy builds one fair turn at a time across the whole machine.

mod os;
mod tickets;
mod queue;
mod cli;
mod report;
mod updates;

fn complain(why: String) { os::note(format!("smart-build: {}", why)); }

/// Build tools have their own telemetry: off unless the caller chose otherwise. Smart Build never calls home.
fn quiet_telemetry() {
    let names = ["DO_NOT_TRACK", "NEXT_TELEMETRY_DISABLED", "ASTRO_TELEMETRY_DISABLED", "HF_HUB_DISABLE_TELEMETRY", "HOMEBREW_NO_ANALYTICS"];
    let mut i: usize = 0;
    while i < names.len() { os::setenv(names[i], "1", false); i = i + 1; }
}

fn push_command(command: Vec<String>) { let mut i: usize = 0; while i < command.len() { os::push_arg(command[i].clone()); i = i + 1; } }

/// End the way a shell expects: by the signal that interrupted us, or by SIGINT when Ctrl-C ended the command.
fn finish(code: i64) -> i32 {
    if os::out_signal() != 0 { os::die_by(os::out_signal()); }
    if os::out_child_signal() == 2 && !os::out_timed_out() { os::die_by(2); }
    code as i32
}

/// The ticket of the smart-build run this process is part of, while that run is alive.
fn inside(state: String) -> bool {
    let id = os::env("SMART_BUILD_TICKET");
    if id == "" || !tickets::valid_id(id.clone()) { return false; }
    let resolved = os::env("SMART_BUILD_STATE_DIR_RESOLVED");
    if resolved != "" && resolved != state { return false; }
    os::is_locked(format!("{}/tickets/{}.lock", state, id))
}

/// Wait for an identical build that was queued first, replaying its output. -1 means run it ourselves,
/// -2 a signal, -3 --max-wait ran out.
fn share_result(l: &mut Lease, first: String, timeout: f64) -> i64 {
    let mut leader = first;
    let mut pid: i64 = 0;
    match tickets::read(l.state.clone(), leader.clone()) { Some(t) => { let seen: Ticket = t; pid = seen.pid; }, None => {} }
    queue::follow(&mut *l, leader.clone());
    queue::say(l.quiet, format!("an identical build is already queued (pid {}); sharing its result", pid));
    queue::event(l.state.clone(), "following", format!("\"ticket\": {}, \"leader\": {}", os::quote(l.ticket.id.clone()), os::quote(leader.clone())));
    let mut out: i64 = 0;
    let mut err: i64 = 0;
    let mut started = -1.0;
    let mut checked = 0.0;
    while true {
        if os::interrupted() != 0 { return -2; }
        let result = queue::run_result(l.state.clone(), leader.clone());
        let out_path = queue::run_path(l.state.clone(), leader.clone(), "out");
        let err_path = queue::run_path(l.state.clone(), leader.clone(), "err");
        let before = out + err;
        if result >= 0 || std::fs::exists(out_path.clone()) {
            if started < 0.0 { started = os::mono(); }
            let a = os::replay(out_path, out, 1); if a >= 0 { out = a; }
            let b = os::replay(err_path, err, 2); if b >= 0 { err = b; }
        }
        // A reader that is slow or paused gets the rest of the output before this ends.
        let all_shown = std::fs::file_size(queue::run_path(l.state.clone(), leader.clone(), "out")) <= out && std::fs::file_size(queue::run_path(l.state.clone(), leader.clone(), "err")) <= err;
        if result >= 0 && all_shown {
            queue::event(l.state.clone(), "finished", format!("\"ticket\": {}, \"project\": {}, \"exit\": {}, \"duration\": 0, \"waited\": {}, \"shared_with\": {}",
                os::quote(l.ticket.id.clone()), os::quote(l.keys.label.clone()), result, os::fixed(os::now() - l.ticket.created, 3), os::quote(leader)));
            return result;
        }
        if os::mono() - checked >= 0.5 {
            checked = os::mono();
            if !os::is_locked(format!("{}/tickets/{}.lock", l.state, leader)) {
                if queue::run_result(l.state.clone(), leader.clone()) < 0 {
                    if out + err == 0 { queue::say(l.quiet, "the build being shared stopped without a result; running it here instead"); }
                    else {
                        let told = os::note_until("smart-build: the build being shared stopped without a result; the output so far is incomplete, and starts again from here",
                            if timeout >= 0.0 { started + timeout } else { -1.0 });
                        if told == 2 { return -2; }
                        if told == 1 { return 124; }
                    }
                    queue::unfollow(&mut *l);
                    return -1;
                }
            } else if out == 0 && err == 0 {
                // The build we joined joined another one first: share that one's result instead.
                match tickets::read(l.state.clone(), leader.clone()) {
                    Some(t) => {
                        let current: Ticket = t;
                        if current.state == "following" && tickets::valid_id(current.leader.clone()) { leader = current.leader.clone(); queue::follow(&mut *l, leader.clone()); }
                    },
                    None => {}
                }
            }
        }
        if started < 0.0 { if l.deadline >= 0.0 && os::mono() >= l.deadline { return -3; } }
        else if timeout >= 0.0 && os::mono() - started >= timeout {
            complain(format!("timed out after {}s waiting for the shared build", os::general(timeout)));
            return 124;
        }
        if out + err == before { os::sleep_ms(100); }
    }
    -1
}

fn abandoned(l: &mut Lease) -> i32 {
    let id = l.ticket.id.clone();
    queue::release(&mut *l);
    queue::event(l.state.clone(), "abandoned", format!("\"ticket\": {}, \"signal\": {}", os::quote(id), os::interrupted()));
    os::die_by(os::interrupted());
    1
}

fn child_environment(l: &Lease, jobs: String, set_pwd: bool) {
    quiet_telemetry();
    if set_pwd { os::setenv("PWD", l.keys.cwd.clone(), true); }
    let mut share = os::cpus() * l.weight / l.slots;
    if share < 1 { share = 1; }
    os::setenv("SMART_BUILD", "1", true);
    os::setenv("SMART_BUILD_TICKET", l.ticket.id.clone(), true);
    os::setenv("SMART_BUILD_STATE_DIR_RESOLVED", l.state.clone(), true);
    os::setenv("SMART_BUILD_CPU_SHARE", format!("{}", share), true);
    if jobs != "off" {
        let count = if jobs == "auto" { format!("{}", share) } else { format!("{}", cli::positive(jobs)) };
        os::setenv("CARGO_BUILD_JOBS", count.clone(), false);
        os::setenv("CMAKE_BUILD_PARALLEL_LEVEL", count.clone(), false);
        os::setenv("GOFLAGS", format!("-p={}", count), false);
    }
}

fn build(o: &Options) -> i32 {
    let state = queue::default_state();
    let refused = queue::prepare(state.clone());
    if refused != "" { complain(refused); return 2; }
    let mut keys = Keys { cwd: "", label: "", explicit: "", keys: Vec::new() };
    match queue::resolve(o.cwd.clone(), o.project.clone()) { Ok(k) => { keys = k; }, Err(why) => { complain(why); return 2; } }
    let mut slots = o.slots;
    if slots == 0 { match cli::env_slots() { Ok(n) => { slots = n; }, Err(why) => { complain(why); return 2; } } }
    let mut floor = o.floor;
    if floor < 0 { match cli::env_floor() { Ok(n) => { floor = n; }, Err(why) => { complain(why); return 2; } } }

    if inside(state.clone()) {  // a build script calling smart-build again: its turn covers this one
        queue::say(o.quiet, "already inside a smart-build run; running without queueing again");
        if o.dry_run { return 0; }
        quiet_telemetry();
        if o.cwd != "" { os::setenv("PWD", keys.cwd.clone(), true); }
        push_command(o.command.clone());
        let _ran = os::run(keys.cwd.clone(), o.timeout, o.grace, "", "");
        return finish(os::out_exit());
    }

    os::catch_signals();
    let mut weight = o.weight;
    if weight > slots { queue::say(o.quiet, format!("weight {} is more than the {} slots; using {}", weight, slots, slots)); weight = slots; }
    let deadline = if o.max_wait >= 0.0 { os::mono() + o.max_wait } else { -1.0 };
    let ticket = Ticket { id: "", pid: 0, created: 0.0, state: "", project: keys.label.clone(), cwd: keys.cwd.clone(), command: Vec::new(), weight: weight, limit: slots,
        slots: Vec::new(), started: -1.0, coalesce_key: "", leader: "", keys: keys.keys.clone() };
    let mut l = Lease { state: state.clone(), keys: keys, slots: slots, weight: weight, floor: floor, quiet: o.quiet, max_wait: o.max_wait, deadline: deadline, waited: 0.0,
        ticket: ticket, ticket_fd: -1, project_fds: Vec::new(), slot_fds: Vec::new(), cache: Vec::new(), seen: -1, read_at: 0, scanned: 0.0, memory_at: -1.0, memory: -1 };
    let mut why = queue::open_ticket(&mut l, o.command.clone(), o.coalesce);
    if os::interrupted() != 0 { return abandoned(&mut l); }
    if why != "" { complain(why); return 2; }
    let id = l.ticket.id.clone();
    let label = os::quote(l.keys.label.clone());
    queue::event(state.clone(), "queued", format!("\"ticket\": {}, \"project\": {}, \"cwd\": {}, \"command\": {}, \"weight\": {}",
        os::quote(id.clone()), label, os::quote(l.keys.cwd.clone()), os::quote(tickets::preview(l.ticket.command.clone(), 200)), weight));
    queue::prune_runs(state.clone());

    let leader = queue::find_leader(&l);
    if leader != "" {
        let shared = share_result(&mut l, leader, o.timeout);
        if shared == -2 { return abandoned(&mut l); }
        if shared == -3 { queue::release(&mut l); complain(format!("gave up after {}s waiting for the shared build to start", os::general(o.max_wait))); return 75; }
        if shared >= 0 { queue::release(&mut l); return shared as i32; }
    }
    why = queue::acquire(&mut l);
    if why == "signal" { return abandoned(&mut l); }
    if why.starts_with("wait:") { complain(why.slice(5, why.len())); return 75; }
    if why != "" { complain(why); return 2; }

    let mut held: Vec<String> = Vec::new();
    let mut zero_based: Vec<String> = Vec::new();
    let mut i: usize = 0;
    while i < l.ticket.slots.len() { held.push(format!("{}", l.ticket.slots[i] + 1)); zero_based.push(format!("{}", l.ticket.slots[i])); i = i + 1; }
    let waited = os::fixed(l.waited, 3);
    if l.waited >= 1.0 { queue::say(o.quiet, format!("starting after {} (slot {} of {})", cli::human(l.waited), held.join(", "), slots)); }
    queue::event(state.clone(), "started", format!("\"ticket\": {}, \"project\": {}, \"waited\": {}, \"slots\": [{}]", os::quote(id.clone()), label, waited, zero_based.join(", ")));
    if o.dry_run {
        queue::say(o.quiet, format!("dry run: would run {} in {} (slot {} of {})", cli::shell(o.command.clone()), l.keys.cwd, held.join(", "), slots));
        queue::event(state, "finished", format!("\"ticket\": {}, \"project\": {}, \"exit\": 0, \"duration\": 0, \"waited\": {}, \"dry_run\": true", os::quote(id), label, waited));
        queue::release(&mut l);
        return 0;
    }
    child_environment(&l, o.jobs.clone(), o.cwd != "");
    push_command(o.command.clone());
    let sharing = l.ticket.coalesce_key != "";
    let out_log = if sharing { queue::run_path(state.clone(), id.clone(), "out") } else { "" };
    let err_log = if sharing { queue::run_path(state.clone(), id.clone(), "err") } else { "" };
    let began = os::mono();
    let _ran = os::run(l.keys.cwd.clone(), o.timeout, o.grace, out_log, err_log);
    let code = os::out_exit();
    let signal = if os::out_signal() != 0 { format!("{}", os::out_signal()) } else { "null" };
    if sharing && signal == "null" && !os::out_timed_out() && !os::out_log_failed() {
        // A build its own caller interrupted or timed out says nothing about the build, and one whose output could not be
        // kept has nothing to share; followers run it again.
        let _wrote = os::write_private(queue::run_path(state.clone(), id.clone(), "result"), format!("{{\"exit\": {}, \"time\": {}}}", code, os::fixed(os::now(), 3)));
    }
    queue::event(state, "finished", format!("\"ticket\": {}, \"project\": {}, \"exit\": {}, \"duration\": {}, \"waited\": {}, \"timed_out\": {}, \"signal\": {}",
        os::quote(id), label, code, os::fixed(os::out_duration(), 3), waited, os::out_timed_out(), signal));
    queue::release(&mut l);
    updates::settle();  // this version has run a build: the installer's rollback copy can go
    // The next build already has the turn. The time limit covers a reader that does not take the rest of the output, too.
    let over = os::out_timed_out() || os::out_signal() != 0;
    let shown = os::show_rest(if over { os::mono() + 0.5 } else if o.timeout >= 0.0 { began + o.timeout } else { -1.0 });
    if shown == 2 { os::die_by(os::interrupted()); }
    if shown == 1 && !over {
        complain(format!("timed out after {}s waiting for the output to be read; the command ended with exit status {}", os::general(o.timeout), code));
        return 124;
    }
    finish(code)
}

fn report_command(kind: String, rest: Vec<String>) -> i32 {
    let mut as_json = false;
    let mut since = -1.0;
    let mut i: usize = 0;
    while i < rest.len() {
        let mut value = String::new();
        let eq = rest[i].find("=");
        let name = cli::report_option(kind.clone(), if eq >= 0 { rest[i].slice(0, eq as usize) } else { rest[i].clone() });
        if name != "" && name != "--since" && eq >= 0 { complain(format!("{}: argument {}: ignored explicit argument", kind, name)); return 2; }
        if name == "--json" { as_json = true; }
        else if name == "--help" { print!("{}", cli::command_help(kind)); return 0; }
        else if name == "--since" {
            if eq < 0 {
                i = i + 1;
                if i >= rest.len() { complain(format!("{}: argument --since: expected one argument", kind)); return 2; }
                value = rest[i].clone();
            } else { value = rest[i].slice((eq as usize) + 1, rest[i].len()); }
            since = cli::duration(value.clone());
            if since < 0.0 { complain(format!("{}: argument --since: {}", kind, cli::not_duration(value))); return 2; }
        }
        else { complain(format!("{}: unrecognized arguments: {}", kind, rest[i])); return 2; }
        i = i + 1;
    }
    let state = queue::default_state();
    let refused = queue::prepare(state.clone());
    if refused != "" { complain(refused); return 2; }
    if kind == "status" {
        let code = report::status(state, as_json);
        if code == 0 && !as_json { updates::settle(); updates::after_command(); }
        return code;
    }
    report::stats(state, as_json, since)
}

fn main() {
    os::begin();
    let all = std::env::args();
    let mut argv: Vec<String> = Vec::new();
    let mut i: usize = 1;
    while i < all.len() { argv.push(all[i].clone()); i = i + 1; }
    if argv.len() == 1 && argv[0] == "__update-check" { updates::worker(); std::process::exit(0); }
    if argv.len() > 0 && argv[0] == "update" {
        let mut words: Vec<String> = Vec::new();
        i = 1;
        while i < argv.len() { words.push(argv[i].clone()); i = i + 1; }
        std::process::exit(updates::command(words));
    }
    if argv.len() > 0 && (argv[0] == "status" || argv[0] == "stats") {
        let kind = argv[0].clone();
        let mut rest: Vec<String> = Vec::new();
        i = 1;
        while i < argv.len() { rest.push(argv[i].clone()); i = i + 1; }
        std::process::exit(report_command(kind, rest));
    }
    let parsed = cli::parse_options(argv);
    if parsed.is_err() {
        std::io::eprintln(cli::usage());
        std::io::eprintln(format!("smart-build: error: {}", parsed.unwrap_err()));
        std::process::exit(2);
    }
    let o: Options = parsed.unwrap();
    if o.show_help { print!("{}", cli::help()); std::process::exit(0); }
    if o.show_version { println!("smart-build {}", cli::version()); std::io::flush(); updates::after_command(); std::process::exit(0); }
    if o.command.len() == 0 { std::io::eprintln(cli::usage()); complain("no command given"); std::process::exit(2); }
    std::process::exit(build(&o));
}

#[test]
fn test_ticket_round_trip_and_redaction() {
    let raw = "{\"id\": \"00000000000000000007-42-abc123\", \"pid\": 42, \"created\": 1797885849.123456, \"state\": \"queued\", \"project\": \"/p\", \"cwd\": \"/p\", \"command\": [\"make\", \"\\u00e9\"], \"weight\": 2, \"limit\": 4, \"slots\": [0, 1], \"started\": null, \"coalesce_key\": null, \"leader\": null, \"keys\": [\"dir:/p\"], \"note\": \"\"}";
    let t: Ticket = tickets::decode(raw).unwrap();
    assert_eq!(tickets::encode(&t), raw);
    let mut c: Vec<String> = Vec::new();
    c.push("deploy"); c.push("--api-token"); c.push("abc"); c.push("GITHUB_TOKEN=xyz"); c.push("https://me:pw@host/x"); c.push("--fast"); c.push("http://:p@ss@host");
    assert_eq!(tickets::redact(c).join(" "), "deploy --api-token *** GITHUB_TOKEN=*** https://me:***@host/x --fast http://:***@host");
}

#[test]
fn test_ticket_ids_are_checked_before_they_become_paths() {
    assert!(tickets::valid_id("00000000000000000007-42-abc123"));
    assert!(!tickets::valid_id("../../etc/passwd"));
    assert!(!tickets::valid_id("00000000000000000007-42-abc12"));
    assert!(!tickets::valid_id("00000000000000000007-42-ABC123"));
    assert!(!tickets::valid_id("0000000000000000000/-42-abc123"));
    assert!(!tickets::valid_id(""));
}

#[test]
fn test_durations_and_sizes() {
    assert!(cli::duration("90") == 90.0 && cli::duration("30m") == 1800.0 && cli::duration("2h") == 7200.0);
    assert!(cli::duration("") < 0.0 && cli::duration("5x") < 0.0 && cli::duration("-1") < 0.0);
    assert!(cli::size("512M") == 536870912 && cli::size("4GiB") == 4294967296 && cli::size("0") == 0 && cli::size("4Q") == -1);
}
