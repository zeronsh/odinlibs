// The Tokio side of async/bench: the same measures, for comparison. cargo run --release
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::Arc;
use std::time::Instant;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::{TcpListener, TcpStream};
use tokio::sync::mpsc;

const N: usize = 1_000_000;

fn report(name: &str, start: Instant, ops: usize) {
    println!("{:<32} {:8.1} ns/op", name, start.elapsed().as_nanos() as f64 / ops as f64);
}

fn one() -> tokio::runtime::Runtime {
    tokio::runtime::Builder::new_current_thread().enable_all().build().unwrap()
}

fn all() -> tokio::runtime::Runtime {
    tokio::runtime::Builder::new_multi_thread().enable_all().build().unwrap()
}

fn main() {
    one().block_on(async {
        let start = Instant::now();
        for _ in 0..N {
            tokio::spawn(async {}).await.unwrap();
        }
        report("spawn+await (1 loop)", start, N);
    });
    all().block_on(async {
        let start = Instant::now();
        let mut handles = Vec::with_capacity(N);
        for _ in 0..N {
            handles.push(tokio::spawn(async {}));
        }
        for h in handles {
            h.await.unwrap();
        }
        report("spawn 1M, then await (all loops)", start, N);
    });
    one().block_on(async {
        let start = Instant::now();
        let a = tokio::spawn(async {
            for _ in 0..N / 2 {
                tokio::task::yield_now().await;
            }
        });
        let b = tokio::spawn(async {
            for _ in 0..N / 2 {
                tokio::task::yield_now().await;
            }
        });
        a.await.unwrap();
        b.await.unwrap();
        report("yield (1 loop)", start, N);
    });
    // Tokio has no unbuffered channel: mpsc of capacity 1 is the nearest.
    for (rt, name) in [(one(), "chan round trip (1 loop)"), (all(), "chan round trip (all loops)")] {
        rt.block_on(async {
            let (ping_tx, mut ping_rx) = mpsc::channel::<usize>(1);
            let (pong_tx, mut pong_rx) = mpsc::channel::<usize>(1);
            tokio::spawn(async move {
                while let Some(v) = ping_rx.recv().await {
                    if pong_tx.send(v).await.is_err() {
                        break;
                    }
                }
            });
            let start = Instant::now();
            for i in 0..N {
                ping_tx.send(i).await.unwrap();
                pong_rx.recv().await.unwrap();
            }
            report(name, start, N);
        });
    }
    one().block_on(async {
        let (tx, mut rx) = mpsc::channel::<usize>(1024);
        let start = Instant::now();
        tokio::spawn(async move {
            for i in 0..10 * N {
                tx.send(i).await.unwrap();
            }
        });
        while rx.recv().await.is_some() {}
        report("chan one way, cap 1024", start, 10 * N);
    });
    one().block_on(async {
        let m = tokio::sync::Mutex::new(());
        let start = Instant::now();
        for _ in 0..10 * N {
            drop(m.lock().await);
        }
        report("mutex lock+unlock, uncontended", start, 10 * N);
    });
    one().block_on(async {
        const SLEEPERS: usize = 100_000;
        let start = Instant::now();
        let mut handles = Vec::with_capacity(SLEEPERS);
        for _ in 0..SLEEPERS {
            handles.push(tokio::spawn(tokio::time::sleep(std::time::Duration::from_millis(1))));
        }
        for h in handles {
            h.await.unwrap();
        }
        let ns = start.elapsed().as_nanos() as f64 - 1e6;
        println!("{:<32} {:8.1} ns/op", "sleep 1 ms, 100k at once (1 loop)", ns / SLEEPERS as f64);
    });
    one().block_on(async {
        // The channel round trip with both ends waiting under a deadline: tokio::time::timeout about each wait.
        let hour = std::time::Duration::from_secs(3600);
        let (ping_tx, mut ping_rx) = mpsc::channel::<usize>(1);
        let (pong_tx, mut pong_rx) = mpsc::channel::<usize>(1);
        tokio::spawn(async move {
            while let Ok(Some(v)) = tokio::time::timeout(hour, ping_rx.recv()).await {
                if pong_tx.send(v).await.is_err() {
                    break;
                }
            }
        });
        let start = Instant::now();
        for i in 0..N {
            ping_tx.send(i).await.unwrap();
            tokio::time::timeout(hour, pong_rx.recv()).await.unwrap().unwrap();
        }
        report("chan round trip, deadline (1 loop)", start, N);
    });
    all().block_on(async {
        const CLIENTS: usize = 64;
        const PER: usize = 5_000;
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        tokio::spawn(async move {
            loop {
                let (mut s, _) = match listener.accept().await {
                    Ok(x) => x,
                    Err(_) => return,
                };
                tokio::spawn(async move {
                    let mut buf = [0u8; 64];
                    loop {
                        let n = match s.read(&mut buf).await {
                            Ok(0) | Err(_) => return,
                            Ok(n) => n,
                        };
                        if s.write_all(&buf[..n]).await.is_err() {
                            return;
                        }
                    }
                });
            }
        });
        let messages = Arc::new(AtomicU64::new(0));
        let start = Instant::now();
        let mut clients = Vec::new();
        for _ in 0..CLIENTS {
            let messages = messages.clone();
            clients.push(tokio::spawn(async move {
                let mut s = TcpStream::connect(addr).await.unwrap();
                let msg = [0u8; 64];
                let mut back = [0u8; 64];
                for _ in 0..PER {
                    s.write_all(&msg).await.unwrap();
                    s.read_exact(&mut back).await.unwrap();
                    messages.fetch_add(1, Ordering::Relaxed);
                }
            }));
        }
        for c in clients {
            c.await.unwrap();
        }
        let secs = start.elapsed().as_secs_f64();
        println!("{:<32} {:8.0} msgs/s", "tcp echo, 64 clients", messages.load(Ordering::Relaxed) as f64 / secs);
    });
}
