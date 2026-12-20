//! Records every VirtualProtect/Alloc/Free the loaded modules make (by patching
//! their import tables) and, on an access violation, prints the calls that
//! touched the faulting page and what that page is now (task #192, Windows).
//! Load it in the script right after the plugins:
//!   import ctypes; h = ctypes.CDLL(r"...page_trace.dll"); h.install()
//! `h.jit_pages()` is how many times a page was made executable. ntdll's own
//! protection changes (the heap's) do not go through an import, so are unseen.
use std::{
    ffi::c_void,
    io::Write,
    sync::atomic::{AtomicBool, AtomicUsize, Ordering::SeqCst},
};
use windows_sys::Win32::{
    Foundation::*,
    System::{Diagnostics::Debug::*, LibraryLoader::*, Memory::*, Threading::*},
};
#[repr(C)]
#[derive(Clone, Copy)]
struct Rec {
    seq: usize,
    tid: u32,
    op: u8,
    addr: u64,
    size: u64,
    arg: u32,
    old: u32,
    st: i32,
    stack: [usize; 14],
}
const N: usize = 1 << 17;
static mut RING: [Rec; N] = [Rec {
    seq: 0,
    tid: 0,
    op: 0,
    addr: 0,
    size: 0,
    arg: 0,
    old: 0,
    st: 0,
    stack: [0; 14],
}; N];
static NEXT: AtomicUsize = AtomicUsize::new(1);
static DONE: AtomicBool = AtomicBool::new(false);
type Vp = unsafe extern "system" fn(*const c_void, usize, u32, *mut u32) -> i32;
type Va = unsafe extern "system" fn(*const c_void, usize, u32, u32) -> *mut c_void;
type Vf = unsafe extern "system" fn(*mut c_void, usize, u32) -> i32;
unsafe fn rec(op: u8, addr: u64, size: u64, arg: u32, old: u32, st: i32) {
    let s = NEXT.fetch_add(1, SeqCst);
    let mut r = Rec {
        seq: s,
        tid: GetCurrentThreadId(),
        op,
        addr,
        size,
        arg,
        old,
        st,
        stack: [0; 14],
    };
    if op == b'P' {
        RtlCaptureStackBackTrace(2, 14, r.stack.as_mut_ptr() as *mut *mut c_void, std::ptr::null_mut());
    }
    RING[s % N] = r;
}
unsafe extern "system" fn h_prot(a: *const c_void, s: usize, n: u32, o: *mut u32) -> i32 {
    let st = VirtualProtect(a, s, n, o);
    let e = if st == 0 { GetLastError() as i32 } else { 0 };
    rec(b'P', a as u64, s as u64, n, *o, e);
    st
}
unsafe extern "system" fn h_alloc(a: *const c_void, s: usize, t: u32, n: u32) -> *mut c_void {
    let r = VirtualAlloc(a, s, t, n);
    rec(b'A', r as u64, s as u64, t, n, 0);
    r
}
unsafe extern "system" fn h_free(a: *mut c_void, s: usize, t: u32) -> i32 {
    let r = VirtualFree(a, s, t);
    rec(b'F', a as u64, s as u64, t, 0, r);
    r
}
unsafe fn patch(m: usize) -> usize {
    // rewrite the module's import slots
    let rd = |o: usize| *((m + o) as *const u32) as usize;
    let nt = rd(0x3c);
    let dir = rd(nt + 24 + 112 + 8);
    if dir == 0 {
        return 0;
    }
    let mut d = dir;
    let mut n = 0;
    let k = GetModuleHandleA(b"kernel32.dll\0".as_ptr());
    let tg: [(usize, usize); 3] = [
        (
            GetProcAddress(k, b"VirtualProtect\0".as_ptr()).unwrap() as usize,
            h_prot as Vp as usize,
        ),
        (
            GetProcAddress(k, b"VirtualAlloc\0".as_ptr()).unwrap() as usize,
            h_alloc as Va as usize,
        ),
        (
            GetProcAddress(k, b"VirtualFree\0".as_ptr()).unwrap() as usize,
            h_free as Vf as usize,
        ),
    ];
    while rd(d + 12) != 0 {
        let mut p = (m + rd(d + 16)) as *mut usize;
        while *p != 0 {
            for (f, h) in tg {
                if *p == f {
                    let mut o = 0;
                    VirtualProtect(p as _, 8, 4, &mut o);
                    *p = h;
                    VirtualProtect(p as _, 8, o, &mut o);
                    n += 1;
                }
            }
            p = p.add(1);
        }
        d += 20;
    }
    n
}
unsafe fn who(a: usize) -> String {
    let mut m: HMODULE = std::ptr::null_mut();
    if GetModuleHandleExA(6, a as _, &mut m) != 0 {
        let mut n = [0u8; 512];
        let l = GetModuleFileNameA(m, n.as_mut_ptr(), 512);
        let s = String::from_utf8_lossy(&n[..l as usize]).to_string();
        format!("{}+{:#x}", s.rsplit('\\').next().unwrap(), a - m as usize)
    } else {
        format!("{a:#x}")
    }
}
unsafe extern "system" fn veh(e: *mut EXCEPTION_POINTERS) -> i32 {
    let x = &*(*e).ExceptionRecord;
    if x.ExceptionCode as u32 != 0xC0000005 || DONE.swap(true, SeqCst) {
        return 0;
    }
    let a = x.ExceptionInformation[1] as u64;
    let now = NEXT.load(SeqCst);
    let mut o = String::new();
    let mut mi: MEMORY_BASIC_INFORMATION = std::mem::zeroed();
    VirtualQuery(a as _, &mut mi, std::mem::size_of_val(&mi));
    o+=&format!("HOOK AV kind={} addr={a:#x} at {} seq={now} page: base={:p} size={:#x} alloc={:p} state={:#x} prot={:#x} type={:#x}\n",x.ExceptionInformation[0],who(x.ExceptionAddress as usize),mi.BaseAddress,mi.RegionSize,mi.AllocationBase,mi.State,mi.Protect,mi.Type);
    let pg = a & !0xfff;
    let mut v: Vec<Rec> = (0..N)
        .map(|i| RING[i])
        .filter(|r| r.seq != 0 && r.addr < pg + 0x1000 && r.addr + r.size > pg)
        .collect();
    v.sort_by_key(|r| r.seq);
    for r in v.iter().rev().take(30).rev() {
        o += &format!(
            "HOOK {} seq={} tid={} {:#x}+{:#x} arg={:#x} old/prot={:#x} st={:#x}\n",
            r.op as char, r.seq, r.tid, r.addr, r.size, r.arg, r.old, r.st
        );
        let s: Vec<String> = r.stack.iter().filter(|s| **s != 0).map(|s| who(*s)).collect();
        o += &format!("HOOK     {}\n", s.join(" < "));
    }
    let _ = std::io::stderr().write_all(o.as_bytes());
    0
}
#[no_mangle]
pub extern "C" fn install() -> i32 {
    unsafe {
        AddVectoredExceptionHandler(1, Some(veh));
        let mut mods = [std::ptr::null_mut(); 1024];
        let mut need = 0u32;
        windows_sys::Win32::System::ProcessStatus::EnumProcessModules(
            GetCurrentProcess(),
            mods.as_mut_ptr(),
            8192,
            &mut need,
        );
        let mut me: HMODULE = std::ptr::null_mut();
        GetModuleHandleExA(6, install as *const () as _, &mut me);
        let mut n = 0;
        for m in mods.iter().take(need as usize / 8) {
            if *m != me {
                n += patch(*m as usize);
            }
        }
        n as i32
    }
}
#[no_mangle]
pub extern "C" fn jit_pages() -> i32 {
    unsafe {
        let mut n = 0;
        for i in 0..N {
            let r = RING[i];
            if r.seq != 0 && r.op == b'P' && r.arg == 0x20 {
                n += 1;
            }
        }
        n
    }
}
