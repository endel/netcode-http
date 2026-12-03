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
    Ok(Sse::new(stream::unfold(0u64, move |tick| async move {
        tokio::time::sleep(every).await;
        Some((Ok(Event::new().event("tick").data(tick.to_string())), tick + 1))
    })))
}
