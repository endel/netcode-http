//! /health over HTTP/3 on quinn + h3. THREADS=0: one worker per core.
use std::sync::Arc;
use bytes::Bytes;
use rustls::pki_types::{pem::PemObject, CertificateDer, PrivateKeyDer};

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

fn env(name: &str, default: u64) -> u64 {
    std::env::var(name).ok().and_then(|v| v.parse().ok()).unwrap_or(default)
}

async fn serve(incoming: quinn::Incoming, work_n: u64) -> Result<(), Box<dyn std::error::Error + Send + Sync>> {
    let conn = incoming.await?;
    let mut h3c = h3::server::Connection::new(h3_quinn::Connection::new(conn)).await?;
    while let Ok(Some(resolver)) = h3c.accept().await {
        tokio::spawn(async move {
            let Ok((_req, mut stream)) = resolver.resolve_request().await else { return };
            let body = if work_n == 0 { Bytes::from_static(b"ok\n") } else { Bytes::from(format!("{:016x}", work(std::hint::black_box(work_n)))) };
            let resp = http::Response::builder().status(200).header("content-type", "text/plain").header("content-length", body.len()).body(()).unwrap();
            if stream.send_response(resp).await.is_err() { return }
            let _ = stream.send_data(body).await;
            let _ = stream.finish().await;
        });
    }
    Ok(())
}

fn main() {
    let port = env("PORT", 8443) as u16;
    let threads = env("THREADS", 0) as usize;
    let work_n = env("WORK", 0);
    let dir = std::env::var("CERTS").unwrap();
    rustls::crypto::ring::default_provider().install_default().unwrap();
    let certs: Vec<_> = CertificateDer::pem_file_iter(format!("{dir}/server.crt")).unwrap().map(|c| c.unwrap()).collect();
    let key = PrivateKeyDer::from_pem_file(format!("{dir}/server.key")).unwrap();
    let mut tls = rustls::ServerConfig::builder().with_no_client_auth().with_single_cert(certs, key).unwrap();
    tls.alpn_protocols = vec![b"h3".to_vec()];
    let mut cfg = quinn::ServerConfig::with_crypto(Arc::new(quinn::crypto::rustls::QuicServerConfig::try_from(tls).unwrap()));
    let mut transport = quinn::TransportConfig::default();
    transport.max_idle_timeout(Some(std::time::Duration::from_secs(5).try_into().unwrap()));
    cfg.transport_config(Arc::new(transport));

    let mut b = tokio::runtime::Builder::new_multi_thread();
    if threads > 0 { b.worker_threads(threads); }
    b.enable_all().build().unwrap().block_on(async move {
        let endpoint = quinn::Endpoint::server(cfg, ([127, 0, 0, 1], port).into()).unwrap();
        while let Some(incoming) = endpoint.accept().await {
            tokio::spawn(async move { let _ = serve(incoming, work_n).await; });
        }
    });
}
