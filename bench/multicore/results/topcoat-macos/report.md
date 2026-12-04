# Web framework benchmark

Run with the `standard` profile, started 2026-12-02 23:32 UTC at commit `f749336e2e65` with uncommitted changes. The machine is described under [Setup](#setup). Charts and every individual measurement are in `report.html` next to this file, the raw data in `results.json`. Compare numbers from the same run only.

## Requests per second

Successful requests per second of the median run. Higher is better; the best value of each scenario is in bold. `ERR` marks a measurement with failed requests, `LIMIT` one where the app used more cores than the thread limit allows.

At 64 connections.

| App          | Rendering | `plaintext` |     `about` |      `home` |  `listing` |    `detail` |   `orders` |  `api-list` | `api-detail` |  `api-cart` |
| ------------ | --------- | ----------: | ----------: | ----------: | ---------: | ----------: | ---------: | ----------: | -----------: | ----------: |
| Topcoat      | ssr       |     136,200 |     131,590 |     105,799 |     75,366 |      88,418 |     18,183 | **136,569** |      136,662 |     136,599 |
| Axum + Maud  | ssr       |     134,962 |     132,327 | **114,180** | **85,965** | **109,110** |     19,577 |     135,286 |  **137,259** | **141,833** |
| netcode-http | ssr       | **136,915** | **132,825** |     110,199 |     84,623 |     101,670 | **28,405** |     136,280 |      136,995 |     141,505 |

## Latency

p50 / p99 latency in milliseconds of the median run at 64 connections. Lower is better. Every connection sends its next request as soon as the previous one is answered, so at full load these numbers mostly reflect queueing.

| App          |   `plaintext` |       `about` |        `home` |     `listing` |      `detail` |     `orders` |   `api-list` |  `api-detail` |    `api-cart` |
| ------------ | ------------: | ------------: | ------------: | ------------: | ------------: | -----------: | -----------: | ------------: | ------------: |
| Topcoat      | 0.459 / 0.784 |  0.454 / 1.25 |  0.552 / 1.75 |  0.765 / 2.73 |  0.648 / 2.24 | 3.25 / 10.94 | 0.451 / 1.02 | 0.461 / 0.765 | 0.463 / 0.724 |
| Axum + Maud  | 0.461 / 0.704 | 0.475 / 0.727 |  0.549 / 1.07 |  0.677 / 2.21 |  0.556 / 1.40 | 2.93 / 11.97 | 0.453 / 1.06 | 0.455 / 0.866 | 0.444 / 0.730 |
| netcode-http | 0.458 / 0.641 | 0.472 / 0.670 | 0.571 / 0.799 | 0.749 / 0.968 | 0.622 / 0.854 | 1.65 / 13.65 | 0.450 / 1.26 | 0.456 / 0.774 | 0.442 / 0.719 |

## Resources

Memory is the resident set size (RSS) of the app's whole process tree. Peak memory is the highest over the scenarios at 64 connections; requests per CPU-second and cores busy are the median over them. Measurements that cannot be compared are left out.

| App          | Startup | Idle memory | Peak memory | Requests per CPU-second | Cores busy |
| ------------ | ------: | ----------: | ----------: | ----------------------: | ---------: |
| Topcoat      |  230 ms |     7.8 MiB |    32.7 MiB |                  29,582 |        4.4 |
| Axum + Maud  |  307 ms |     6.5 MiB |    36.3 MiB |                  31,752 |        4.3 |
| netcode-http | 1089 ms |     3.3 MiB |    48.2 MiB |                  46,114 |        2.8 |

## Client payload

What a browser downloads for each page, compressed with brotli. Scripts are the JavaScript and WebAssembly part of the total. Lower is better, but read it together with each app's rendering approach under [Apps](#apps).

| App          | home page | home scripts | detail page | detail scripts |
| ------------ | --------: | -----------: | ----------: | -------------: |
| Topcoat      |  23.3 KiB |     13.3 KiB |    24.0 KiB |       13.3 KiB |
| Axum + Maud  |  10.2 KiB |        666 B |    10.6 KiB |          666 B |
| netcode-http |  10.2 KiB |        666 B |    10.6 KiB |          666 B |

## Scenarios

| Scenario     | Request                                                                    | Description                                                                 |
| ------------ | -------------------------------------------------------------------------- | --------------------------------------------------------------------------- |
| `plaintext`  | `GET /health`                                                              | GET /health, the framework floor                                            |
| `about`      | `GET /about`                                                               | Small, mostly static page in the shared layout                              |
| `home`       | `GET /`                                                                    | Hero, category links and 8 featured product cards                           |
| `listing`    | `GET /products?category=outdoor&sort=price-asc&page=1` and 1 more path     | 24 product cards, category sidebar, sort links and pagination               |
| `detail`     | `GET /products/1` and 239 more paths                                       | Product, spec table, reviews, related products, rotating over every product |
| `orders`     | `GET /admin/orders`                                                        | Large page: a table of 500 orders with formatted money and dates            |
| `api-list`   | `GET /api/products?category=outdoor&sort=price-asc&page=1` and 1 more path | JSON for the listing query                                                  |
| `api-detail` | `GET /api/products/1` and 239 more paths                                   | Full product JSON, rotating over every product                              |
| `api-cart`   | `POST /api/cart`                                                           | POST JSON, validate against the catalog, respond with the cart line         |

## Apps

| App          | Language | Rendering | Version                          | Build time | Status |
| ------------ | -------- | --------- | -------------------------------- | ---------- | ------ |
| Topcoat      | Rust     | ssr       | topcoat v0.12.1                  | 90.5 s     | ok     |
| Axum + Maud  | Rust     | ssr       | axum v0.8.9                      | 0.2 s      | ok     |
| netcode-http | Zig      | ssr       | netcode-http e4a072f, zig 0.17.1 | 1.4 s      | ok     |

## Setup

### Configuration

- Profile: `standard`
- Each measurement: 5s warmup, then 1 measured run of 10s
- Connections: 64
- Threads per app: framework default
- Compression: off
- Rust allocator: jemalloc
- Open-loop latency phase: off
- Request timeout: 10s

### Environment

- Operating system: macOS 26.6.2 Tahoe (aarch64), kernel 25.6.0
- CPU: Apple M1 Pro, 10 physical, 10 logical cores
- Memory: 16.0 GiB
- Commit: `f749336e2e65c4478252ccc5d865486653cdd7ff` with uncommitted changes
- Load generator: oha 1.14.0
- Nix shell: no
- Runner: bench-web 0.12.1

| Tool          | Version                             |
| ------------- | ----------------------------------- |
| `cargo`       | cargo 1.99.0 (5f94df478 2026-08-27) |
| `rustc`       | rustc 1.99.0 (b940084d7 2026-09-28) |
| `tailwindcss` | tailwindcss v4.3.3                  |

