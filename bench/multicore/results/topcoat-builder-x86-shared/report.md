# Web framework benchmark

Run with the `standard` profile, started 2026-12-02 22:25 UTC. The machine is described under [Setup](#setup). Charts and every individual measurement are in `report.html` next to this file, the raw data in `results.json`. Compare numbers from the same run only.

## Requests per second

Successful requests per second of the median run. Higher is better; the best value of each scenario is in bold. `ERR` marks a measurement with failed requests, `LIMIT` one where the app used more cores than the thread limit allows.

At 64 connections.

| App          | Rendering | `plaintext` | `about` | `home` | `listing` | `detail` | `orders` | `api-list` | `api-detail` | `api-cart` |
| ------------ | --------- | ----------: | ------: | -----: | --------: | -------: | -------: | ---------: | -----------: | ---------: |
| netcode-http | ssr       |      56,919 |  42,191 | 21,048 |    11,999 |   18,323 |    2,806 |     27,388 |       42,811 |     50,367 |

## Latency

p50 / p99 latency in milliseconds of the median run at 64 connections. Lower is better. Every connection sends its next request as soon as the previous one is answered, so at full load these numbers mostly reflect queueing.

| App          | `plaintext` |     `about` |      `home` |   `listing` |    `detail` |      `orders` |  `api-list` | `api-detail` |  `api-cart` |
| ------------ | ----------: | ----------: | ----------: | ----------: | ----------: | ------------: | ----------: | -----------: | ----------: |
| netcode-http | 1.04 / 2.08 | 1.40 / 3.21 | 2.97 / 5.80 | 5.75 / 9.79 | 3.55 / 6.99 | 22.63 / 41.29 | 2.24 / 4.80 |  1.38 / 2.99 | 1.21 / 2.78 |

## Resources

Memory is the proportional set size (PSS) of the app's whole process tree. Peak memory is the highest over the scenarios at 64 connections; requests per CPU-second and cores busy are the median over them. Measurements that cannot be compared are left out.

| App          |  Startup | Idle memory | Peak memory | Requests per CPU-second | Cores busy |
| ------------ | -------: | ----------: | ----------: | ----------------------: | ---------: |
| netcode-http | 22.67 ms |    13.7 MiB |   145.5 MiB |                  13,014 |        2.0 |

## Client payload

What a browser downloads for each page, compressed with brotli. Scripts are the JavaScript and WebAssembly part of the total. Lower is better, but read it together with each app's rendering approach under [Apps](#apps).

| App          | home page | home scripts | detail page | detail scripts |
| ------------ | --------: | -----------: | ----------: | -------------: |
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

| App          | Language | Rendering | Version                   | Build time | Status |
| ------------ | -------- | --------- | ------------------------- | ---------- | ------ |
| netcode-http | Zig      | ssr       | netcode-http , zig 0.17.1 | 95.6 s     | ok     |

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

- Operating system: Linux (Debian GNU/Linux 12) (x86_64), kernel 6.1.0-54-amd64
- CPU: Intel Xeon Processor (Skylake, IBRS), 1 physical, 2 logical cores
- Memory: 3.8 GiB
- Load generator: oha 1.17.0
- Nix shell: no
- Runner: bench-web 0.12.1

| Tool          | Version                             |
| ------------- | ----------------------------------- |
| `cargo`       | cargo 1.99.0 (5f94df478 2026-08-27) |
| `rustc`       | rustc 1.99.0 (b940084d7 2026-09-28) |
| `tailwindcss` | tailwindcss v4.3.3                  |

