# Places

Filter by location with regions that need no download, and by place name once the offline place files are installed.

A photo's location comes from the photo itself. PoolKit filters by it in two ways.

## Regions: no download

A region is a circle, a polygon or a bounding box on the query. It needs nothing installed.

```swift
var query = PhotoQuery()
query.boxes = [BoundingBox(minLatitude: 38.69, maxLatitude: 38.80, minLongitude: -9.23, maxLongitude: -9.09)]
query.sort = .newest
let results = try await photos.search(query)
```

`areas` takes circles and polygons, each with an optional name, and a `Match` then says which area it fell in (`area`):

```swift
let center = Coordinate(latitude: 38.72, longitude: -9.14)
query.areas = [Area(name: "Lisbon", shape: .circle(center: center, radius: 5_000))]  // metres
```

`hasLocation` filters on whether a photo has a location at all.

### Every located photo at once

`locations(in:)` gives the coordinate and date of every located photo in one call, for a map or a timeline of where the person has been. It reads the photos the index has listed, with or without a vector, and never touches the model.

```swift
let everywhere = try await photos.locations()

var lastYear = PhotoQuery()
lastYear.from = Calendar.current.date(byAdding: .year, value: -1, to: .now)
let recent = try await photos.locations(in: lastYear)
```

- A `PhotoLocation` has the photo's `id`, its `source`, its `coordinate` and its `date`, nil for a photo without one. They come newest first, photos without a date last.
- The query's filters narrow it as they narrow a search: dates, regions, kinds, favourites, albums, words and people. What ranks or pages a search is not used (texts, `similarTo`, excluded texts, a minimum score, `distinct`, the order, the limit and the offset): every photo the filters leave in comes back.
- It answers from what is listed so far, so it works while a first `index()` or `listLibrary()` still runs, and before any photo has a vector.
- As for a search, only photos the person shares now take part.
- Filters that cannot be read, such as filters that cancel each other out, throw `search.invalid_query`.

## Place names: one download

Place names are offline too, from one archive of GeoNames places and place outlines that is downloaded, checked and unpacked on the device. `PoolConfig.standard(directory:)` looks for it in the `Places` folder of the config's directory, and `prepare()` does not download it. Install it once, and again after an iOS or visionOS device is restored from a backup, which leaves the place files out. `Places.install` is in the `PoolPlacesGeoNames` product, which `import PoolKit` does not bring in: add it to your target.

```swift
import PoolKit
import PoolPlacesGeoNames

let places = directory.appending(path: Places.folderName)
if !Places.isInstalled(in: places) {
    try await Places.install(in: places, downloader: photos.config.downloader)
}
```

From the next `index()` on, a pass gives each located photo its place: `PhotoRecord.place` is the town or city, such as "Tbilisi, Georgia", and `PhotoQuery.places` filters by a town, city, region or country, in any language or script. A name the index does not hold throws `index.unknown_name` with the names close to it.

The archive carries its own licence notices: place names © GeoNames (CC BY 4.0), and outlines © OpenStreetMap contributors under the Open Database License, via Overture Maps Foundation, which include geoBoundaries, Esri Community Maps and LINZ data (CC BY 4.0). An app that shows place data shows that credit; `Places.credit` holds the whole line.

The `pool` command-line tool uses the same files: its [places page](https://github.com/ram-company/pool-cli/blob/main/.docs/places.md) says what they cover and how a name is matched.
