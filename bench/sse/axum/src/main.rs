//! The ticker of `bench/sse`: an event every TICK_MS to each client of `/ticks`.
use std::{convert::Infallible, net::Ipv4Addr, time::Duration};

use axum::{
    Router,
    response::sse::{Event, Sse},
    routing::get,
};
use futures_util::stream::{self, Stream};

fn env(name: &str, default: u64) -> u64 {
    std::env::var(name).ok().and_then(|v| v.parse().ok()).unwrap_or(default)
}

async fn ticks() -> Sse<impl Stream<Item = Result<Event, Infallible>>> {
    let every = Duration::from_millis(env("TICK_MS", 100));
    Sse::new(stream::unfold(0u64, move |tick| async move {
        tokio::time::sleep(every).await;
        Some((Ok(Event::default().event("tick").data(tick.to_string())), tick + 1))
    }))
}

#[tokio::main]
async fn main() {
    let app = Router::new().route("/ticks", get(ticks));
    let listener = tokio::net::TcpListener::bind((Ipv4Addr::LOCALHOST, env("PORT", 3000) as u16)).await.unwrap();
    axum::serve(listener, app).await.unwrap();
}
