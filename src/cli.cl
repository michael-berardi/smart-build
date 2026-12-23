// Command line values: durations, sizes, options and the text shown to people.

pub fn version() -> String { "1.0.2" }

pub fn usage() -> String {
    "usage: smart-build [options] [--] command [args...]\n       smart-build status [--json]\n       smart-build stats [--since DURATION] [--json]\n       smart-build update [--check | --skip | --auto on|off|status | --checks on|off | --rollback]"
}
pub fn help() -> String {
    format!("{}\n\n{}\n\n{}\n{}\n{}\n", usage(),
        "Run heavy builds one fair turn at a time across the whole machine: a few at once, one per project, first come first served, and never left running when interrupted.",
        "options:\n  -h, --help            show this help message and exit\n  --version             show the version and exit\n  --project NAME        extra name to serialize on (the Git work tree and directory always are)\n  --cwd DIR             directory to run the command in (default: the current one)\n  --slots N             builds that may run at once machine-wide (default: auto)\n  --weight N            slots this build takes (default 1)\n  --jobs auto|N|off     set CARGO_BUILD_JOBS, CMAKE_BUILD_PARALLEL_LEVEL and GOFLAGS -p for the command when unset (auto = its CPU share)\n  --memory-floor SIZE   hold a build while less memory than this is free and another build is running (default: auto, 0 = off)\n  --coalesce            if an identical build is already waiting, wait for it and share its output and exit status",
        "  --timeout DURATION    stop the command after this long; exit 124\n  --max-wait DURATION   give up (exit 75) if the build has not started by then\n  --no-wait             same as --max-wait 0\n  --grace DURATION      time between SIGTERM and SIGKILL when stopping a command (default 10s)\n  --dry-run             wait for a turn, report it, and exit without running\n  -q, --quiet           only print errors\n",
        "environment:\n  SMART_BUILD_SLOTS          default for --slots\n  SMART_BUILD_MEMORY_FLOOR   default for --memory-floor\n  SMART_BUILD_COALESCE=1     turn on --coalesce\n  SMART_BUILD_STATE_DIR      state directory (default $XDG_STATE_HOME/smart-build or ~/.local/state/smart-build)\n  SMART_BUILD_NO_UPDATE_CHECK=1  no daily release check or update notice\n\nexit status: the command's own; 124 timed out; 75 no turn within --max-wait; 2 refused (the message says why);\n126/127 the command could not be run; 128+N interrupted by signal N; `update --check` uses 10 for an update.")
}

pub fn command_help(command: String) -> String {
    if command == "status" { return "usage: smart-build status [--json]\n\nWhat runs and what waits, right now.\n\noptions:\n  -h, --help            show this help message and exit\n  --json                machine-readable output\n"; }
    if command == "stats" { return "usage: smart-build stats [--since DURATION] [--json]\n\nHow long builds took and waited.\n\noptions:\n  -h, --help            show this help message and exit\n  --json                machine-readable output\n  --since DURATION      only builds that finished this recently (e.g. 24h)\n"; }
    "usage: smart-build update [--check | --skip | --auto on|off|status | --checks on|off | --rollback]\n\nInstall the latest release, or one of these:\n\noptions:\n  -h, --help            show this help message and exit\n  --check               report the latest release; exit 0 current, 10 available, 1 failed\n  --skip                hide this version's notice until a newer release\n  --rollback            restore the previous install (installer installs only)\n  --auto on|off|status  turn automatic updates on or off, or report them\n  --checks on|off       turn the daily check and its notice on or off\n"
}

/// "12.5" read as a number and the unit after it, or an error for anything else.
fn number_and_unit(raw: String) -> Option<f64> {
    if !std::regex::is_match("^[0-9]+(\\.[0-9]+)?$", raw.clone()) { return None; }
    raw.parse_f64()
}
fn split_unit(raw: String) -> usize {
    let bytes = raw.as_bytes();
    let mut i: usize = 0;
    while i < bytes.len() && ((bytes[i] as i64 >= 48 && bytes[i] as i64 <= 57) || bytes[i] as i64 == 46) { i = i + 1; }
    i
}

/// Seconds, or -1 for text that is not a duration.
pub fn duration(raw: String) -> f64 {
    let t = raw.trim();
    let at = split_unit(t.clone());
    let unit = t.slice(at, t.len()).trim();
    let n: f64 = number_and_unit(t.slice(0, at)).unwrap_or(-1.0);
    if n < 0.0 { return -1.0; }
    if unit == "ms" { return n * 0.001; }
    if unit == "" || unit == "s" { return n; }
    if unit == "m" { return n * 60.0; }
    if unit == "h" { return n * 3600.0; }
    -1.0
}
/// Bytes, or -1 for text that is not a size.
pub fn size(raw: String) -> i64 {
    let t = raw.trim();
    let at = split_unit(t.clone());
    let unit = t.slice(at, t.len()).trim().to_lower();
    let n: f64 = number_and_unit(t.slice(0, at)).unwrap_or(-1.0);
    if n < 0.0 { return -1; }
    let units = ["b", "k", "m", "g", "t"];
    if unit == "" { return n as i64; }
    let mut scale = 1.0;
    let mut i: usize = 0;
    while i < units.len() {
        if unit == units[i] || (i > 0 && (unit == format!("{}b", units[i]) || unit == format!("{}i", units[i]) || unit == format!("{}ib", units[i]))) { return (n * scale) as i64; }
        scale = scale * 1024.0;
        i = i + 1;
    }
    -1
}
/// A whole number of 1 or more, or -1. As in 0.x also with a "+", zeros in front, or a "_" between digits.
pub fn positive(raw: String) -> i64 {
    let given = raw.trim();
    if !std::regex::is_match("^\\+?[0-9]+(_[0-9]+)*$", given.clone()) { return -1; }
    let mut t = given.replace("+", "").replace("_", "");
    while t.len() > 1 && t.starts_with("0") { t = t.slice(1, t.len()); }
    if t.len() > 15 { return -1; }
    let n: i64 = t.parse_i64().unwrap_or(-1);
    if n < 1 { return -1; }
    n
}
pub fn human(seconds: f64) -> String {
    let s = (seconds + 0.5) as i64;
    if s < 60 { return format!("{}s", s); }
    if s < 3600 { return format!("{}m{}s", s / 60, two(s % 60)); }
    format!("{}h{}m", s / 3600, two((s % 3600) / 60))
}
fn two(n: i64) -> String { if n < 10 { format!("0{}", n) } else { format!("{}", n) } }
pub fn pad_left(text: String, width: usize) -> String { let mut t = text; while t.len() < width { t = format!(" {}", t); } t }
pub fn pad_right(text: String, width: usize) -> String { let mut t = text; while t.len() < width { t.push_str(" "); } t }

/// POSIX shell quoting, for the command shown by --dry-run.
pub fn shell(command: Vec<String>) -> String {
    let mut out: Vec<String> = Vec::new();
    let mut i: usize = 0;
    while i < command.len() {
        let a = command[i].clone();
        if a != "" && std::regex::is_match("^[A-Za-z0-9_@%+=:,./-]+$", a.clone()) { out.push(a); }
        else { out.push(format!("'{}'", a.replace("'", "'\"'\"'"))); }
        i = i + 1;
    }
    out.join(" ")
}

pub struct Options {
    project: String, cwd: String, slots: i64, weight: i64, jobs: String, floor: i64, coalesce: bool,
    timeout: f64, max_wait: f64, grace: f64, dry_run: bool, quiet: bool, show_help: bool, show_version: bool, command: Vec<String>,
}

/// The full option name for an exact name or an unambiguous prefix, "" for an unknown one, "?" for an ambiguous one.
fn long_option(name: String) -> String {
    among(name, "--help --version --project --cwd --slots --weight --jobs --memory-floor --coalesce --timeout --max-wait --no-wait --grace --dry-run --quiet")
}
/// The same for `status`, `stats` and `update`.
pub fn report_option(kind: String, typed: String) -> String {
    if typed == "-h" { return "--help"; }
    if !typed.starts_with("--") || typed == "--" { return ""; }
    if kind == "update" { among(typed, "--help --check --skip --rollback --auto --checks") }
    else if kind == "stats" { among(typed, "--help --json --since") } else { among(typed, "--help --json") }
}
fn among(name: String, options: String) -> String {
    let known = options.split(" ");
    let mut found = "";
    let mut i: usize = 0;
    while i < known.len() {
        if known[i] == name { return name; }
        if known[i].starts_with(name.clone()) { if found != "" { found = "?"; } else { found = known[i].clone(); } }
        i = i + 1;
    }
    found
}

pub fn parse_options(argv: Vec<String>) -> Result<Options, String> {
    let mut o = Options { project: "", cwd: "", slots: 0, weight: 1, jobs: "off", floor: -1, coalesce: os::env("SMART_BUILD_COALESCE") == "1",
        timeout: -1.0, max_wait: -1.0, grace: 10.0, dry_run: false, quiet: false, show_help: false, show_version: false, command: Vec::new() };
    let mut no_wait = false;  // wins over --max-wait, wherever it stands
    let mut i: usize = 0;
    while i < argv.len() {
        let word = argv[i].clone();
        if word == "--" || !word.starts_with("-") || word == "-" {
            if word == "--" { i = i + 1; }
            while i < argv.len() { o.command.push(argv[i].clone()); i = i + 1; }
            break;
        }
        i = i + 1;
        if word.len() > 2 && std::regex::is_match("^-[qh]+$", word.clone()) {  // -qh is -q -h
            o.quiet = true;
            if word.contains("h") { o.show_help = true; return Ok(o); }
            continue;
        }
        let eq = word.find("=");
        let typed = if eq >= 0 && word.starts_with("--") { word.slice(0, eq as usize) } else { word.clone() };
        let name = if typed == "-q" { "--quiet" } else if typed == "-h" { "--help" } else if typed.starts_with("--") { long_option(typed.clone()) } else { "" };
        if name == "" { return Err(format!("unrecognized arguments: {}", word)); }
        if name == "?" { return Err(format!("ambiguous option: {}", typed)); }
        if (name == "--help" || name == "--version") && eq >= 0 { return Err(format!("argument {}: ignored explicit argument", name)); }
        if name == "--help" { o.show_help = true; return Ok(o); }
        if name == "--version" { o.show_version = true; return Ok(o); }
        let flag = name == "--coalesce" || name == "--no-wait" || name == "--dry-run" || name == "--quiet";
        if flag && eq >= 0 { return Err(format!("argument {}: ignored explicit argument", name)); }
        if name == "--coalesce" { o.coalesce = true; }
        else if name == "--no-wait" { no_wait = true; }
        else if name == "--dry-run" { o.dry_run = true; }
        else if name == "--quiet" { o.quiet = true; }
        else {
            let mut value = String::new();
            if eq >= 0 { value = word.slice((eq as usize) + 1, word.len()); }
            else {
                // A negative number and words with a space are a value, anything else with a "-" the next option.
                if i >= argv.len() || (argv[i].starts_with("-") && argv[i].len() > 1 && !argv[i].contains(" ") && !std::regex::is_match("^-([0-9]+|[0-9]*\\.[0-9]+)$", argv[i].clone())) { return Err(format!("argument {}: expected one argument", name)); }
                value = argv[i].clone();
                i = i + 1;
            }
            if name == "--project" { o.project = value; }
            else if name == "--cwd" { o.cwd = value; }
            else if name == "--slots" || name == "--weight" {
                let n = positive(value.clone());
                if n < 0 { return Err(format!("argument {}: {}", name, not_positive(value))); }
                if name == "--slots" { o.slots = n; } else { o.weight = n; }
            }
            else if name == "--jobs" {
                if value != "auto" && value != "off" && (positive(value.clone()) < 0 || !std::regex::is_match("^[0-9]+$", value.clone())) { return Err(format!("argument --jobs: --jobs takes auto, off or a number, not '{}'", value)); }
                o.jobs = value;
            }
            else if name == "--memory-floor" {
                o.floor = size(value.clone());
                if o.floor < 0 { return Err(format!("argument --memory-floor: {}", not_size(value))); }
            }
            else {
                let seconds = duration(value.clone());
                if seconds < 0.0 { return Err(format!("argument {}: {}", name, not_duration(value))); }
                if name == "--timeout" { o.timeout = seconds; } else if name == "--grace" { o.grace = seconds; } else { o.max_wait = seconds; }
            }
        }
    }
    if no_wait { o.max_wait = 0.0; }
    Ok(o)
}
pub fn not_positive(v: String) -> String {
    if std::regex::is_match("^ *-?[0-9]+ *$", v.clone()) { return format!("must be 1 or more: {}", v); }
    format!("not a whole number: '{}'", v)
}
pub fn not_size(v: String) -> String { format!("not a size: '{}' (examples: 0, 512M, 4G)", v) }
pub fn not_duration(v: String) -> String { format!("not a duration: '{}' (examples: 90, 90s, 30m, 2h)", v) }

// ---------------------------------------------------------------- defaults from the machine

/// One heavy build per 4 CPUs and per 8 GiB, between 1 and 8.
pub fn auto_slots() -> i64 {
    let by_cpu = os::cpus() / 4;
    let memory = os::total_memory();
    let by_memory = if memory > 0 { memory / 8589934592 } else { by_cpu };
    let n = if by_cpu < by_memory { by_cpu } else { by_memory };
    if n < 1 { 1 } else if n > 8 { 8 } else { n }
}
/// 10% of memory must stay free before another build starts, at most 4 GiB.
pub fn auto_floor() -> i64 {
    let memory = os::total_memory();
    if memory <= 0 { return 2147483648; }
    if memory / 10 < 4294967296 { memory / 10 } else { 4294967296 }
}
pub fn env_slots() -> Result<i64, String> {
    let raw = os::env("SMART_BUILD_SLOTS").trim();
    if raw == "" || raw == "auto" { return Ok(auto_slots()); }
    let n = positive(raw.clone());
    if n < 0 { return Err(format!("SMART_BUILD_SLOTS: {}", not_positive(raw))); }
    Ok(n)
}
pub fn env_floor() -> Result<i64, String> {
    let raw = os::env("SMART_BUILD_MEMORY_FLOOR").trim();
    if raw == "" || raw == "auto" { return Ok(auto_floor()); }
    let n = size(raw.clone());
    if n < 0 { return Err(format!("SMART_BUILD_MEMORY_FLOOR: {}", not_size(raw))); }
    Ok(n)
}
