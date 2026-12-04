# Things API (beta)

Send a screenshot, get back what it saves and what to do with it.

The Things API reads a screenshot and answers with its cards: what the screenshot saves (a product, a song, a post, a book, a place, an article, a recipe, a movie, an event or a profile), its name and details, and one action per item, such as **View Product** or **Play Song**. A screenshot with several items, such as a book list or a playlist, gets one card and one action per item. Each action's link is found when you ask for it, so a card comes back in about a second.

It is in beta: limits and fields may still change.

## Authenticate

Use a publishable key from [platform.pool.day](https://platform.pool.day) (see [Publishable keys](doc:Keys)) as a bearer token:

```bash
Authorization: Bearer pool_pk_…
```

Each key may make 60 requests a minute, and each team 1,000 cards and 1,000 link lookups a day. Over a limit, the API answers `429` with `Retry-After`. Cards and links belong to your team; no other team can read them.

## Get a screenshot's cards

`POST /v1/things` with JSON:

| Field | |
| --- | --- |
| `image` | The screenshot, a base64 JPEG of at most 2 MB. 1,024 px on its long side is plenty. |
| `lines` | Optional. The screenshot's text, one line per entry, if you already read it on the device. Without it, the API reads the text itself. |
| `id` | Optional. Your own id for the screenshot (6 to 60 letters, digits, `_` or `-`). The same id returns the same cards. Without it, the id is derived from the image. |

```bash
curl https://api.pool.day/v1/things \
  -H "Authorization: Bearer $POOL_KEY" \
  -H "Content-Type: application/json" \
  -d "{\"image\": \"$(base64 -i screenshot.jpg)\"}"
```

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

A `kind` of `none` means the screenshot saves nothing to act on, such as a chat or a settings screen; it has no actions. With several items, `items` lists each one's card and `actions` holds one action per item.

## Get an action's link

An action's `url` opens the thing's own page when tapped: the first tap finds it (usually in one to two seconds), later ones are instant. To get the link as data instead, call:

`GET /v1/things/{id}/link?action=0`

```json
{ "id": "3f9c…", "action": 0, "link": "https://www.amazon.com/…/dp/B0B2X335XB", "fallback": "https://www.google.com/search?tbm=shop&q=…", "url": "https://www.amazon.com/…/dp/B0B2X335XB" }
```

`link` is `null` when no page was found for sure; `url` is then the `fallback`, a search for the item's name on the right service.

## Errors

Errors are JSON with an `error` message: `400` for a bad request, `401` for a missing, unknown or revoked key, `404` for an unknown id or action, `429` over a limit, `502` when reading the screenshot failed.
