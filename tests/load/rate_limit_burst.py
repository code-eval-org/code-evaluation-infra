import argparse
import collections
import http.client
import json
import time
from concurrent.futures import ThreadPoolExecutor
from urllib.parse import urlparse


def send_batch(count, parsed, path, token):
    local = collections.Counter()
    conn = http.client.HTTPConnection(parsed.hostname, parsed.port or 80, timeout=5)
    for _ in range(count):
        try:
            conn.request("GET", path, headers={"X-API-Key": token})
            response = conn.getresponse()
            backend = response.getheader("X-Backend")
            response.read()
            local[response.status] += 1
            if backend:
                local["backend:" + backend] += 1
        except Exception:
            local["error"] += 1
            conn.close()
            conn = http.client.HTTPConnection(parsed.hostname, parsed.port or 80, timeout=5)
    conn.close()
    return local


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--url", default="http://localhost:8080/api/v1/problems")
    parser.add_argument("--token", default="demo-token")
    parser.add_argument("--requests", type=int, default=100000)
    parser.add_argument("--workers", type=int, default=50)
    args = parser.parse_args()

    parsed = urlparse(args.url)
    path = parsed.path or "/"
    stats = collections.Counter()
    base, extra = divmod(args.requests, args.workers)
    batches = [base + (1 if index < extra else 0) for index in range(args.workers)]

    started = time.perf_counter()
    with ThreadPoolExecutor(max_workers=args.workers) as pool:
        futures = [
            pool.submit(send_batch, batch, parsed, path, args.token)
            for batch in batches
        ]
        for future in futures:
            stats.update(future.result())
    elapsed = time.perf_counter() - started

    summary = {
        "url": args.url,
        "token": args.token,
        "requested": args.requests,
        "workers": args.workers,
        "elapsed_seconds": round(elapsed, 2),
        "requests_per_second": round(args.requests / elapsed, 1),
        "responses": dict(sorted(stats.items(), key=lambda item: str(item[0]))),
    }
    print(json.dumps(summary, indent=2))


if __name__ == "__main__":
    main()
