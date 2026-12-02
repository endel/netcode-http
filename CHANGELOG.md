# Changelog

## Unreleased

- `http.RequestId`: an id per request, echoed as `X-Request-Id` and left
  for the handler and the log. A trusted proxy's is kept.
- `http.Metrics`: answers and their latency per route, method and status,
  served in Prometheus' text format.
- `http.Readiness`: a route that answers 200 until the app turns it off
  ahead of a drain, then 503.
- `http.access_log` lines end with the time the request took and its id,
  and `http.access_log_json` writes them as JSON.
- `Call.route` is the matched route's pattern, and `Request.from_proxy`
  says the request came through a trusted proxy, for middleware of your
  own.
