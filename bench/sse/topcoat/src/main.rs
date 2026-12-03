//! The ticker of `bench/sse`, after Topcoat's own `examples/sse`: an event
//! every TICK_MS to each client of `/ticks`. `start` binds HOST and PORT.
use topcoat::router::module_router;

mod ticks;

#[tokio::main]
async fn main() {
    topcoat::start(module_router!().build()).await.unwrap();
}
