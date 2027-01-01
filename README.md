# NexaWal rates server

NexaWal uses this Swift and Vapor service for optional fiat estimates.
It returns the price of one Monero (XMR) in a requested currency. The
wallet calculates the value of a user's balance on the device.

The hosted service is [rates.nexawal.com](https://rates.nexawal.com/v1/rates/XMR/USD).
You can also run your own instance. The current Android app uses the hosted
address when fiat estimates are enabled. Changing the wallet's Monero node
does not change the rates server.

## Run with Docker Compose

From the repository root, start the service and request a quote.

```sh
docker compose up --build --wait
curl -fsS http://127.0.0.1:8083/healthz
curl -fsS http://127.0.0.1:8083/v1/rates/XMR/USD
```

Compose binds the service to loopback by default. Set `RATES_BIND_IP` to
change the host interface. The named volume `rates_data` preserves cached
prices across restarts. Run `docker compose down` to stop the service.

## Run with Swift

Use Swift 6.3 or later. Run the tests and the startup and shutdown checks,
then start the server.

```sh
swift test
bash Scripts/test-shutdown.sh
swift run NexaWalRates serve
```

The executable listens on all interfaces. It reads `PORT` (default `8080`)
and `RATE_SNAPSHOT_PATH` (default `./data/rates.json`). The lifecycle test
uses port `18080`, which you can override with `NEXAWAL_TEST_PORT`.

## HTTP API

| Request | Result |
| --- | --- |
| `GET /healthz` | Returns `ok` while the process is serving requests. No prices are fetched. |
| `GET /v1/rates/XMR/USD` | Returns one quote. Substitute any [supported currency](Sources/RatesCore/RatesCore.swift#L13-L18) for `USD`. |
| `GET /v1/rates/XMR` | Returns all currently available quotes keyed by currency code. Unavailable currencies are omitted. |

An example USD quote looks like this.

```json
{
  "base": "XMR",
  "quote": "USD",
  "fiat_per_xmr": "321.45",
  "checked_at_ms": 1791000000000,
  "expires_at_ms": 1791001800000
}
```

`fiat_per_xmr` is a decimal string. The timestamps are Unix milliseconds.
`checked_at_ms` records when the service fetched the XMR price. Clients
should discard a quote at `expires_at_ms`. Converted quotes also include
`fx_reference_date`, the date of the exchange rate used for conversion.

An unsupported currency returns HTTP 404. The server returns HTTP 503
when the requested quote is unavailable or when a batch has no usable quotes.

## Data sources and caching

The server fetches [Kraken](https://docs.kraken.com/api/docs/rest-api/get-ticker-information/)
last-trade prices for XMR/USD and XMR/EUR on demand. For other currencies it
multiplies the USD price by the corresponding [Frankfurter](https://frankfurter.dev/)
exchange rate. These requests use public endpoints and require no API keys.

Spot prices refresh every five minutes on demand. The server checks for
new exchange rates after 18:00 Europe/Berlin on weekdays. Concurrent requests
share each fetch. After an upstream failure, retries wait at least a minute.
Cached spot prices expire after 30 minutes and cached exchange rates expire
24 hours after their next scheduled refresh.

## Privacy

The rates server receives the requested currency and can see the client's
IP address. The app uses HTTPS for these requests even when the wallet
connects to its Monero node over I2P. A quote request requires no wallet
address, seed, balance, or transaction history. The server's on-disk cache
contains prices, exchange rates, and timestamps.

## License

The server code is available under the [MIT License](LICENSE).
Upstream market data is subject to the providers' own terms.
