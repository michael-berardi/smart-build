// `smart-build status` and `smart-build stats`.

fn round1(v: f64) -> String { os::fixed(v, 1) }
fn or_null(text: String) -> String { if text == "" { "null" } else { os::quote(text) } }
fn numbers(v: Vec<i64>) -> String {
    let mut out: Vec<String> = Vec::new();
    let mut i: usize = 0;
    while i < v.len() { out.push(format!("{}", v[i])); i = i + 1; }
    format!("[{}]", out.join(", "))
}
fn rank(state: String) -> i64 { if state == "running" { 0 } else if state == "queued" { 1 } else if state == "waiting-project" { 2 } else { 3 } }

pub fn status(state: String, as_json: bool) -> i32 {
    let alive = tickets::live(state.clone());
    let mut slots: i64 = 0;
    let mut i: usize = 0;
    while i < alive.len() { if alive[i].limit > slots { slots = alive[i].limit; } i = i + 1; }
    if slots == 0 { match cli::env_slots() { Ok(n) => { slots = n; }, Err(why) => { std::io::eprintln(format!("smart-build: {}", why)); return 2; } } }
    let mut floor: i64 = 0;
    match cli::env_floor() { Ok(n) => { floor = n; }, Err(why) => { std::io::eprintln(format!("smart-build: {}", why)); return 2; } }
    let free = os::available_memory();
    let now = os::now();
    let mut rows: Vec<String> = Vec::new();
    let mut queued: i64 = 0;
    let mut used: i64 = 0;
    let mut lines: Vec<String> = Vec::new();
    let mut line_rank: Vec<i64> = Vec::new();
    i = 0;
    while i < alive.len() {
        let running = alive[i].state == "running";
        let since = if running && alive[i].started >= 0.0 { alive[i].started } else { alive[i].created };
        let mut position = "null";
        if alive[i].state == "queued" { queued = queued + 1; position = format!("{}", queued); }
        if running { used = used + alive[i].weight; }
        rows.push(format!("{{\"state\": {}, \"position\": {}, \"pid\": {}, \"project\": {}, \"cwd\": {}, \"command\": {}, \"weight\": {}, \"slots\": {}, \"since\": {}, \"seconds\": {}, \"leader\": {}}}",
            os::quote(alive[i].state.clone()), position, alive[i].pid, os::quote(alive[i].project.clone()), os::quote(alive[i].cwd.clone()),
            os::quote_all(alive[i].command.clone()), alive[i].weight, numbers(alive[i].slots.clone()), os::fixed(since, 6), round1(now - since), or_null(alive[i].leader.clone())));
        let tag = if running { "running" } else if position != "null" { format!("#{}", position) } else if alive[i].state == "following" { "sharing" } else { "project" };
        let line = format!("  {} {}  {} {}  (pid {})", cli::pad_right(tag, 8), cli::pad_left(cli::human(now - since), 7),
            cli::pad_right(queue::short_name(alive[i].project.clone()), 24), tickets::preview(alive[i].command.clone(), 60), alive[i].pid);
        let r = rank(alive[i].state.clone());
        lines.push(line.clone()); line_rank.push(r);
        let mut k = lines.len() - 1;
        while k > 0 && line_rank[k - 1] > r { lines.set(k, lines[k - 1].clone()); line_rank.set(k, line_rank[k - 1]); k = k - 1; }
        lines.set(k, line); line_rank.set(k, r);
        i = i + 1;
    }
    if as_json {
        let memory = if free < 0 { "null" } else { format!("{}", free) };
        let doc = format!("{{\"version\": {}, \"stateDir\": {}, \"slots\": {}, \"cpus\": {}, \"memoryAvailable\": {}, \"memoryFloor\": {}, \"builds\": [{}]}}",
            os::quote(cli::version()), os::quote(state), slots, os::cpus(), memory, floor, rows.join(", "));
        println!("{}", std::json::stringify_pretty(std::json::parse(doc).unwrap()));
        return 0;
    }
    let memory = if free < 0 { "" } else { format!(", {} GiB memory free", queue::gib(free)) };
    println!("{} of {} slots busy, {} queued{}", used, slots, queued, memory);
    i = 0;
    while i < lines.len() { println!("{}", lines[i]); i = i + 1; }
    0
}

fn number(o: &Json, k: String) -> f64 {
    if !o.has(k.clone()) { return 0.0; }
    let v = o.get(k);
    if v.is_int() || v.is_float() { return v.as_f64(); }
    0.0
}

pub fn stats(state: String, as_json: bool, since: f64) -> i32 {
    let cutoff = if since >= 0.0 { os::now() - since } else { 0.0 };
    let mut builds: i64 = 0;
    let mut failed: i64 = 0;
    let mut shared: i64 = 0;
    let mut total = 0.0;
    let mut waits: Vec<f64> = Vec::new();
    let mut names: Vec<String> = Vec::new();
    let mut spent: Vec<f64> = Vec::new();
    let files = ["events.1.jsonl", "events.jsonl"];
    let mut f: usize = 0;
    while f < files.len() {
        let raw = std::fs::read_to_string(format!("{}/{}", state, files[f]));
        let lines = if raw.is_ok() { raw.unwrap().split("\n") } else { "".split("\n") };
        let mut i: usize = 0;
        while i < lines.len() {
            let parsed = std::json::parse(os::json_readable(lines[i].clone()));
            i = i + 1;
            if parsed.is_ok() {
                let e: Json = parsed.unwrap();
                let finished = e.is_object() && e.has("event") && e.get("event").is_str() && e.get("event").as_str() == "finished";
                if finished && !e.has("dry_run") && number(&e, "time") >= cutoff {
                    builds = builds + 1;
                    if number(&e, "exit") != 0.0 { failed = failed + 1; }
                    if e.has("shared_with") { shared = shared + 1; }
                    let w = number(&e, "waited");
                    total = total + w;
                    if w >= 1.0 {
                        waits.push(w);
                        let mut k = waits.len() - 1;
                        while k > 0 && waits[k - 1] > w { waits.set(k, waits[k - 1]); k = k - 1; }
                        waits.set(k, w);
                    }
                    let name = if e.has("project") && e.get("project").is_str() { e.get("project").as_str() } else { "?" };
                    let mut at: usize = 0;
                    while at < names.len() && names[at] != name { at = at + 1; }
                    if at == names.len() { names.push(name); spent.push(0.0); }
                    spent.set(at, spent[at] + number(&e, "duration"));
                }
            }
        }
        f = f + 1;
    }
    let n = waits.len();
    let mut median = 0.0;
    let mut p90 = 0.0;
    if n > 0 {
        median = if n % 2 == 1 { waits[n / 2] } else { (waits[n / 2 - 1] + waits[n / 2]) / 2.0 };
        // Every wait counts toward p90's rank here, as in earlier versions: the list holds waits of a second or more.
        let at = n * 9 / 10;
        p90 = waits[if at < n { at } else { n - 1 }];
    }
    let mut rows: Vec<String> = Vec::new();
    let mut shown: Vec<String> = Vec::new();
    while rows.len() < 5 && rows.len() < names.len() {
        let mut best: usize = 0;
        let mut i: usize = 0;
        while i < names.len() { if spent[i] > spent[best] { best = i; } i = i + 1; }
        rows.push(format!("[{}, {}]", os::quote(names[best].clone()), os::fixed(spent[best], 3)));
        let short = queue::short_name(names[best].clone());
        let label = if names[best].contains("/") { format!("{}  ({})", short, names[best]) } else { names[best].clone() };
        shown.push(format!("  {}  {}", cli::pad_left(cli::human(spent[best]), 8), label));
        spent.set(best, -1.0);
    }
    if as_json {
        let doc = format!("{{\"builds\": {}, \"failed\": {}, \"shared\": {}, \"waited\": {}, \"waitMedian\": {}, \"waitP90\": {}, \"waitTotal\": {}, \"busiest\": [{}]}}",
            builds, failed, shared, n, os::fixed(median, 3), os::fixed(p90, 3), os::fixed(total, 3), rows.join(", "));
        println!("{}", std::json::stringify_pretty(std::json::parse(doc).unwrap()));
        return 0;
    }
    println!("{} builds, {} failed, {} shared with an identical build", builds, failed, shared);
    if n > 0 { println!("{} waited for a turn: median {}, p90 {}, {} in total", n, cli::human(median), cli::human(p90), cli::human(total)); }
    else { println!("none waited for a turn"); }
    let mut i: usize = 0;
    while i < shown.len() { println!("{}", shown[i]); i = i + 1; }
    0
}
