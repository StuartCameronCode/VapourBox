//! Captures one vspipe run the worker makes, then replays it many times,
//! under a debugger that prints every thread's stack at a crash (task #192,
//! Windows only).
//!
//! Capture: run the worker (or a test) with
//!   VAPOURBOX_VSPIPE=<this exe>  VSREPLAY_REAL=<the bundle's vspipe.exe>
//!   VSREPLAY_CAPTURE=<dir>
//! It then stands in for vspipe: it saves the script, the arguments, the
//! decoded frames on stdin and the variables in KEPT_ENV, and runs the real
//! vspipe. The last script run wins. KEPT_ENV is all it saves of the
//! environment, which can hold tokens.
//!
//! Replay: vspipe-replay replay <dir> <runs> <parallel> <outdir> [nodebug]
//! with VSREPLAY_REAL set, and VSREPLAY_SCRIPT to run another script on the
//! same frames. Prints how many runs ended each way; a crashed run's stacks
//! are <outdir>/<run>.crash.txt. `nodebug` runs vspipe on its own, so the
//! debugger's timing is out of it and only the exit code is known.
//! Exits 1 when any run failed.

use std::collections::BTreeMap;
use std::os::windows::{io::AsRawHandle, process::CommandExt};
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::sync::{atomic::{AtomicUsize, Ordering}, Mutex};
use std::{env, fs, mem, ptr};
use windows_sys::Win32::Foundation::*;
use windows_sys::Win32::System::{Diagnostics::Debug::*, ProcessStatus::*, Threading::*};

const KEPT_ENV: [&str; 4] = ["PYTHONHOME", "PYTHONPATH", "VAPOURSYNTH_EXTRA_PLUGIN_PATH", "VAPOURSYNTH_CONF_PATH"];

fn real_vspipe() -> String {
    env::var("VSREPLAY_REAL").expect("set VSREPLAY_REAL to the bundle's vspipe.exe")
}

fn capture(dir: &Path) -> i32 {
    let args: Vec<String> = env::args().skip(1).collect();
    let mut command = Command::new(real_vspipe());
    command.args(&args);
    if let Some(script) = args.iter().find(|a| a.ends_with(".vpy")) {
        fs::create_dir_all(dir).unwrap();
        fs::copy(script, dir.join("script.vpy")).unwrap();
        fs::write(dir.join("args"), args.join("\n")).unwrap();
        let kept: Vec<String> =
            KEPT_ENV.iter().filter_map(|k| env::var(k).ok().map(|v| format!("{k}={v}"))).collect();
        fs::write(dir.join("env"), kept.join("\n")).unwrap();
        let stdin = dir.join("stdin.raw");
        std::io::copy(&mut std::io::stdin(), &mut fs::File::create(&stdin).unwrap()).unwrap();
        command.stdin(fs::File::open(stdin).unwrap());
    }
    command.status().unwrap().code().unwrap_or(1)
}

/// `module+offset symbol` for an address in [process], as far as it is known.
unsafe fn name_of(process: HANDLE, addr: u64) -> String {
    let mut mods = [ptr::null_mut(); 1024];
    let mut need = 0u32;
    if EnumProcessModulesEx(process, mods.as_mut_ptr(), mem::size_of_val(&mods) as u32, &mut need, 3) == 0 {
        return format!("{addr:#x}");
    }
    for module in mods.iter().take(need as usize / mem::size_of::<HMODULE>()) {
        let mut info: MODULEINFO = mem::zeroed();
        GetModuleInformation(process, *module, &mut info, mem::size_of::<MODULEINFO>() as u32);
        let base = info.lpBaseOfDll as u64;
        if addr < base || addr >= base + info.SizeOfImage as u64 {
            continue;
        }
        let mut name = [0u16; 512];
        let len = GetModuleBaseNameW(process, *module, name.as_mut_ptr(), 512);
        let name = String::from_utf16_lossy(&name[..len as usize]);
        // SYMBOL_INFO with room for the name after it.
        let mut buffer = [0u64; 128];
        let symbol = buffer.as_mut_ptr() as *mut SYMBOL_INFO;
        (*symbol).SizeOfStruct = 88;
        (*symbol).MaxNameLen = 500;
        let mut offset = 0u64;
        let symbol = if SymFromAddr(process, addr, &mut offset, symbol) != 0 {
            let bytes = std::slice::from_raw_parts((*symbol).Name.as_ptr() as *const u8, (*symbol).NameLen as usize);
            format!(" {}+{offset:#x}", String::from_utf8_lossy(bytes))
        } else {
            String::new()
        };
        return format!("{name}+{:#x}{symbol}", addr - base);
    }
    format!("{addr:#x} (no module)")
}

#[repr(align(16))]
struct AlignedContext(CONTEXT);

unsafe fn stack(process: HANDLE, thread_id: u32, max: usize) -> Vec<String> {
    const AMD64: u32 = 0x8664;
    const CONTEXT_FULL: u32 = 0x10001F;
    const FLAT: i32 = 3;
    let thread = OpenThread(THREAD_ALL_ACCESS, 0, thread_id);
    let mut context = AlignedContext(mem::zeroed());
    context.0.ContextFlags = CONTEXT_FULL;
    let mut out = vec![];
    if GetThreadContext(thread, &mut context.0) != 0 {
        let mut frame: STACKFRAME64 = mem::zeroed();
        frame.AddrPC.Offset = context.0.Rip;
        frame.AddrFrame.Offset = context.0.Rbp;
        frame.AddrStack.Offset = context.0.Rsp;
        frame.AddrPC.Mode = FLAT;
        frame.AddrFrame.Mode = FLAT;
        frame.AddrStack.Mode = FLAT;
        while out.len() < max
            && StackWalk64(
                AMD64, process, thread, &mut frame, &mut context.0 as *mut _ as _, None,
                Some(SymFunctionTableAccess64), Some(SymGetModuleBase64), None,
            ) != 0
            && frame.AddrPC.Offset != 0
        {
            out.push(name_of(process, frame.AddrPC.Offset));
        }
    }
    CloseHandle(thread);
    out
}

/// Runs the debuggee to its end: (exit code, the crash's report or empty).
unsafe fn debug(process: HANDLE) -> (u32, String) {
    const BREAKPOINT: u32 = 0x8000_0003;
    const HEAP_CORRUPTION: u32 = 0xC000_0374;
    let mut report = String::new();
    let mut threads: Vec<u32> = vec![];
    let mut event: DEBUG_EVENT = mem::zeroed();
    while WaitForDebugEvent(&mut event, INFINITE) != 0 {
        let mut answer = DBG_CONTINUE;
        match event.dwDebugEventCode {
            CREATE_PROCESS_DEBUG_EVENT => {
                threads.push(event.dwThreadId);
                CloseHandle(event.u.CreateProcessInfo.hFile);
            }
            CREATE_THREAD_DEBUG_EVENT => threads.push(event.dwThreadId),
            EXIT_THREAD_DEBUG_EVENT => threads.retain(|t| *t != event.dwThreadId),
            LOAD_DLL_DEBUG_EVENT => {
                CloseHandle(event.u.LoadDll.hFile);
            }
            EXIT_PROCESS_DEBUG_EVENT => {
                let code = event.u.ExitProcess.dwExitCode;
                ContinueDebugEvent(event.dwProcessId, event.dwThreadId, DBG_CONTINUE);
                return (code, report);
            }
            EXCEPTION_DEBUG_EVENT => {
                let exception = event.u.Exception;
                let record = exception.ExceptionRecord;
                let code = record.ExceptionCode as u32;
                if code != BREAKPOINT {
                    answer = DBG_EXCEPTION_NOT_HANDLED;
                }
                if exception.dwFirstChance == 0 || code == HEAP_CORRUPTION {
                    SymSetOptions(SYMOPT_UNDNAME | SYMOPT_FAIL_CRITICAL_ERRORS);
                    SymInitializeW(process, ptr::null(), 1);
                    let access = match record.ExceptionInformation[0] {
                        1 => "write",
                        8 => "execute",
                        _ => "read",
                    };
                    report += &format!(
                        "{code:#x} at {}, {access} {:#x}\n",
                        name_of(process, record.ExceptionAddress as u64),
                        record.ExceptionInformation[1]
                    );
                    let crashed = event.dwThreadId;
                    let others = threads.iter().copied().filter(|t| *t != crashed);
                    for thread in std::iter::once(crashed).chain(others) {
                        report += if thread == crashed { "crashed thread\n" } else { "thread\n" };
                        for line in stack(process, thread, 30) {
                            report += &format!("   {line}\n");
                        }
                    }
                }
            }
            _ => {}
        }
        ContinueDebugEvent(event.dwProcessId, event.dwThreadId, answer);
    }
    (u32::MAX, report)
}

fn replay(argv: &[String]) -> i32 {
    let (dir, runs, parallel, out) = match argv {
        [dir, runs, parallel, out, ..] => {
            (PathBuf::from(dir), runs.parse::<usize>().unwrap(), parallel.parse::<usize>().unwrap(), PathBuf::from(out))
        }
        _ => panic!("usage: vspipe-replay replay <dir> <runs> <parallel> <outdir> [nodebug]"),
    };
    let debugged = argv.get(4).map(String::as_str) != Some("nodebug");
    fs::create_dir_all(&out).unwrap();
    let real = real_vspipe();
    let script = env::var("VSREPLAY_SCRIPT").unwrap_or_else(|_| dir.join("script.vpy").to_string_lossy().into_owned());
    let args: Vec<String> = fs::read_to_string(dir.join("args")).unwrap()
        .lines().map(|a| if a.ends_with(".vpy") { script.clone() } else { a.to_string() }).collect();
    let mut kept: Vec<(String, String)> = fs::read_to_string(dir.join("env")).unwrap()
        .lines().filter_map(|l| l.split_once('=')).map(|(k, v)| (k.into(), v.into())).collect();
    // As the worker: the bundle's own directories first, for its DLLs.
    let home = kept.iter().find(|(k, _)| k == "PYTHONHOME").map(|(_, v)| v.clone()).unwrap_or_default();
    kept.push(("PATH".into(), format!("{home};{}", env::var("PATH").unwrap_or_default())));

    let next = AtomicUsize::new(0);
    let results = Mutex::new(BTreeMap::<String, usize>::new());
    std::thread::scope(|scope| {
        for _ in 0..parallel {
            scope.spawn(|| loop {
                let run = next.fetch_add(1, Ordering::SeqCst);
                if run >= runs {
                    break;
                }
                let log = out.join(format!("{run}.stderr.txt"));
                let mut command = Command::new(&real);
                command.args(&args).envs(kept.iter().cloned())
                    .env("_NO_DEBUG_HEAP", "1") // else a debugged process gets another heap
                    .stdin(fs::File::open(dir.join("stdin.raw")).unwrap())
                    .stdout(Stdio::null())
                    .stderr(fs::File::create(&log).unwrap());
                if debugged {
                    command.creation_flags(DEBUG_ONLY_THIS_PROCESS);
                }
                let mut child = command.spawn().unwrap();
                let (code, report) = if debugged {
                    unsafe { debug(child.as_raw_handle() as HANDLE) }
                } else {
                    (child.wait().unwrap().code().unwrap_or(-1) as u32, String::new())
                };
                let _ = child.wait();
                // The site without its address, which changes every run.
                let site = report.lines().next().and_then(|l| l.rsplit_once(", ")).map_or("", |(s, _)| s);
                let site = if site.contains("(no module)") { "in code outside every module" } else { site };
                *results.lock().unwrap().entry(format!("exit {code:#x} {site}")).or_insert(0) += 1;
                if code == 0 {
                    let _ = fs::remove_file(&log);
                } else {
                    fs::write(out.join(format!("{run}.crash.txt")), format!("exit {code:#x}\n{report}")).unwrap();
                }
            });
        }
    });
    println!("{runs} runs, {parallel} at a time{}", if debugged { ", under the debugger" } else { "" });
    let results = results.into_inner().unwrap();
    for (how, count) in &results {
        println!("{count:6}  {how}");
    }
    results.keys().any(|k| k.trim_end() != "exit 0x0") as i32
}

fn main() {
    let argv: Vec<String> = env::args().skip(1).collect();
    let code = match (env::var_os("VSREPLAY_CAPTURE"), argv.first().map(String::as_str)) {
        (Some(dir), _) => capture(Path::new(&dir)),
        (None, Some("replay")) => replay(&argv[1..]),
        _ => panic!("set VSREPLAY_CAPTURE, or: vspipe-replay replay <dir> <runs> <parallel> <outdir> [nodebug]"),
    };
    std::process::exit(code);
}
