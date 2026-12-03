# Web framework benchmark

Run with the `standard` profile, started 2026-12-03 02:41 UTC at commit `f749336e2e65` with uncommitted changes. The machine is described under [Setup](#setup). Charts and every individual measurement are in `report.html` next to this file, the raw data in `results.json`. Compare numbers from the same run only.

## Requests per second

Successful requests per second of the median run. Higher is better; the best value of each scenario is in bold. `ERR` marks a measurement with failed requests, `LIMIT` one where the app used more cores than the thread limit allows.

At 64 connections.

| App          | Rendering | `plaintext` |     `about` |      `home` |  `listing` |    `detail` |   `orders` |  `api-list` | `api-detail` |  `api-cart` |
| ------------ | --------- | ----------: | ----------: | ----------: | ---------: | ----------: | ---------: | ----------: | -----------: | ----------: |
| Topcoat      | ssr       |     131,411 |     121,389 |      93,656 |     64,155 |      78,668 |     15,644 |     123,146 |      127,359 |     129,492 |
| Axum + Maud  | ssr       |     132,945 |     126,688 |     103,991 |     75,162 |      96,617 |     16,208 |     122,298 |      132,155 |     135,479 |
| netcode-http | ssr       | **145,595** | **135,182** | **109,047** | **91,172** | **108,931** | **26,722** | **132,417** |  **134,955** | **141,532** |

## Latency

p50 / p99 latency in milliseconds of the median run at 64 connections. Lower is better. Every connection sends its next request as soon as the previous one is answered, so at full load these numbers mostly reflect queueing.

| App          |   `plaintext` |       `about` |        `home` |    `listing` |     `detail` |     `orders` |    `api-list` |  `api-detail` |    `api-cart` |
| ------------ | ------------: | ------------: | ------------: | -----------: | -----------: | -----------: | ------------: | ------------: | ------------: |
| Topcoat      | 0.483 / 0.734 |  0.501 / 1.31 |  0.618 / 1.94 | 0.883 / 3.23 | 0.728 / 2.47 | 3.73 / 13.23 |  0.499 / 1.20 | 0.495 / 0.914 | 0.488 / 0.884 |
| Axum + Maud  | 0.476 / 0.687 | 0.502 / 0.769 |  0.602 / 1.24 | 0.744 / 2.85 | 0.570 / 2.36 | 3.52 / 14.23 |  0.483 / 1.40 | 0.479 / 0.923 | 0.468 / 0.875 |
| netcode-http | 0.432 / 0.587 | 0.468 / 0.610 | 0.582 / 0.775 | 0.689 / 1.17 | 0.569 / 1.13 | 1.95 / 10.91 | 0.477 / 0.647 | 0.468 / 0.654 | 0.447 / 0.587 |

## Resources

Memory is the resident set size (RSS) of the app's whole process tree. Peak memory is the highest over the scenarios at 64 connections; requests per CPU-second and cores busy are the median over them. Measurements that cannot be compared are left out.

| App          | Startup | Idle memory | Peak memory | Requests per CPU-second | Cores busy |
| ------------ | ------: | ----------: | ----------: | ----------------------: | ---------: |
| Topcoat      |  433 ms |     7.9 MiB |    31.4 MiB |                  29,658 |        4.1 |
| Axum + Maud  |  620 ms |     6.9 MiB |    35.2 MiB |                  30,890 |        4.0 |
| netcode-http |  581 ms |     4.2 MiB |    28.4 MiB |                  49,209 |        2.3 |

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
| Topcoat      | Rust     | ssr       | topcoat v0.12.1                  | 92.6 s     | ok     |
| Axum + Maud  | Rust     | ssr       | axum v0.8.9                      | 0.2 s      | ok     |
| netcode-http | Zig      | ssr       | netcode-http 1fd8e15, zig 0.17.1 | 27.5 s     | ok     |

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

