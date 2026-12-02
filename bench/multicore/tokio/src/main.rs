//! The same responder on Tokio. MODE=mt: one work-stealing runtime.
//! MODE=ct: a current-thread runtime per thread, an acceptor dealing round-robin.
use std::io::Write as _;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::TcpStream;

const HEAD: &[u8] = b"HTTP/1.1 200 OK\r\nContent-Length: 16\r\n\r\n";

#[inline(never)]
fn work(n: u64) -> u64 {
    let mut h: u64 = 0xcbf29ce484222325;
    let mut i = 0u64;
    while i < n {
        h ^= i;
        h = h.wrapping_mul(0x100000001b3);
        h ^= h >> 29;
        i += 1;
    }
    h
}

fn find(buf: &[u8], from: usize) -> Option<usize> {
    buf[from..].windows(4).position(|w| w == b"\r\n\r\n").map(|i| from + i)
}

async fn serve(mut s: TcpStream, work_n: u64) {
    let _ = s.set_nodelay(true);
    let mut buf = [0u8; 4096];
    let mut used = 0usize;
    let mut out = Vec::with_capacity(4096);
    loop {
        let n = match s.read(&mut buf[used..]).await {
            Ok(0) | Err(_) => return,
            Ok(n) => n,
        };
        used += n;
        out.clear();
        let mut start = 0;
        while let Some(i) = find(&buf[..used], start) {
            start = i + 4;
            let h = work(std::hint::black_box(work_n));
            out.extend_from_slice(HEAD);
            let _ = write!(out, "{:016x}", h);
        }
        buf.copy_within(start..used, 0);
        used -= start;
        if used == buf.len() || s.write_all(&out).await.is_err() {
            return;
        }
    }
}

fn env(name: &str, default: u64) -> u64 {
    std::env::var(name).ok().and_then(|v| v.parse().ok()).unwrap_or(default)
}

fn main() {
    let port = env("PORT", 8080) as u16;
    let threads = env("THREADS", 1) as usize;
    let work_n = env("WORK", 0);
    let mode = std::env::var("MODE").unwrap_or_else(|_| "mt".into());
    let addr = ("127.0.0.1", port);

    if mode == "mt" {
        let rt = tokio::runtime::Builder::new_multi_thread().worker_threads(threads).enable_io().build().unwrap();
        rt.block_on(async move {
            let l = tokio::net::TcpListener::bind(addr).await.unwrap();
            loop {
                if let Ok((s, _)) = l.accept().await {
                    tokio::spawn(serve(s, work_n));
                }
            }
        });
        return;
    }

    let mut txs = Vec::new();
    for _ in 0..threads {
        let (tx, mut rx) = tokio::sync::mpsc::unbounded_channel::<std::net::TcpStream>();
        txs.push(tx);
        std::thread::spawn(move || {
            let rt = tokio::runtime::Builder::new_current_thread().enable_io().build().unwrap();
            let local = tokio::task::LocalSet::new();
            local.block_on(&rt, async move {
                while let Some(s) = rx.recv().await {
                    s.set_nonblocking(true).unwrap();
                    let s = TcpStream::from_std(s).unwrap();
                    tokio::task::spawn_local(serve(s, work_n));
                }
            });
        });
    }
    let l = std::net::TcpListener::bind(addr).unwrap();
    let mut next = 0usize;
    for s in l.incoming().flatten() {
        let _ = txs[next % txs.len()].send(s);
        next += 1;
    }
}
