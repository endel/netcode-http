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
    // An interval, not a sleep after each: no drift, as the others'.
    let start = tokio::time::interval_at(tokio::time::Instant::now() + every, every);
    Sse::new(stream::unfold((start, 0u64), |(mut every, tick)| async move {
        every.tick().await;
        Some((Ok(Event::default().event("tick").data(tick.to_string())), (every, tick + 1)))
    }))
}

#[tokio::main]
async fn main() {
    let app = Router::new().route("/ticks", get(ticks));
    let listener = tokio::net::TcpListener::bind((Ipv4Addr::LOCALHOST, env("PORT", 3000) as u16)).await.unwrap();
    axum::serve(listener, app).await.unwrap();
}
