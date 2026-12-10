# Things API (beta)

Send a screenshot, get back what it saves and what to do with it.

The Things API reads a screenshot and answers with the Things it saves: a product, a place, a song, an article, a recipe, a book, a movie, an event, a post or a profile, each with its kind, where it sits on the image, its typed details and the page it opens. The first answer comes back in about a second with what the screenshot itself shows; the API then fills in the rest from each Thing's page in the background.

It is in beta: limits and fields may still change.

## Authenticate

Use a publishable key from [platform.pool.day](https://platform.pool.day) (see [Publishable keys](doc:Keys)) as a bearer token:

```bash
Authorization: Bearer pool_pk_…
```

Each key may make 60 requests a minute, and each team 1,000 cards and 1,000 link lookups a day. Over a limit, the API answers `429` with `Retry-After`. Cards and links belong to your team; no other team can read them.

## Get a screenshot's Things

`POST /v1/things` with JSON:

| Field | |
| --- | --- |
| `image` | The screenshot, a base64 JPEG of at most 2 MB. 1,024 px on its long side is plenty. |
| `lines` | Recommended. The screenshot's text, one line per entry, read on the device (Apple Vision, for example). Without it, the Things come from the image alone. |
| `capturedAt` | Optional. When the screenshot was taken, ISO 8601 or Unix milliseconds. It lets the API read dates the screen gives as "9h ago" or "Sat 12 Dec". |
| `id` | Optional. Your own id for the screenshot (6 to 60 letters, digits, `_` or `-`). The same id returns the same Things. Without it, the id is derived from the image. |

```bash
curl https://api.pool.day/v1/things \
  -H "Authorization: Bearer $POOL_KEY" \
  -H "Content-Type: application/json" \
  -d "{\"image\": \"$(base64 -i screenshot.jpg)\"}"
```

It answers in about a second with `{ id, text, category, routing, things }`. A screenshot holds no Things (a chat, a settings screen), one, or several (a book list, a playlist, or a reel and the product it shows):

```json
{
  "id": "3f9c0a7d1e2b4c5d6e7f8a9b",
  "text": "sent",
  "category": "Product",
  "routing": "none",
  "things": [
    {
      "id": "3f9c0a7d1e2b4c5d6e7f8a9b-0",
      "kind": "product",
      "confidence": 0.93,
      "box": { "x": 0.04, "y": 0.18, "w": 0.92, "h": 0.41 },
      "name": "Sony E 15mm F1.4 G APS-C Lens",
      "props": {
        "name": "Sony E 15mm F1.4 G APS-C Lens",
        "brand": "SONY",
        "price": { "amount": 89900, "currency": "INR" }
      },
      "links": { "open": "https://api.pool.day/v1/go/…", "status": "pending" },
      "status": "card",
      "groups": { "links": { "status": "pending" }, "product.page": { "status": "pending" } },
      "sources": { "props.price": { "by": "jev.card", "confidence": 0.88 } }
    }
  ]
}
```

- `kind` is one of `product`, `place`, `song`, `article`, `recipe`, `book`, `movie`, `event`, `post` or `profile`.
- `box` is where the Thing sits on the image, each value a fraction of its width or height, or `null`.
- `props` are typed per kind (below). Every prop is optional; the first answer holds what the screenshot itself shows. A `price` is in major units as a decimal (`19.99` dollars, `89900` rupees, never cents), with its ISO 4217 `currency` when the screen or the page says which.
- `links.open` is the page a tap opens, and `links.status` says what it is: `pending` while it is still a `/v1/go` link the API is looking up (opening it finds the page), `ready` once it is the page itself, `none` when no page was found (the `/v1/go` link stays and opens a search). Read `status`, never the URL. `links.app` is a deep link into the thing's own app, when there is one.
- `status` is `card` for the first answer, `enriching` while enrichment runs and `complete` when it is done.
- `groups` says how each group of props is coming along: `pending`, `ready`, `none` (nothing to fill it from) or `failed`, `by` who filled it and, for `none` and `failed`, a `reason`. Every group that applies to a Thing is there from the first answer, `pending` until enrichment settles it; a group that is absent does not apply to that Thing and never will. An article's text is the `article.content` group: `ready` with `props.content`, or with `props.file` (`{ url, type: "pdf" }`) for a PDF the app opens itself.
- `sources` says where each prop came from (`jev.card` is the screenshot) and how sure that source was.

`text` says where the text came from: `sent` (your `lines`) or `none` (no `lines` were sent). `category` is the screenshot's tile category (`Article`, `Event`, `Food`, `Location`, `Message`, `Music`, `Note`, `Product`, `Receipt`, `Recipe`, `Social` or `Other`) and `routing` whether it shows a dated `event`, a `ticket`, or `none`. `cached` is `true` when the same id answered from its stored Things, and `ms` is the server's time.

### Props per kind

| Kind | Props |
| --- | --- |
| `product` | `name`, `brand`, `price` (`amount`, `currency`), `store`, `image`, `url` |
| `place` | `name`, `category`, `address`, `area`, `lat`, `lng`, `placeId`, `mapsUrl` |
| `song` | `type` (`track`, `album` or `artist`), `title`, `artist`, `album`, `artwork`, `durationMs`, `appleMusicUrl`, `spotifyUrl` |
| `article` | `headline`, `author`, `publishedAt`, `siteName`, `image`, `url`, `content` (`markdown`, `readingMinutes`), `file` (a PDF) |
| `recipe` | `name`, `source`, `url`, `media`, `image`, `servings`, `totalMinutes`, `ingredients` (`text`, `qty`, `unit`), `steps` |
| `book` | `title`, `authors`, `cover`, `isbn`, `year`, `url` |
| `movie` | `type` (`movie` or `show`), `title`, `year`, `poster`, `url` |
| `event` | `name`, `start`, `end`, `timeZone`, `venue`, `address`, `url` |
| `post` | `platform`, `author`, `handle`, `text`, `url`, `media` |
| `profile` | `platform`, `name`, `handle`, `url`, `avatar` |

The full schema is an OpenAPI 3 document at [docs.pool.day/things-openapi.json](https://docs.pool.day/things-openapi.json).

## Get a screenshot's enriched Things

After the first answer, the API finds each Thing's page and fills the rest of its props: a product's price and photo from its page, a place's map position, a song's artwork, a book's cover, an article's text. To read them, call:

`GET /v1/things/{id}`

It answers the same envelope with whatever has finished. Add `wait` (milliseconds, at most 20,000) to wait for enrichment that is still running. Enrichment of your team's screenshots starts with your first `GET` and counts as one link lookup.

## Get a screenshot's card (v1)

`POST /v1/card` takes the same request and answers the earlier card: its `kind` (`music` for a song), `title`, untyped `fields` and one action per item, such as **View Product** or **Play Song**.

```json
{
  "id": "3f9c0a7d1e2b4c5d6e7f8a9b",
  "kind": "product",
  "title": "Sony E 15mm F1.4 G APS-C Lens",
  "fields": { "Name": "Sony E 15mm F1.4 G APS-C Lens", "Brand": "SONY", "Price": "₹89,900" },
  "category": "Product",
  "actions": [{ "title": "View Product", "semanticKind": "other", "url": "https://api.pool.day/go/…" }]
}
```

A `kind` of `none` means the screenshot saves nothing to act on; it has no actions. With several items, `items` lists each one's card and `actions` holds one action per item.

## Get an action's link

A Thing's `/v1/go` link, or a card action's `url`, opens the thing's own page when tapped: the first tap finds it (usually in one to two seconds), later ones are instant. To get the link as data instead, call:

`GET /v1/things/{id}/link?action=0`

```json
{ "id": "3f9c…", "action": 0, "link": "https://www.amazon.com/…/dp/B0B2X335XB", "fallback": "https://www.google.com/search?tbm=shop&q=…", "url": "https://www.amazon.com/…/dp/B0B2X335XB" }
```

`action` is the item's number: `n` for the Thing whose id ends in `-n`. `link` is `null` when no page was found for sure; `url` is then the `fallback`, a search for the item's name on the right service. A Thing's enrichment uses the same lookup, so `GET /v1/things/{id}` shows the page in `links.open` once it is found.

## Errors

Every answer carries a `Pool-Request-Id` header. An error from `/v1/things` and the routes under it is JSON with one `error` object:

```json
{
  "error": {
    "code": "invalid_request",
    "message": "image: Invalid input: expected string, received undefined",
    "retryable": false,
    "param": "image",
    "request_id": "req_9f2c…"
  }
}
```

Branch on `code`, show `message` to a developer, and quote `request_id` when you ask us about a request. `retryable` says whether the same request can succeed later; `param` names the request field that failed.

| Code | Status | |
| --- | --- | --- |
| `invalid_request` | 400 | The request failed the schema. |
| `unauthorized` | 401 | A missing, malformed, unknown or revoked key. |
| `forbidden` | 403 | The key may not do this. |
| `not_found` | 404 | An unknown id, action or route. |
| `rate_limited` | 429 | Over the key's rate. Retry after `Retry-After` seconds. |
| `quota_exceeded` | 429 | A daily limit is used up: your team's cards or links, or the API's own budget. `Retry-After` counts down to midnight UTC. |
| `upstream_failed` | 502 | Reading the screenshot failed. Try again. |
| `unavailable` | 503 | Something the API needs is not answering. Try again. |
| `internal_error` | 500 | A fault on our side. |

New codes may appear, so treat an unknown one by its status. `POST /v1/card` answers the earlier form, `{ "error": "message" }`, with the same statuses.
