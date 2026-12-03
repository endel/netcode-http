use std::time::Duration;

use futures_core::Stream;
use futures_util::stream;
use topcoat::{
    Result,
    context::Cx,
    router::{
        content::sse::{Event, Sse},
        route,
    },
};

#[route(GET)]
pub(crate) async fn ticks(cx: &Cx) -> Result<Sse<impl Stream<Item = Result<Event>> + use<>>> {
    let _ = cx;
    let ms = std::env::var("TICK_MS").ok().and_then(|v| v.parse().ok()).unwrap_or(100);
    let every = Duration::from_millis(ms);
    // An interval, not a sleep after each: no drift, as the others'.
    let start = tokio::time::interval_at(tokio::time::Instant::now() + every, every);
    Ok(Sse::new(stream::unfold((start, 0u64), |(mut every, tick)| async move {
        every.tick().await;
        Some((Ok(Event::new().event("tick").data(tick.to_string())), (every, tick + 1)))
    })))
}
