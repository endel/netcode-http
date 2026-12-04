//! The streams of `client.py`, held from compiled code: at 80,000 events a
//! second a Python reader's own lateness was most of the gap it measured.
//!
//!   sse-probe PORT CONNS THREADS WARM_SECS SECS
//!
//! Prints `on` when it starts counting, then one line of JSON.
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering::Relaxed};
use std::time::{Duration, Instant};
use tokio::io::{AsyncReadExt, AsyncWriteExt};

static ON: AtomicBool = AtomicBool::new(false);
static OPEN: AtomicU64 = AtomicU64::new(0);
static LOST: AtomicU64 = AtomicU64::new(0);
static FAILED: AtomicU64 = AtomicU64::new(0);
static EVENTS: AtomicU64 = AtomicU64::new(0);
static SETTLED: AtomicU64 = AtomicU64::new(0);
/// The longest gap in microseconds, and how many ms into the count it ended.
static WORST: AtomicU64 = AtomicU64::new(0);
static WORST_AT: AtomicU64 = AtomicU64::new(0);
static STARTED: std::sync::OnceLock<Instant> = std::sync::OnceLock::new();
const REQ: &[u8] = b"GET /ticks HTTP/1.1\r\nHost: 127.0.0.1\r\nAccept: text/event-stream\r\n\r\n";

thread_local! { static GAPS: std::cell::RefCell<Vec<u32>> = const { std::cell::RefCell::new(Vec::new()) }; }

async fn stream(port: u16) {
    let mut sock = None;
    // A full listen queue refuses: come back, so the count held is the count asked.
    for _ in 0..50 {
        match tokio::net::TcpStream::connect(("127.0.0.1", port)).await {
            Ok(s) => { sock = Some(s); break }
            Err(_) => tokio::time::sleep(Duration::from_millis(20)).await,
        }
    }
    SETTLED.fetch_add(1, Relaxed);
    let Some(mut sock) = sock else { FAILED.fetch_add(1, Relaxed); return };
    let _ = sock.set_nodelay(true);
    if sock.write_all(REQ).await.is_err() { FAILED.fetch_add(1, Relaxed); return }
    OPEN.fetch_add(1, Relaxed);
    let mut buf = [0u8; 4096];
    let mut last: Option<Instant> = None;
    loop {
        let n = match sock.read(&mut buf).await { Ok(0) | Err(_) => break, Ok(n) => n };
        let events = buf[..n].windows(6).filter(|w| w == b"data: ").count() as u64;
        if events == 0 { continue }
        let now = Instant::now();
        if ON.load(Relaxed) {
            EVENTS.fetch_add(events, Relaxed);
            if let Some(l) = last {
                let gap = (now - l).as_micros() as u64;
                GAPS.with(|g| g.borrow_mut().push(gap as u32));
                if gap > WORST.load(Relaxed) && gap > WORST.fetch_max(gap, Relaxed) {
                    WORST_AT.store(STARTED.get().map_or(0, |s| (now - *s).as_millis() as u64), Relaxed);
                }
            }
        }
        last = Some(now);
    }
    LOST.fetch_add(1, Relaxed);
}

fn main() {
    let a: Vec<f64> = std::env::args().skip(1).map(|s| s.parse().expect("a number")).collect();
    let (port, conns, threads, warm, secs) = (a[0] as u16, a[1] as u64, a[2] as u64, a[3], a[4]);
    let (tx, rx) = std::sync::mpsc::channel::<Vec<u32>>();
    for _ in 0..threads {
        let tx = tx.clone();
        std::thread::spawn(move || {
            let rt = tokio::runtime::Builder::new_current_thread().enable_all().build().unwrap();
            let local = tokio::task::LocalSet::new();
            local.block_on(&rt, async {
                // Never asleep: a reader the OS wakes late adds its lateness to every gap,
                // and an idle Mac wakes it later the less the server under it does.
                if std::env::var_os("PROBE_SLEEPS").is_none() {
                    tokio::task::spawn_local(async { loop { tokio::task::yield_now().await } });
                }
                for i in 0..conns / threads {
                    tokio::task::spawn_local(stream(port));
                    if i % 100 == 99 { tokio::time::sleep(Duration::from_millis(20)).await }
                }
                while SETTLED.load(Relaxed) < conns / threads * threads || !ON.load(Relaxed) { tokio::time::sleep(Duration::from_millis(5)).await }
                while ON.load(Relaxed) { tokio::time::sleep(Duration::from_millis(5)).await }
                tx.send(GAPS.with(|g| std::mem::take(&mut *g.borrow_mut()))).unwrap();
                std::future::pending::<()>().await // the streams, until the process ends
            });
        });
    }
    while SETTLED.load(Relaxed) < conns / threads * threads { std::thread::sleep(Duration::from_millis(10)) }
    std::thread::sleep(Duration::from_secs_f64(warm));
    let _ = STARTED.set(Instant::now());
    ON.store(true, Relaxed);
    println!("on");
    std::thread::sleep(Duration::from_secs_f64(secs));
    ON.store(false, Relaxed);
    let mut gaps: Vec<u32> = (0..threads).flat_map(|_| rx.recv().unwrap()).collect();
    gaps.sort_unstable();
    let q = |p: f64| if gaps.is_empty() { f64::NAN } else { gaps[((gaps.len() as f64 * p) as usize).min(gaps.len() - 1)] as f64 / 1e3 };
    println!(
        "{{\"open\":{},\"lost\":{},\"failed\":{},\"events\":{},\"gap_p50\":{:.3},\"gap_p99\":{:.3},\"gap_p999\":{:.3},\"gap_max\":{:.3},\"worst_at_ms\":{}}}",
        OPEN.load(Relaxed), LOST.load(Relaxed), FAILED.load(Relaxed), EVENTS.load(Relaxed), q(0.5), q(0.99), q(0.999), q(1.0), WORST_AT.load(Relaxed)
    );
    // The streams stay open while the caller weighs the server, outside what was timed.
    let _ = std::io::stdin().read_line(&mut String::new());
}
